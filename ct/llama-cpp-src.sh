#!/usr/bin/env bash
# ── Where this repo is served from (raw URL of the branch root) ───────────────
# Forgejo: https://<forgejo-host>/<user>/<repo>/raw/branch/main
# GitHub : https://raw.githubusercontent.com/<user>/<repo>/main
# COMMUNITY_SCRIPTS_URL, when set, wins over this default.
_CS_DEFAULT_URL="${_CS_DEFAULT_URL:-https://raw.githubusercontent.com/jayge91/llama-cpp-src/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG (framework) | llama-cpp-src: J. McGee
# Based on community-scripts DevScripts llama-cpp (MickLesk), reworked to build from source.
# License: MIT
# Source: https://github.com/ggml-org/llama.cpp

# Own slug on purpose: the upstream "llama-cpp" slug is deleted in the
# community-scripts database, and its status guard would refuse install/update.
APP="llama-cpp-src"
var_tags="${var_tags:-ai;llm}"
var_cpu="${var_cpu:-6}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_gpu="${var_gpu:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Asked on the host because the installer runs under lxc-attach with no terminal.
if command -v pveversion >/dev/null 2>&1 && [[ -t 0 ]]; then
  if [[ -z "${var_backend:-}" ]]; then
    var_backend=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "LLAMA.CPP BACKEND" --default-item "auto" \
      --menu "Backend to compile in (the CPU backend is always included):" 13 72 4 \
      "auto" "CUDA for NVIDIA, Vulkan for other GPUs, else CPU" \
      "cuda" "CUDA (NVIDIA; host needs the NVIDIA driver)" \
      "vulkan" "Vulkan (Intel iGPU via Mesa ANV, AMD)" \
      "cpu" "CPU only" 3>&1 1>&2 2>&3) || exit_script
  fi
  if [[ -z "${var_track:-}" ]]; then
    var_track=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "LLAMA.CPP SOURCE" --default-item "release" \
      --menu "What should 'update' build?" 12 72 2 \
      "release" "Latest stable vX.Y.Z tag" \
      "master" "Tip of master (newest, may break)" 3>&1 1>&2 2>&3) || exit_script
  fi
fi

export var_backend="${var_backend:-}"
export var_track="${var_track:-}"
export var_model_repo="${var_model_repo:-}"
export var_ctx_size="${var_ctx_size:-}"
export var_offload_layers="${var_offload_layers:-}"
export var_api_key="${var_api_key:-}"
export var_port="${var_port:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  # pct enter / lxc-attach shells can lack /usr/local/bin, where the build tools live.
  export PATH="/usr/local/sbin:/usr/local/bin:${PATH}"
  # Verbose update: llama-cpp-build shows apt, git and the full compile live.
  export LLAMA_VERBOSE="${VERBOSE:-no}"
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/llama-cpp || ! -d /opt/llama-cpp_data ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Refresh the helpers from this repo so fixes to the build logic ship with `update`.
  msg_info "Refreshing build tools"
  local t
  for t in llama-cpp-build llama-benchmark llama-gpu-check llama-top; do
    if curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/${t}.sh" -o "/usr/local/bin/${t}.new"; then
      chmod +x "/usr/local/bin/${t}.new" && mv -f "/usr/local/bin/${t}.new" "/usr/local/bin/${t}"
    else
      rm -f "/usr/local/bin/${t}.new"
      msg_warn "Could not refresh ${t}; using the installed copy"
    fi
  done
  # Older installs: put the tools on PATH for pct enter shells.
  grep -qs 'llama-cpp-src: PATH' /root/.bashrc ||
    echo 'export PATH="/usr/local/sbin:/usr/local/bin:$PATH" # llama-cpp-src: PATH' >>/root/.bashrc
  # Older installs: llama-server reads the key from LLAMA_API_KEY, not LLAMA_ARG_API_KEY,
  # so a key under the old name was silently ignored (API left open).
  if grep -q '^LLAMA_ARG_API_KEY=' /opt/llama-cpp.env 2>/dev/null && ! grep -q '^LLAMA_API_KEY=' /opt/llama-cpp.env; then
    sed -i 's/^LLAMA_ARG_API_KEY=/LLAMA_API_KEY=/' /opt/llama-cpp.env
    msg_warn "API key was set under LLAMA_ARG_API_KEY (ignored by llama-server); renamed to LLAMA_API_KEY"
    systemctl restart llama-cpp
  fi
  # Older installs: hook the GPU check into the service start.
  if ! grep -q llama-gpu-check /etc/systemd/system/llama-cpp.service 2>/dev/null; then
    sed -i '/^ExecStart=/i ExecStartPre=-/usr/local/bin/llama-gpu-check --quiet' /etc/systemd/system/llama-cpp.service
    systemctl daemon-reload
  fi
  msg_ok "Build tools ready"

  # A host driver upgrade leaves the container's NVIDIA libraries behind, and CUDA
  # stops working even when llama.cpp itself is up to date - so match them first.
  if [[ "$(cat /opt/llama-cpp_data/.backend 2>/dev/null)" == "cuda" && -z "${LLAMA_BACKEND:-}" || "${LLAMA_BACKEND:-}" == "cuda" ]]; then
    msg_info "Matching NVIDIA libraries to the host driver"
    if $STD llama-cpp-build --sync-nvidia; then
      msg_ok "NVIDIA libraries match the host driver"
    else
      msg_warn "Could not match the NVIDIA libraries to the host driver - see: llama-cpp-build --sync-nvidia"
    fi
  fi

  # LLAMA_TRACK / LLAMA_BACKEND / LLAMA_FORCE=1 override the recorded choice for this run,
  # e.g.  LLAMA_TRACK=master update
  local args=()
  [[ -n "${LLAMA_TRACK:-}" ]] && args+=(--track "$LLAMA_TRACK")
  [[ -n "${LLAMA_BACKEND:-}" ]] && args+=(--backend "$LLAMA_BACKEND")
  [[ "${LLAMA_FORCE:-0}" == "1" ]] && args+=(--force)

  if [[ "${LLAMA_FORCE:-0}" != "1" ]] && ! llama-cpp-build --check "${args[@]}"; then
    msg_ok "llama.cpp is already up to date ($(llama-cpp-build --status | awk '/^ref/{print $3}'))"
    gpu_report
    exit
  fi

  msg_info "Pulling and building llama.cpp from source (Patience)"
  local rc=0
  $STD llama-cpp-build "${args[@]}" || rc=$?
  case "$rc" in
  0) msg_ok "Built and installed $(cut -c1-9 /opt/llama-cpp_data/.commit) ($(cat /opt/llama-cpp_data/.ref), $(cat /opt/llama-cpp_data/.backend))" ;;
  3) msg_ok "Nothing to build" ;;
  *)
    msg_error "Build failed - the previous build is still running. Log: /opt/llama-cpp_data/last-build.log"
    exit 1
    ;;
  esac
  gpu_report
  msg_ok "Updated successfully!"
  exit
}

