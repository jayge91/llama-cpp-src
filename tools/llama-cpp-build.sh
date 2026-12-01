#!/usr/bin/env bash
# ==============================================================================
# llama-cpp-build — build llama.cpp from source and swap it in atomically.
#
# Installed to /usr/local/bin/llama-cpp-build by install/llama-cpp-src-install.sh
# and refreshed on every `update`. Safe to run by hand.
#
#   llama-cpp-build                 build the tracked ref if it moved, then swap in
#   llama-cpp-build --check         exit 0 if an update is available, 1 if not
#   llama-cpp-build --force         rebuild even if already on the target commit
#   llama-cpp-build --backend cuda|vulkan|cpu   switch backend (remembered)
#   llama-cpp-build --track release|master|<tag-or-commit>   switch ref (remembered)
#   llama-cpp-build --rollback      put the previous build back
#   llama-cpp-build --status        show what is installed
#   llama-cpp-build --sync-nvidia   match the container's NVIDIA libraries to the host driver
#   llama-cpp-build --verbose       show apt, git and the full compile (also LLAMA_VERBOSE=yes)
#
# CUDA: the NVIDIA userspace libraries must be the host driver's exact version
# (the install engine sets that up; --sync-nvidia keeps it right after host
# driver upgrades). The CUDA toolkit is the newest one the host driver supports.
# LLAMA_CUDA_ARCH overrides the GPU architecture (default: native = the GPU present).
#
# Exit codes: 0 built/updated (or --check: update available), 1 error
#             (or --check: up to date), 3 nothing to do.
# ==============================================================================
set -Eeuo pipefail
# pct enter / lxc-attach shells can lack /usr/local/bin (llama-gpu-check lives there).
export PATH="/usr/local/sbin:/usr/local/bin:${PATH}"

SRC="${LLAMA_SRC_DIR:-/opt/llama-cpp-src}"
BIN="${LLAMA_BIN_DIR:-/opt/llama-cpp}"
DATA="${LLAMA_DATA_DIR:-/opt/llama-cpp_data}"
SERVICE="${LLAMA_SERVICE:-llama-cpp}"
UPSTREAM="${LLAMA_UPSTREAM:-https://github.com/ggml-org/llama.cpp.git}"
TARGETS=(llama-server llama-bench llama-cli)

mkdir -p "$DATA"
BACKEND="$(cat "$DATA/.backend" 2>/dev/null || echo cpu)"
TRACK="$(cat "$DATA/.track" 2>/dev/null || echo release)"
JOBS="${JOBS:-$(nproc)}"
MODE=build FORCE=0

log() { echo -e "\e[1;92m[llama-cpp-build]\e[0m $*"; }
warn() { echo -e "\e[33m[llama-cpp-build]\e[0m $*" >&2; }
die() { echo -e "\e[01;31m[llama-cpp-build]\e[0m $*" >&2; exit 1; }

while (($#)); do
  case "$1" in
  --check) MODE=check ;;
  --status) MODE=status ;;
  --rollback) MODE=rollback ;;
  --sync-nvidia) MODE=sync-nvidia ;;
  --verbose) LLAMA_VERBOSE=yes ;;
  --force) FORCE=1 ;;
  --backend) BACKEND="${2:?}"; shift ;;
  --track) TRACK="${2:?}"; shift ;;
  --jobs) JOBS="${2:?}"; shift ;;
  -h | --help) sed -n '2,26p' "$0"; exit 0 ;;
  *) die "unknown option: $1" ;;
  esac
  shift
done
[[ "$BACKEND" =~ ^(cpu|vulkan|cuda)$ ]] || die "backend must be cpu, vulkan or cuda (got '$BACKEND')"

have_systemd() { command -v systemctl >/dev/null 2>&1 && systemctl cat "$SERVICE" >/dev/null 2>&1; }

