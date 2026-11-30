#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG (framework) | llama-cpp-src: J. McGee
# Based on community-scripts DevScripts llama-cpp (MickLesk), reworked to build from source.
# License: MIT
# Source: https://github.com/ggml-org/llama.cpp

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

var_model_repo="${var_model_repo:-LiquidAI/LFM2-8B-A1B-GGUF:Q4_K_M}"
var_port="${var_port:-8080}"
var_ctx_size="${var_ctx_size:-8192}"
var_offload_layers="${var_offload_layers:-}"
var_api_key="${var_api_key:-}"
var_track="${var_track:-release}"
var_backend="${var_backend:-auto}"

if [[ "$var_backend" == "auto" ]]; then
  if [[ -e /dev/nvidia0 ]]; then
    var_backend="cuda"
  elif compgen -G "/dev/dri/renderD*" >/dev/null || [[ -e /dev/kfd ]]; then
    var_backend="vulkan"
  else
    var_backend="cpu"
  fi
fi
case "$var_backend" in
cpu | vulkan | cuda) ;;
*)
  msg_error "Unknown var_backend '${var_backend}' (expected auto, cpu, vulkan or cuda)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt install -y curl ca-certificates git build-essential cmake ccache pkg-config libssl-dev libgomp1
msg_ok "Installed Dependencies"

# NVIDIA: the engine installs libcuda etc. at the host driver's exact version
# (INSTALL_NVIDIA_DRIVERS=yes skips its prompt; a CUDA build needs them).
[[ "$var_backend" == "cuda" ]] && export INSTALL_NVIDIA_DRIVERS="${INSTALL_NVIDIA_DRIVERS:-yes}"
setup_hwaccel
if [[ "$var_backend" == "cuda" ]] && ! ldconfig -p 2>/dev/null | grep -q 'libcuda\.so\.1'; then
  msg_warn "No NVIDIA libraries in the container (is the driver installed on the host? see tools/llama-nvidia-host.sh) - building for the CPU instead"
  var_backend="cpu"
fi

msg_info "Fetching build tools from ${COMMUNITY_SCRIPTS_URL}"
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-cpp-build.sh" -o /usr/local/bin/llama-cpp-build
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-benchmark.sh" -o /usr/local/bin/llama-benchmark
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-gpu-check.sh" -o /usr/local/bin/llama-gpu-check
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-top.sh" -o /usr/local/bin/llama-top
chmod +x /usr/local/bin/llama-cpp-build /usr/local/bin/llama-benchmark /usr/local/bin/llama-gpu-check /usr/local/bin/llama-top
mkdir -p /opt/llama-cpp_data/models
# pct enter / lxc-attach shells start without /usr/local/bin, where these tools live.
grep -qs 'llama-cpp-src: PATH' /root/.bashrc ||
  echo 'export PATH="/usr/local/sbin:/usr/local/bin:$PATH" # llama-cpp-src: PATH' >>/root/.bashrc
echo "$var_backend" >/opt/llama-cpp_data/.backend
echo "$var_track" >/opt/llama-cpp_data/.track
msg_ok "Fetched build tools"

# Verbose install: llama-cpp-build shows apt, git and the full compile live.
export LLAMA_VERBOSE="${VERBOSE:-no}"
msg_info "Building llama.cpp from source (${var_track}, ${var_backend}) - 10-25 min on a small CPU, longer with CUDA"
$STD /usr/local/bin/llama-cpp-build --backend "$var_backend" --track "$var_track"
msg_ok "Built llama.cpp ($(cut -c1-9 /opt/llama-cpp_data/.commit), $(cat /opt/llama-cpp_data/.ref))"

msg_info "Configuring llama.cpp"

# Physical cores among the CPUs this container may use. Hyperthreads slow
# generation down and add jitter, so llama.cpp gets one thread per core.
physical_cores() {
  local list cpu a b key n=0
  local -A seen=()
  list="$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status)"
  local IFS=,
  for cpu in $list; do
    a="${cpu%-*}" b="${cpu#*-}"
    for ((c = a; c <= b; c++)); do
      key="$(cat /sys/devices/system/cpu/cpu$c/topology/physical_package_id 2>/dev/null):$(cat /sys/devices/system/cpu/cpu$c/topology/core_id 2>/dev/null)"
      [[ "$key" == ":" ]] && key="cpu$c"
      [[ -n "${seen[$key]:-}" ]] || { seen[$key]=1; n=$((n + 1)); }
    done
  done
  ((n > 0)) && echo "$n" || nproc
}
var_threads="${var_threads:-$(physical_cores)}"