# Runs after every update: a GPU that vanished after a host change shows up here.
function gpu_report() {
  local out rc=0
  out="$(llama-gpu-check 2>&1)" || rc=$?
  case "$rc" in
  0) msg_ok "${out}" ;;
  2) msg_warn "${out}" ;;
  *) msg_warn "GPU check could not run: ${out}" ;;
  esac
}

# App Defaults installs straight from the saved .vars file, which by design never
# holds the container ID (unique per container) and may not hold a MAC or
# storage the user expects. Confirm those three before anything is created.
function confirm_app_defaults() {
  [[ "${METHOD:-}" == "appdefaults" && -t 0 ]] && command -v whiptail >/dev/null 2>&1 || return 0
  local bt="Proxmox VE Helper Scripts" id st mac storages=() s

  while :; do
    id=$(whiptail --backtitle "$bt" --title "CONTAINER ID" --inputbox \
      "\nContainer ID (not part of App Defaults):" 10 58 "${CT_ID:-}" 3>&1 1>&2 2>&3) || exit_script
    if [[ "$id" =~ ^[0-9]+$ ]] && { [[ "$id" == "${CT_ID:-}" ]] || validate_container_id "$id"; }; then break; fi
    whiptail --backtitle "$bt" --msgbox "Container ID $id is invalid or already in use." 8 58
  done

  while read -r s; do [[ -n "$s" ]] && storages+=("$s" ""); done < <(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
  st="${var_container_storage:-${CONTAINER_STORAGE:-}}"
  if ((${#storages[@]})); then
    st=$(whiptail --backtitle "$bt" --title "CONTAINER STORAGE" --default-item "${st:-${storages[0]}}" --menu \
      "\nStorage for the container disk:" 16 58 6 "${storages[@]}" 3>&1 1>&2 2>&3) || exit_script
  fi

  while :; do
    mac=$(whiptail --backtitle "$bt" --title "MAC ADDRESS" --inputbox \
      "\nMAC address (blank = random), e.g. to keep a replaced container's:" 10 64 "${var_mac:-}" 3>&1 1>&2 2>&3) || exit_script
    if [[ -z "$mac" || "$mac" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; then break; fi
    whiptail --backtitle "$bt" --msgbox "Not a MAC address: $mac" 8 58
  done

  whiptail --backtitle "$bt" --title "CONFIRM" --yesno \
    "\nCreate with the saved App Defaults plus:\n\n  Container ID : ${id}\n  Storage      : ${st:-engine default}\n  MAC          : ${mac:-random}\n  IP / VLAN    : ${var_net:-dhcp} / ${var_vlan:-none}\n\nContinue?" 16 64 || exit_script

  CT_ID="$id"
  export var_ctid="$id"
  if [[ -n "$st" ]]; then
    export var_container_storage="$st" CONTAINER_STORAGE="$st"
  fi
  export var_mac="$mac" MAC="$mac"
}

start
confirm_app_defaults
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW}Model/offload settings: /opt/llama-cpp.env | Benchmark: llama-benchmark | Live view: llama-top${CL}"