# Verbose (--verbose, LLAMA_VERBOSE=yes, or the install engine's VERBOSE=yes):
# show apt, git and the full compile live. The build log is written either way.
LOG="$DATA/last-build.log"
[[ "${LLAMA_VERBOSE:-${VERBOSE:-no}}" =~ ^(yes|1|true)$ ]] && VERB=1 || VERB=0
apt_run() {
  if ((VERB)); then
    DEBIAN_FRONTEND=noninteractive apt-get "$@"
  else
    DEBIAN_FRONTEND=noninteractive apt-get -qq "$@" >/dev/null
  fi
}
GITQ=(-q)
((VERB)) && GITQ=()
logged() { # run a build step into the log, and to the screen when verbose
  if ((VERB)); then
    "$@" 2>&1 | tee -a "$LOG"
  else
    "$@" >>"$LOG" 2>&1
  fi
}

# ── status / rollback ─────────────────────────────────────────────────────────
if [[ "$MODE" == status ]]; then
  echo "backend : $BACKEND"
  echo "track   : $TRACK"
  echo "ref     : $(cat "$DATA/.ref" 2>/dev/null || echo -)"
  echo "commit  : $(cat "$DATA/.commit" 2>/dev/null || echo -)"
  echo "built   : $(cat "$DATA/.built" 2>/dev/null || echo -)"
  if [[ "$BACKEND" == cuda ]]; then
    echo "nvidia  : host $(grep -oP '\d{3,}\.\d+(\.\d+)?' /proc/driver/nvidia/version 2>/dev/null | head -1 || echo -)," \
      "container $(dpkg-query -W -f='${Version}' libcuda1 2>/dev/null || echo -), toolkit $(cat "$DATA/.cuda" 2>/dev/null || echo -)"
  fi
  [[ -x "$BIN/llama-server" ]] && "$BIN/llama-server" --version 2>&1 | tail -n 2
  command -v llama-gpu-check >/dev/null && echo "gpu     : $(llama-gpu-check --quiet >/dev/null 2>&1; cat "$DATA/.gpu_status" 2>/dev/null || echo unknown)"
  [[ -d "$BIN.old" ]] && echo "rollback: available ($(cat "$BIN.old/.commit" 2>/dev/null || echo unknown))"
  exit 0
fi

if [[ "$MODE" == rollback ]]; then
  [[ -d "$BIN.old" ]] || die "no previous build at $BIN.old"
  have_systemd && systemctl stop "$SERVICE"
  rm -rf "$BIN.rb" && mv "$BIN" "$BIN.rb" && mv "$BIN.old" "$BIN" && mv "$BIN.rb" "$BIN.old"
  cp -f "$BIN/.commit" "$DATA/.commit" 2>/dev/null || true
  cp -f "$BIN/.ref" "$DATA/.ref" 2>/dev/null || true
  have_systemd && systemctl start "$SERVICE"
  log "Rolled back to $(cat "$BIN/.commit" 2>/dev/null || echo 'previous build')"
  exit 0
fi

# ── NVIDIA: userspace libraries matched to the host driver ────────────────────
# libcuda talks to the host's kernel module directly, so it must be the host's
# exact version. The install engine pins it once; after a host driver upgrade
# the container keeps the old libraries and CUDA stops initialising. This
# re-pins and reinstalls them from NVIDIA's CUDA repo (set up by the engine).
NVIDIA_PKGS=(libcuda1 libnvcuvid1 libnvidia-encode1 libnvidia-ml1)
NVIDIA_PIN=/etc/apt/preferences.d/nvidia-cuda-pin
host_nvidia_version() { grep -oP '\d{3,}\.\d+(\.\d+)?' /proc/driver/nvidia/version 2>/dev/null | head -1; }

