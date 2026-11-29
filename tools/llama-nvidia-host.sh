#!/usr/bin/env bash
# ==============================================================================
# llama-nvidia-host — install or upgrade the NVIDIA driver on the Proxmox HOST
# so an llama-cpp-src container can use the GPU with the CUDA backend.
#
# Run on the Proxmox host as root (not in the container):
#   bash -c "$(curl -fsSL https://<raw-base>/tools/llama-nvidia-host.sh)"
#   ... --check              show installed vs. target version, change nothing
#   ... --version 580.95.05  install this exact version instead of the newest
#   ... --proprietary        closed kernel module (needed for pre-Turing GPUs)
#
# Which version: the newest driver that NVIDIA's CUDA apt repo also carries.
# The container installs its libcuda from that repo at the host's exact
# version, so a host driver the repo doesn't have yet would leave the container
# unable to match it. Newest-on-nvidia.com would be the wrong target.
#
# What it does: blocks nouveau (reboot needed once), installs kernel headers,
# installs the driver with DKMS (rebuilt on kernel updates), loads nvidia and
# nvidia_uvm at boot and creates /dev/nvidia-uvm so LXC passthrough finds every
# device node. Re-running it is safe; it does nothing when already current.
# After a host driver upgrade, run `update` in the container to match it.
# ==============================================================================
set -Eeuo pipefail

BASE=https://download.nvidia.com/XFree86/Linux-x86_64
REPOS=(debian13 debian12)
MODE=install WANT="" FLAVOR=open

log() { echo -e "\e[1;92m[llama-nvidia-host]\e[0m $*"; }
warn() { echo -e "\e[33m[llama-nvidia-host]\e[0m $*" >&2; }
die() { echo -e "\e[01;31m[llama-nvidia-host]\e[0m $*" >&2; exit 1; }

while (($#)); do
  case "$1" in
  --check) MODE=check ;;
  --version) WANT="${2:?}"; shift ;;
  --proprietary) FLAVOR=proprietary ;;
  -h | --help) sed -n '2,22p' "$0"; exit 0 ;;
  *) die "unknown option: $1" ;;
  esac
  shift
done

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
command -v pveversion >/dev/null || die "this is for the Proxmox host, not the container"
lspci -nn | grep -qiE 'VGA.*NVIDIA|3D.*NVIDIA' || die "no NVIDIA GPU on the PCI bus"

# Newest driver both downloadable as a .run and present in NVIDIA's CUDA repo.
target_version() {
  local repo v
  for repo in "${REPOS[@]}"; do
    curl -fsSL -m 30 "https://developer.download.nvidia.com/compute/cuda/repos/${repo}/x86_64/Packages.gz" 2>/dev/null |
      gunzip -c 2>/dev/null | awk '/^Package: libcuda1$/{p=1; next} p && /^Version:/{print $2; p=0}' || true
  done | sed 's/-.*//' | sort -Vu | sort -Vr | while read -r v; do
    if curl -fsIL -m 15 "$BASE/$v/NVIDIA-Linux-x86_64-$v.run" >/dev/null 2>&1; then echo "$v"; break; fi
  done || true # break closes the pipe early; that's not a failure
}

CUR="$(cat /sys/module/nvidia/version 2>/dev/null || echo none)"
if [[ -z "$WANT" ]]; then
  WANT="$(target_version)"
  if [[ -z "$WANT" ]]; then
    WANT="$(curl -fsSL -m 30 "$BASE/latest.txt" | awk '{print $1}')"
    warn "could not read NVIDIA's CUDA repo; falling back to the newest .run ($WANT) - the container may not find a matching libcuda"
  fi
fi
[[ -n "$WANT" ]] || die "could not determine a driver version"
log "installed: $CUR   target: $WANT ($FLAVOR kernel module)"
[[ "$MODE" == check ]] && exit 0

# ── nouveau must not hold the card ────────────────────────────────────────────
if lsmod | grep -q '^nouveau'; then
  printf 'blacklist nouveau\noptions nouveau modeset=0\n' >/etc/modprobe.d/nouveau-blacklist.conf
  update-initramfs -u -k all >/dev/null
  warn "nouveau is loaded. It is now blocked - reboot the host, then run this again."
  exit 0
fi

if [[ "$CUR" == "$WANT" ]]; then
  log "already on $WANT"
else
  # The installer can't replace a module that a running container is using.
  if find /proc/[0-9]*/fd -lname '/dev/nvidia*' 2>/dev/null | grep -q .; then
    die "a process (likely a GPU container) has /dev/nvidia* open - stop it first, then rerun"
  fi
  log "Installing headers and build tools"
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "proxmox-headers-$(uname -r)" build-essential dkms pkg-config >/dev/null

  RUN="/root/NVIDIA-Linux-x86_64-$WANT.run"
  [[ -s "$RUN" ]] || { log "Downloading $WANT"; curl -fL -o "$RUN" "$BASE/$WANT/NVIDIA-Linux-x86_64-$WANT.run"; }

  args=(--silent --dkms --no-install-compat32-libs --no-x-check --no-nouveau-check)
  # Newer installers take --kernel-module-type, older ones -m=kernel-open.
  if sh "$RUN" --advanced-options 2>/dev/null | grep -q -- '--kernel-module-type'; then
    args+=("--kernel-module-type=$FLAVOR")
  elif [[ "$FLAVOR" == open ]]; then
    args+=(-m=kernel-open)
  fi
  log "Installing driver $WANT (log: /var/log/nvidia-installer.log)"
  sh "$RUN" "${args[@]}" || { tail -n 20 /var/log/nvidia-installer.log >&2; die "driver install failed"; }
fi

# ── device nodes for LXC passthrough ──────────────────────────────────────────
# /dev/nvidia-uvm only appears once something loads nvidia_uvm, and CUDA needs it.
printf 'nvidia\nnvidia_uvm\n' >/etc/modules-load.d/nvidia.conf
cat >/etc/udev/rules.d/70-nvidia-lxc.rules <<'EOF'
# llama-nvidia-host: create every NVIDIA node at boot so LXC passthrough finds them
KERNEL=="nvidia", RUN+="/bin/bash -c '/usr/bin/nvidia-smi -L >/dev/null 2>&1; /bin/chmod 666 /dev/nvidia*'"
KERNEL=="nvidia_uvm", RUN+="/bin/bash -c '/usr/bin/nvidia-modprobe -c0 -u; /bin/chmod 666 /dev/nvidia-uvm*'"
EOF
modprobe nvidia && modprobe nvidia_uvm || die "the nvidia module would not load - see dmesg"
# /dev/nvidia0 and nvidiactl only appear once something opens the GPU.
nvidia-smi -L >/dev/null 2>&1 || true
nvidia-modprobe -c0 -u 2>/dev/null || true
chmod 666 /dev/nvidia* 2>/dev/null || true
for n in /dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools; do
  [[ -e "$n" ]] || warn "$n is missing - containers won't see the GPU until it exists"
done

log "Device nodes: $(ls /dev/nvidia* 2>/dev/null | xargs echo)"
nvidia-smi --query-gpu=name,driver_version,memory.total,display_active --format=csv
log "Done. Containers: pass /dev/nvidia0, nvidiactl, nvidia-uvm, nvidia-uvm-tools through, then run 'update' inside to match libcuda."
