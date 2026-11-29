#!/usr/bin/env bash
# ==============================================================================
# llama-gpu-check — warn loudly when a GPU build can't see its GPU.
#
# A Vulkan or CUDA build of llama.cpp with no visible GPU doesn't fail; it quietly runs
# on the CPU. This check runs before every service start (ExecStartPre) and
# after every `update`, and never blocks the service: it only reports.
#
#   llama-gpu-check            check, log, alert on change; exit 0 ok, 2 GPU missing
#   llama-gpu-check --quiet    same, no stdout (still logs to the journal)
#
# Optional alert (set in /opt/llama-cpp.env, used only when the state changes):
#   LLAMA_GPU_ALERT_WEBHOOK=http://<ha>:8123/api/webhook/<id>
#     → POSTs {"host","state","backend","message"} to a Home Assistant webhook trigger
#
# Last result: /opt/llama-cpp_data/.gpu_status  (ok | missing | n/a)
# ==============================================================================
set -uo pipefail

BIN="${LLAMA_BIN_DIR:-/opt/llama-cpp}"
DATA="${LLAMA_DATA_DIR:-/opt/llama-cpp_data}"
ENV_FILE="${LLAMA_ENV_FILE:-/opt/llama-cpp.env}"
QUIET=0
[[ "${1:-}" == "--quiet" ]] && QUIET=1

# Pick up the webhook from the service env file when run by hand.
if [[ -z "${LLAMA_GPU_ALERT_WEBHOOK:-}" && -r "$ENV_FILE" ]]; then
  LLAMA_GPU_ALERT_WEBHOOK="$(sed -n 's/^LLAMA_GPU_ALERT_WEBHOOK=//p' "$ENV_FILE" | tail -1)"
fi

BACKEND="$(cat "$BIN/.backend" 2>/dev/null || cat "$DATA/.backend" 2>/dev/null || echo cpu)"
PREV="$(cat "$DATA/.gpu_status" 2>/dev/null || echo unknown)"

say() { ((QUIET)) || echo "$*"; logger -t llama-gpu-check -- "$*" 2>/dev/null || true; }

if [[ "$BACKEND" == "cpu" ]]; then
  echo "n/a" >"$DATA/.gpu_status"
  say "CPU build - no GPU expected"
  exit 0
fi

# What llama.cpp itself sees is the only check that matters.
if [[ "$BACKEND" == "cuda" ]]; then
  DEVICES="$("$BIN/llama-server" --list-devices 2>/dev/null | grep -E 'CUDA[0-9]' || true)"
  NODES="$(compgen -G "/dev/nvidia[0-9]*" | xargs echo)"
  HOST_VER="$(grep -oP '\d{3,}\.\d+(\.\d+)?' /proc/driver/nvidia/version 2>/dev/null | head -1 || true)"
  LIB_VER="$(dpkg-query -W -f='${Version}' libcuda1 2>/dev/null || true)"
else
  DEVICES="$("$BIN/llama-server" --list-devices 2>/dev/null | grep -iE 'vulkan[0-9]' || true)"
  NODES="$(compgen -G "/dev/dri/renderD*" | xargs echo)"
fi

if [[ -n "$DEVICES" ]]; then
  STATE=ok
  MSG="GPU OK: $(echo "$DEVICES" | head -1 | sed 's/^[[:space:]]*//')"
else
  STATE=missing
  if [[ "$BACKEND" == "cuda" ]]; then
    if [[ -z "$NODES" ]]; then
      MSG="GPU MISSING: no /dev/nvidia0 in the container - check the LXC device passthrough (/dev/nvidia0, nvidiactl, nvidia-uvm) and that the host driver is loaded. Running on CPU."
    elif [[ -z "$HOST_VER" ]]; then
      MSG="GPU MISSING: $NODES present but no host driver version in /proc/driver/nvidia/version. Running on CPU."
    elif [[ "$LIB_VER" != "$HOST_VER" && "$LIB_VER" != "$HOST_VER"-* ]]; then
      MSG="GPU MISSING: host driver $HOST_VER but container libcuda ${LIB_VER:-not installed} - run: llama-cpp-build --sync-nvidia. Running on CPU."
    else
      MSG="GPU MISSING: $NODES present and libcuda $LIB_VER matches the host, but CUDA sees no device - check /dev/nvidia-uvm and device permissions. Running on CPU."
    fi
  elif [[ -z "$NODES" ]]; then
    MSG="GPU MISSING: no /dev/dri/renderD* in the container - check the LXC device passthrough (dev0: /dev/dri/renderD128,gid=...) after host changes. Running on CPU."
  else
    MSG="GPU MISSING: $NODES present but Vulkan sees no device - check the render group/permissions and mesa-vulkan-drivers. Running on CPU."
  fi
fi

echo "$STATE" >"$DATA/.gpu_status"
say "$MSG"

if [[ "$STATE" != "$PREV" && -n "${LLAMA_GPU_ALERT_WEBHOOK:-}" ]] && command -v curl >/dev/null; then
  curl -fsS -m 5 -X POST -H 'Content-Type: application/json' \
    -d "{\"host\":\"$(hostname)\",\"state\":\"$STATE\",\"backend\":\"$BACKEND\",\"message\":\"${MSG//\"/\'}\"}" \
    "$LLAMA_GPU_ALERT_WEBHOOK" >/dev/null 2>&1 || say "alert webhook failed"
fi

[[ "$STATE" == ok ]] && exit 0 || exit 2