# An integrated GPU without integer dot product (e.g. Intel Gen9 UHD 630) runs
# quantized models far slower than the CPU it shares memory and power with:
# measured on an i5-10500T, 28 vs 113 t/s prompt and 10 vs 29 t/s generation.
# Keep the Vulkan build for experiments, but serve from the CPU by default.
var_device=""
if [[ "$var_backend" == "vulkan" && -z "$var_offload_layers" ]]; then
  VK_INFO="$(/opt/llama-cpp/llama-server --list-devices 2>&1 | grep -m1 'ggml_vulkan: 0 =' || true)"
  if [[ "$VK_INFO" == *"uma: 1"* && "$VK_INFO" == *"int dot: 0"* ]]; then
    var_offload_layers=0
    var_device=none
    msg_warn "iGPU has no integer dot product - serving from the CPU (faster here). Compare with: llama-benchmark"
  fi
fi
if [[ -z "$var_offload_layers" ]]; then
  [[ "$var_backend" == "cpu" ]] && var_offload_layers=0 || var_offload_layers=999
fi
# Small batches only pay off on the CPU; GPUs want big ones (see the env comment).
if [[ "$var_offload_layers" == "0" ]]; then
  var_batch="${var_batch:-64}"
else
  var_batch="${var_batch:-}"
fi
cat <<EOF >/opt/llama-cpp.env
LLAMA_ARG_HOST=0.0.0.0
LLAMA_ARG_PORT=${var_port}

# Model to serve. Either a local GGUF file:
#LLAMA_ARG_MODEL=/opt/llama-cpp_data/models/your-model.gguf
# ...or a Hugging Face repo:quant pulled on first start:
LLAMA_ARG_HF_REPO=${var_model_repo}
LLAMA_CACHE=/opt/llama-cpp_data/models

LLAMA_ARG_CTX_SIZE=${var_ctx_size}
# 0 = CPU only, 999 = everything on the GPU. Tune with: llama-benchmark
LLAMA_ARG_N_GPU_LAYERS=${var_offload_layers}
# none = don't touch the GPU at all (with 0 layers it would still do prompt work)
$([[ -n "$var_device" ]] && echo "LLAMA_ARG_DEVICE=${var_device}" || echo "#LLAMA_ARG_DEVICE=none")
# MoE: keep N layers' experts on the CPU (attention stays on the GPU)
#LLAMA_ARG_N_CPU_MOE=99

# One thread per physical core (hyperthreads make generation slower). Give the
# container all host threads anyway so these land on separate cores.
LLAMA_ARG_THREADS=${var_threads}

# Hybrid models (LFM2, Granite 4.0 H, Qwen3-Next, ...) can only reuse the prompt
# cache up to a checkpoint about one batch before the end of the previous
# prompt. Small batches keep that close: 64 re-reads ~64 tokens per request
# (~0.7 s) instead of ~512 (~4.6 s), for ~8% slower cold prompts on the CPU.
# On a real GPU leave these unset; big batches matter much more there.
$([[ -n "$var_batch" ]] && printf 'LLAMA_ARG_BATCH=%s\nLLAMA_ARG_UBATCH=%s' "$var_batch" "$var_batch" || printf '#LLAMA_ARG_BATCH=64\n#LLAMA_ARG_UBATCH=64')

# Optional: Home Assistant webhook hit when the GPU disappears or comes back
#LLAMA_GPU_ALERT_WEBHOOK=http://homeassistant.local:8123/api/webhook/llama-gpu
EOF
if [[ -n "$var_api_key" ]]; then
  echo "LLAMA_API_KEY=${var_api_key}" >>/opt/llama-cpp.env
else
  # An empty LLAMA_API_KEY makes llama-server demand an empty bearer token.
  # (Not LLAMA_ARG_API_KEY: llama-server ignores that name for --api-key.)
  echo "#LLAMA_API_KEY=" >>/opt/llama-cpp.env
fi
chmod 600 /opt/llama-cpp.env
if [[ "$var_backend" != "cpu" ]]; then
  GPU_MSG="$(/usr/local/bin/llama-gpu-check 2>&1)" || msg_warn "$GPU_MSG"
fi
msg_ok "Configured llama.cpp"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/llama-cpp.service
[Unit]
Description=llama.cpp Server (built from source)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/llama-cpp_data
EnvironmentFile=/opt/llama-cpp.env
# Report (never block) when a GPU build can't see its GPU; see: journalctl -t llama-gpu-check
ExecStartPre=-/usr/local/bin/llama-gpu-check --quiet
ExecStart=/opt/llama-cpp/llama-server
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now llama-cpp
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