sync_nvidia() {
  local host have avail
  host="$(host_nvidia_version)"
  [[ -n "$host" ]] || die "no NVIDIA driver visible (/proc/driver/nvidia/version) - install it on the host and pass /dev/nvidia* through"
  have="$(dpkg-query -W -f='${Version}' libcuda1 2>/dev/null || true)"
  if [[ "$have" == "$host" || "$have" == "$host"-* ]]; then
    log "NVIDIA userspace $have matches the host driver"
    # nvidia-smi (VRAM/load in llama-top) came later; add it at the same pinned version.
    if ! command -v nvidia-smi >/dev/null 2>&1; then
      apt_run install -y --no-install-recommends -o Dpkg::Options::=--force-confold "nvidia-smi=$have" &&
        log "nvidia-smi $have installed" || warn "could not install nvidia-smi $have (llama-top shows no VRAM)"
    fi
    return 0
  fi
  log "Host driver is $host, container libraries are ${have:-missing} - matching them"
  apt_run update
  avail="$(apt-cache madison libcuda1 2>/dev/null | awk '{print $3}' | grep -E "^${host//./\\.}(-|$)" | head -1 || true)"
  if [[ -z "$avail" ]]; then
    warn "NVIDIA's repo has no libcuda1 $host yet; CUDA may fail until it does (or install a host driver the repo carries)"
    return 0
  fi
  # The engine's pin file holds the version stanza; move it to the new version.
  if [[ -f "$NVIDIA_PIN" ]] && grep -q '^Pin: version ' "$NVIDIA_PIN"; then
    sed -i "s/^Pin: version .*/Pin: version ${avail}/" "$NVIDIA_PIN"
  fi
  local p args=()
  for p in "${NVIDIA_PKGS[@]}"; do args+=("$p=$avail"); done
  apt_run install -y --allow-downgrades --no-install-recommends \
    -o Dpkg::Options::=--force-confold "${args[@]}" ||
    die "could not install NVIDIA userspace $avail"
  # Optional: VRAM/load for llama-top. Same version as the libraries, or not at all.
  apt_run install -y --allow-downgrades --no-install-recommends -o Dpkg::Options::=--force-confold "nvidia-smi=$avail" ||
    warn "could not install nvidia-smi $avail (llama-top shows no VRAM)"
  log "NVIDIA userspace $avail installed"
}

# Highest CUDA version the host driver supports, e.g. 12.8 (asks libcuda itself).
driver_cuda_version() {
  local c=/tmp/.cuda-ver.$$
  cat >"$c.c" <<'CEOF'
#include <dlfcn.h>
#include <stdio.h>
int main(void) {
  void *h = dlopen("libcuda.so.1", RTLD_NOW);
  if (!h) return 1;
  int (*get)(int *) = (int (*)(int *))dlsym(h, "cuDriverGetVersion");
  int v = 0;
  if (!get || get(&v) || v <= 0) return 1;
  printf("%d.%d\n", v / 1000, (v % 1000) / 10);
  return 0;
}
CEOF
  local rc=1
  if gcc -o "$c" "$c.c" -ldl 2>/dev/null && "$c"; then rc=0; fi
  rm -f "$c" "$c.c"
  return $rc
}

# The parts of the CUDA toolkit llama.cpp needs, at the newest version the
# driver supports (a newer toolkit builds binaries the driver refuses to run).
ensure_cuda_toolkit() {
  local max want v
  max="$(driver_cuda_version)" || die "libcuda.so.1 not usable - run: llama-cpp-build --sync-nvidia"
  apt_run update
  for v in $(apt-cache pkgnames cuda-nvcc- 2>/dev/null | grep -oE '^cuda-nvcc-[0-9]+-[0-9]+$' | sed 's/^cuda-nvcc-//; s/-/./' | sort -V); do
    [[ "$(printf '%s\n%s\n' "$v" "$max" | sort -V | tail -1)" == "$max" ]] && want="$v"
  done
  [[ -n "${want:-}" ]] || die "no CUDA toolkit <= $max in the configured repos (is NVIDIA's CUDA repo set up?)"
  local d="${want/./-}" pkgs=() p
  # nvml-dev: ggml-cuda includes nvml.h (GPU memory/power queries).
  for p in "cuda-nvcc-$d" "cuda-cudart-dev-$d" "libcublas-dev-$d" "cuda-nvml-dev-$d"; do dpkg -s "$p" >/dev/null 2>&1 || pkgs+=("$p"); done
  if ((${#pkgs[@]})); then
    log "Installing CUDA $want toolkit parts (driver supports up to $max): ${pkgs[*]}"
    apt_run install -y --no-install-recommends "${pkgs[@]}"
  fi
  CUDA_HOME="/usr/local/cuda-$want"
  [[ -x "$CUDA_HOME/bin/nvcc" ]] || die "nvcc not found in $CUDA_HOME"
  # The binaries link libcublas from the toolkit; make sure the loader finds it.
  echo "$CUDA_HOME/targets/x86_64-linux/lib" >/etc/ld.so.conf.d/llama-cuda.conf
  ldconfig
  echo "$want" >"$DATA/.cuda"
}

# ── dependencies (also covers a backend switch after install) ─────────────────
ensure_deps() {
  local pkgs=(build-essential cmake git ccache pkg-config libssl-dev ca-certificates curl)
  [[ "$BACKEND" == vulkan ]] && pkgs+=(libvulkan-dev glslc spirv-headers mesa-vulkan-drivers vulkan-tools)
  local missing=()
  for p in "${pkgs[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  if ((${#missing[@]})); then
    log "Installing build dependencies: ${missing[*]}"
    apt_run update
    apt_run install -y "${missing[@]}"
  fi
  if [[ "$BACKEND" == cuda ]]; then
    sync_nvidia
    ensure_cuda_toolkit
  fi
}

if [[ "$MODE" == sync-nvidia ]]; then
  sync_nvidia
  exit 0
fi

# ── source checkout and target resolution ─────────────────────────────────────
sync_source() {
  if [[ ! -d "$SRC/.git" ]]; then
    log "Cloning $UPSTREAM"
    git clone "${GITQ[@]}" --filter=blob:none "$UPSTREAM" "$SRC"
  fi
  git -C "$SRC" fetch "${GITQ[@]}" --tags --force --prune origin
}

resolve_target() {
  case "$TRACK" in
  release)
    # Stable releases only (vX.Y.Z); the vX.Y.Z-bNNNN tags are dev snapshots.
    TARGET_REF="$(git -C "$SRC" tag -l 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
    [[ -n "$TARGET_REF" ]] || die "no vX.Y.Z release tag found upstream"
    ;;
  master | main) TARGET_REF="origin/master" ;;
  *) TARGET_REF="$TRACK" ;;
  esac
  TARGET_COMMIT="$(git -C "$SRC" rev-parse --verify -q "${TARGET_REF}^{commit}")" ||
    die "cannot resolve '$TARGET_REF'"
}

ensure_deps
sync_source
resolve_target

CURRENT_COMMIT="$(cat "$DATA/.commit" 2>/dev/null || true)"
CURRENT_BACKEND="$(cat "$BIN/.backend" 2>/dev/null || true)"
NEEDS_BUILD=1
[[ "$CURRENT_COMMIT" == "$TARGET_COMMIT" && "$CURRENT_BACKEND" == "$BACKEND" && -x "$BIN/llama-server" ]] && NEEDS_BUILD=0

if [[ "$MODE" == check ]]; then
  if ((NEEDS_BUILD)); then
    echo "update available: ${CURRENT_COMMIT:0:9}${CURRENT_COMMIT:+ -> }${TARGET_COMMIT:0:9} ($TARGET_REF, $BACKEND)"
    exit 0
  fi
  echo "up to date: ${TARGET_COMMIT:0:9} ($TARGET_REF, $BACKEND)"
  exit 1
fi

if ((!NEEDS_BUILD && !FORCE)); then
  log "Already on ${TARGET_COMMIT:0:9} ($TARGET_REF, $BACKEND) - nothing to do"
  exit 3
fi

# ── build ─────────────────────────────────────────────────────────────────────
log "Building ${TARGET_REF} (${TARGET_COMMIT:0:9}) with the ${BACKEND} backend, ${JOBS} jobs"
git -C "$SRC" checkout -q --detach --force "$TARGET_COMMIT"
git -C "$SRC" clean -qfdx -e '/build-*/'

BUILD_DIR="$SRC/build-$BACKEND"
CMAKE_ARGS=(
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=OFF           # self-contained binaries: the swap is just a directory move
  -DGGML_NATIVE=ON                  # tuned to this CPU (AVX2/FMA on a 10500T); rebuild if moved to another host
  -DLLAMA_BUILD_TESTS=OFF
  -DLLAMA_BUILD_EXAMPLES=OFF
  -DCMAKE_C_COMPILER_LAUNCHER=ccache
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
)
[[ "$BACKEND" == vulkan ]] && CMAKE_ARGS+=(-DGGML_VULKAN=ON)
# native = kernels only for the GPU in this container (much faster to build);
# set LLAMA_CUDA_ARCH (e.g. 75 for Turing) to build without the GPU visible.
[[ "$BACKEND" == cuda ]] && CMAKE_ARGS+=(-DGGML_CUDA=ON "-DCMAKE_CUDA_ARCHITECTURES=${LLAMA_CUDA_ARCH:-native}"
  "-DCMAKE_CUDA_COMPILER=$CUDA_HOME/bin/nvcc")

export CCACHE_DIR="$DATA/ccache"
: >"$LOG"
fail() { ((VERB)) || tail -n 30 "$LOG"; die "$1 (full log: $LOG)"; }
logged cmake -S "$SRC" -B "$BUILD_DIR" "${CMAKE_ARGS[@]}" || fail "cmake configure failed"
logged cmake --build "$BUILD_DIR" --config Release -j "$JOBS" --target "${TARGETS[@]}" || fail "build failed"

# Smoke test before touching the running install.
"$BUILD_DIR/bin/llama-server" --version >/dev/null 2>&1 || die "new llama-server does not run; install left unchanged"

# ── stage and swap ────────────────────────────────────────────────────────────
STAGE="$BIN.new"
rm -rf "$STAGE" && mkdir -p "$STAGE"
for t in "${TARGETS[@]}"; do cp -a "$BUILD_DIR/bin/$t" "$STAGE/"; done
echo "$TARGET_COMMIT" >"$STAGE/.commit"
echo "$TARGET_REF" >"$STAGE/.ref"
echo "$BACKEND" >"$STAGE/.backend"

WAS_ACTIVE=0
if have_systemd && systemctl is-active -q "$SERVICE"; then
  WAS_ACTIVE=1
  log "Stopping $SERVICE"
  systemctl stop "$SERVICE"
fi
rm -rf "$BIN.old"
[[ -d "$BIN" ]] && mv "$BIN" "$BIN.old"
mv "$STAGE" "$BIN"

echo "$TARGET_COMMIT" >"$DATA/.commit"
echo "$TARGET_REF" >"$DATA/.ref"
echo "$BACKEND" >"$DATA/.backend"
echo "$TRACK" >"$DATA/.track"
date -Is >"$DATA/.built"

if have_systemd && ((WAS_ACTIVE)); then
  log "Starting $SERVICE"
  systemctl start "$SERVICE"
  sleep 5
  if ! systemctl is-active -q "$SERVICE" && [[ -d "$BIN.old" ]]; then
    warn "$SERVICE did not stay up on the new build - rolling back"
    "$0" --rollback
    die "update rolled back; see: journalctl -u $SERVICE -n 50"
  fi
fi

log "Installed ${TARGET_REF} (${TARGET_COMMIT:0:9}, ${BACKEND})"
if [[ "$BACKEND" != cpu ]]; then
  command -v llama-gpu-check >/dev/null && { llama-gpu-check || warn "${BACKEND} build, but the GPU is not visible - llama.cpp will run on the CPU"; }
fi
exit 0
