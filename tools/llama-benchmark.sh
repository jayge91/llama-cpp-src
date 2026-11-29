#!/usr/bin/env bash
# ==============================================================================
# llama-benchmark — compare CPU, GPU and CPU+GPU on the same model(s).
#
#   llama-benchmark                          every *.gguf in /opt/llama-cpp_data/models
#   llama-benchmark model.gguf [...]         specific files
#   llama-benchmark -hf org/repo:Q4_K_M      pull from Hugging Face (cached in models/)
#
# Options: -p N prompt tokens (default 512)   -n N generated tokens (default 128)
#          -r N repetitions (default 3)        -t N CPU threads (default: llama-bench's)
#          --keep-service  don't stop llama-cpp while benchmarking
#
# Runs per model:
#   cpu        -dev none -ngl 0          pure CPU, GPU not touched at all
#   gpu-sweep  -ngl 0,8,16,99            0 = CPU weights + GPU-assisted prompt processing,
#                                        8/16 = layers split CPU/GPU, 99 = all on iGPU
#   moe-split  -ngl 99 -ncmoe 99         attention on iGPU, MoE experts on CPU (MoE models only)
#
# pp = prompt processing tokens/s (what Home Assistant's long prompts hit)
# tg = token generation tokens/s (how fast the reply streams)
# Results: printed and saved to /opt/llama-cpp_data/bench/<timestamp>.md
# ==============================================================================
set -Eeuo pipefail

BIN="${LLAMA_BIN_DIR:-/opt/llama-cpp}"
DATA="${LLAMA_DATA_DIR:-/opt/llama-cpp_data}"
SERVICE="${LLAMA_SERVICE:-llama-cpp}"
export LLAMA_CACHE="${LLAMA_CACHE:-$DATA/models}"

P=512 N=128 R=3 T="" KEEP=0
MODELS=() HF=()
while (($#)); do
  case "$1" in
  -p) P="$2"; shift ;;
  -n) N="$2"; shift ;;
  -r) R="$2"; shift ;;
  -t) T="$2"; shift ;;
  -hf) HF+=("$2"); shift ;;
  --keep-service) KEEP=1 ;;
  -h | --help) sed -n '2,24p' "$0"; exit 0 ;;
  *) MODELS+=("$1") ;;
  esac
  shift
done

BENCH="$BIN/llama-bench"
[[ -x "$BENCH" ]] || { echo "llama-bench not found at $BENCH" >&2; exit 1; }

if ((${#MODELS[@]} == 0 && ${#HF[@]} == 0)); then
  # -hf downloads land in a nested HF cache (models--org--repo/snapshots/<rev>/x.gguf),
  # so search recursively. Skip vision projectors and every shard after the first.
  mapfile -t MODELS < <(find "$LLAMA_CACHE" -name '*.gguf' ! -name '*mmproj*' 2>/dev/null |
    grep -vE -- '-[0-9]{5}-of-[0-9]{5}\.gguf$|-00001-of-' ; find "$LLAMA_CACHE" -name '*-00001-of-*.gguf' 2>/dev/null)
  ((${#MODELS[@]})) || { echo "No models in $LLAMA_CACHE - pass a .gguf path or -hf org/repo:QUANT" >&2; exit 1; }
fi

# Free RAM and CPU for a fair run; put the service back however we exit.
if ((!KEEP)) && systemctl is-active -q "$SERVICE" 2>/dev/null; then
  echo "Stopping $SERVICE for the benchmark (restarted afterwards)"
  systemctl stop "$SERVICE"
  trap 'systemctl start "$SERVICE"' EXIT
fi

mkdir -p "$DATA/bench"
OUT="$DATA/bench/$(date +%Y%m%d-%H%M%S).md"
COMMON=(-p "$P" -n "$N" -r "$R" -o md)
[[ -n "$T" ]] && COMMON+=(-t "$T")

HAS_GPU=0
"$BENCH" --list-devices 2>/dev/null | grep -qiE 'vulkan|cuda|gpu' && HAS_GPU=1

{
  echo "# llama.cpp benchmark - $(hostname) - $(date -Is)"
  echo
  echo "- CPU: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs) ($(nproc) threads visible)"
  echo "- RAM: $(free -g | awk '/Mem:/{print $2}') GB visible to the container"
  echo "- Build: $(cat "$BIN/.ref" 2>/dev/null || echo ?) $(head -c 9 "$BIN/.commit" 2>/dev/null || echo ?) ($(cat "$BIN/.backend" 2>/dev/null || echo ?))"
  echo "- Devices:"
  "$BENCH" --list-devices 2>&1 | sed 's/^/    /'
  echo
} | tee "$OUT"

run() { # title, args...
  local title="$1"; shift
  echo -e "\n### $title\n" | tee -a "$OUT"
  "$BENCH" "${COMMON[@]}" "$@" 2>/dev/null | tee -a "$OUT" ||
    echo "_failed - rerun by hand: $BENCH ${COMMON[*]} $*_" | tee -a "$OUT"
}

is_moe() { # cheap GGUF metadata sniff; HF refs are assumed MoE-unknown -> run it anyway
  [[ -f "$1" ]] || return 0
  head -c 16M "$1" | grep -aq 'expert_count'
}

bench_one() { # display-name, model args...
  local name="$1"; shift
  echo -e "\n## $name" | tee -a "$OUT"
  run "CPU only" "$@" -dev none -ngl 0
  if ((HAS_GPU)); then
    run "GPU sweep (ngl 0 / 8 / 16 / all)" "$@" -ngl 0,8,16,99
    if is_moe "${@: -1}"; then
      run "MoE split: attention on GPU, experts on CPU" "$@" -ngl 99 -ncmoe 99
    fi
  else
    echo -e "\n_No GPU device visible - CPU only. Build with: llama-cpp-build --backend cuda (NVIDIA) or vulkan_" | tee -a "$OUT"
  fi
}

for m in "${MODELS[@]}"; do bench_one "$(basename "$m")" -m "$m"; done
for h in "${HF[@]}"; do bench_one "$h" -hf "$h"; done

echo -e "\nSaved: $OUT"
