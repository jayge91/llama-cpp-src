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
  if compgen -G "/dev/dri/renderD*" >/dev/null || [[ -e /dev/kfd || -e /dev/nvidia0 ]]; then
    var_backend="vulkan"
  else
    var_backend="cpu"
  fi
fi
case "$var_backend" in
cpu | vulkan) ;;
*)
  msg_error "Unknown var_backend '${var_backend}' (expected auto, cpu or vulkan)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt install -y curl ca-certificates git build-essential cmake ccache pkg-config libssl-dev libgomp1
msg_ok "Installed Dependencies"

setup_hwaccel

msg_info "Fetching build tools from ${COMMUNITY_SCRIPTS_URL}"
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-cpp-build.sh" -o /usr/local/bin/llama-cpp-build
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-benchmark.sh" -o /usr/local/bin/llama-benchmark
curl -fsSL "${COMMUNITY_SCRIPTS_URL}/tools/llama-gpu-check.sh" -o /usr/local/bin/llama-gpu-check
chmod +x /usr/local/bin/llama-cpp-build /usr/local/bin/llama-benchmark /usr/local/bin/llama-gpu-check
mkdir -p /opt/llama-cpp_data/models
# pct enter / lxc-attach shells start without /usr/local/bin, where these tools live.
grep -qs 'llama-cpp-src: PATH' /root/.bashrc ||
  echo 'export PATH="/usr/local/sbin:/usr/local/bin:$PATH" # llama-cpp-src: PATH' >>/root/.bashrc
echo "$var_backend" >/opt/llama-cpp_data/.backend
echo "$var_track" >/opt/llama-cpp_data/.track
msg_ok "Fetched build tools"

msg_info "Building llama.cpp from source (${var_track}, ${var_backend}) - 10-25 min on a small CPU"
$STD /usr/local/bin/llama-cpp-build --backend "$var_backend" --track "$var_track"
msg_ok "Built llama.cpp ($(cut -c1-9 /opt/llama-cpp_data/.commit), $(cat /opt/llama-cpp_data/.ref))"

msg_info "Configuring llama.cpp"
if [[ -z "$var_offload_layers" ]]; then
  [[ "$var_backend" == "cpu" ]] && var_offload_layers=0 || var_offload_layers=999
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
# MoE: keep N layers' experts on the CPU (attention stays on the GPU)
#LLAMA_ARG_N_CPU_MOE=99

# Optional: Home Assistant webhook hit when the GPU disappears or comes back
#LLAMA_GPU_ALERT_WEBHOOK=http://homeassistant.local:8123/api/webhook/llama-gpu
EOF
if [[ -n "$var_api_key" ]]; then
  echo "LLAMA_ARG_API_KEY=${var_api_key}" >>/opt/llama-cpp.env
else
  # An empty LLAMA_ARG_API_KEY makes llama-server demand an empty bearer token.
  echo "#LLAMA_ARG_API_KEY=" >>/opt/llama-cpp.env
fi
chmod 600 /opt/llama-cpp.env
if [[ "$var_backend" == "vulkan" ]]; then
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
