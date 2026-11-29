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
#   llama-cpp-build --backend vulkan|cpu   switch backend (remembered)
#   llama-cpp-build --track release|master|<tag-or-commit>   switch ref (remembered)
#   llama-cpp-build --rollback      put the previous build back
#   llama-cpp-build --status        show what is installed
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
  --force) FORCE=1 ;;
  --backend) BACKEND="${2:?}"; shift ;;
  --track) TRACK="${2:?}"; shift ;;
  --jobs) JOBS="${2:?}"; shift ;;
  -h | --help) sed -n '2,19p' "$0"; exit 0 ;;
  *) die "unknown option: $1" ;;
  esac
  shift
done
[[ "$BACKEND" =~ ^(cpu|vulkan)$ ]] || die "backend must be cpu or vulkan (got '$BACKEND')"

have_systemd() { command -v systemctl >/dev/null 2>&1 && systemctl cat "$SERVICE" >/dev/null 2>&1; }

# ── status / rollback ─────────────────────────────────────────────────────────
if [[ "$MODE" == status ]]; then
  echo "backend : $BACKEND"
  echo "track   : $TRACK"
  echo "ref     : $(cat "$DATA/.ref" 2>/dev/null || echo -)"
  echo "commit  : $(cat "$DATA/.commit" 2>/dev/null || echo -)"
  echo "built   : $(cat "$DATA/.built" 2>/dev/null || echo -)"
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

# ── dependencies (also covers a backend switch after install) ─────────────────
ensure_deps() {
  local pkgs=(build-essential cmake git ccache pkg-config libssl-dev ca-certificates curl)
  [[ "$BACKEND" == vulkan ]] && pkgs+=(libvulkan-dev glslc spirv-headers mesa-vulkan-drivers vulkan-tools)
  local missing=()
  for p in "${pkgs[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  if ((${#missing[@]})); then
    log "Installing build dependencies: ${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null
  fi
}

# ── source checkout and target resolution ─────────────────────────────────────
sync_source() {
  if [[ ! -d "$SRC/.git" ]]; then
    log "Cloning $UPSTREAM"
    git clone -q --filter=blob:none "$UPSTREAM" "$SRC"
  fi
  git -C "$SRC" fetch -q --tags --force --prune origin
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

export CCACHE_DIR="$DATA/ccache"
cmake -S "$SRC" -B "$BUILD_DIR" "${CMAKE_ARGS[@]}" >"$DATA/last-build.log" 2>&1 ||
  { tail -n 30 "$DATA/last-build.log"; die "cmake configure failed (full log: $DATA/last-build.log)"; }
cmake --build "$BUILD_DIR" --config Release -j "$JOBS" --target "${TARGETS[@]}" >>"$DATA/last-build.log" 2>&1 ||
  { tail -n 30 "$DATA/last-build.log"; die "build failed (full log: $DATA/last-build.log)"; }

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
if [[ "$BACKEND" == vulkan ]]; then
  command -v llama-gpu-check >/dev/null && { llama-gpu-check || warn "Vulkan build, but the GPU is not visible - llama.cpp will run on the CPU"; }
fi
exit 0
