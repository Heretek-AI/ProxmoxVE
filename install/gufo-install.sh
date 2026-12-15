#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  file \
  git \
  jq \
  procps \
  xz-utils
msg_ok "Installed Dependencies"

# Verify Strix Halo GPU/NPU device node permissions (renderD128 GID must match container render group)
if [[ -e /dev/dri/renderD128 ]]; then
  RENDER_GID=$(stat -c '%g' /dev/dri/renderD128)
  if EXISTING_RENDER_GROUP=$(getent group render); then
    EXISTING_RENDER_GID=$(printf '%s' "$EXISTING_RENDER_GROUP" | cut -d: -f3)
    if [[ "$EXISTING_RENDER_GID" != "$RENDER_GID" ]]; then
      msg_error "Existing 'render' group has GID ${EXISTING_RENDER_GID} but /dev/dri/renderD128 has GID ${RENDER_GID}; fix the group/GID mismatch and retry."
      exit 1
    fi
  elif ! getent group "$RENDER_GID" >/dev/null 2>&1; then
    if ! groupadd -g "$RENDER_GID" -o render; then
      msg_error "groupadd failed creating 'render' group with GID ${RENDER_GID}; fix the group conflict and retry."
      exit 1
    fi
  fi
  RENDER_GROUP=$(getent group "$RENDER_GID" | cut -d: -f1)
  usermod -aG "$RENDER_GROUP",video,kvm root 2>/dev/null || true
fi

msg_info "Installing Homebrew & Gufo (${HERETEK_TAP:-heretek-ai/tap})"
if ! id -u linuxbrew >/dev/null 2>&1; then
  useradd -m -s /bin/bash linuxbrew
  echo "linuxbrew ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/linuxbrew
fi
if [[ ! -x /home/linuxbrew/.linuxbrew/bin/brew ]]; then
  su - linuxbrew -c "NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
fi
su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew tap heretek-ai/tap'
su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew install heretek-ai/tap/gufo'
ln -sf /home/linuxbrew/.linuxbrew/bin/gufo /usr/local/bin/gufo
if [[ "${GUFO_INSTALL_DS41:-0}" == "1" ]]; then
  su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew install heretek-ai/tap/gufo-ds41'
  ln -sf /home/linuxbrew/.linuxbrew/bin/gufo-ds41 /usr/local/bin/gufo-ds41
fi
msg_ok "Installed Gufo via Homebrew"

mkdir -p /opt/gufo/models /opt/gufo/cache

msg_info "Configuring Gufo"
GUFO_API_KEY=$(random_password 32)
cat <<EOF >/opt/gufo/gufo.env
# Gufo server settings. Apply changes with: systemctl restart gufo
# Options are listed by: gufo serve --help and gufo serve llm --help

# Model file. If it is missing and GUFO_MODEL_URL is set, the service
# downloads it before starting.
GUFO_MODEL=/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
GUFO_MODEL_URL=https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
# Second shard of the split GGUF; gufo loads shard 1 with its siblings
# next to it, so both shards must exist before the service can start.
GUFO_MODEL2=/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf
GUFO_MODEL_URL2=https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf

# llm, image, video, tts, asr, embedding, or rerank
GUFO_MODALITY=llm

GUFO_HOST=0.0.0.0
GUFO_PORT=8080
# Server options (e.g. --sessions 2 --api-key <key>)
GUFO_SERVER_ARGS=--api-key ${GUFO_API_KEY} --sessions 2
# Model options after the modality, for example:
# --speculative mtp --mtp-model /opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
GUFO_ARGS=--context 262144 --cache-ram-bytes 4294967296 --cache-disk /opt/gufo/cache
EOF
chmod 600 /opt/gufo/gufo.env
{
  echo "Gufo API key: ${GUFO_API_KEY}"
  echo "Set in GUFO_SERVER_ARGS in /opt/gufo/gufo.env"
} >~/gufo.creds

cat <<'EOF' >/usr/local/bin/gufo-model-fetch
#!/usr/bin/env bash
# Downloads GUFO_MODEL (shard 1) and GUFO_MODEL2 (shard 2) when missing.
# Split GGUFs face the same directory: shard 1 alone cannot load.
set -euo pipefail
fetch_one() {
  local dest="$1" url="$2"
  [[ -e "$dest" || -z "${url:-}" ]] && return 0
  mkdir -p "$(dirname "$dest")"
  # A partial download from another URL can't be resumed.
  if [[ "$(cat "${dest}.url" 2>/dev/null)" != "$url" ]]; then
    rm -f "${dest}.part"
    echo "$url" >"${dest}.url"
  fi
  echo "Downloading ${url} to ${dest}"
  # A stalled transfer fails after 5 minutes; the service then retries and resumes.
  curl -fL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    -C - -o "${dest}.part" "$url"
  mv "${dest}.part" "$dest"
  rm -f "${dest}.url"
}
fetch_one "$GUFO_MODEL" "${GUFO_MODEL_URL:-}"
fetch_one "${GUFO_MODEL2:-}" "${GUFO_MODEL_URL2:-}"
EOF
chmod +x /usr/local/bin/gufo-model-fetch
msg_ok "Configured Gufo"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/gufo.service
[Unit]
Description=Gufo inference server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment="HSA_OVERRIDE_GFX_VERSION=11.5.1"
Environment="GUFO_MODELS_DIR=/opt/gufo/models"
EnvironmentFile=/opt/gufo/gufo.env
LimitMEMLOCK=infinity
ExecStartPre=/usr/local/bin/gufo-model-fetch
ExecStart=/usr/local/bin/gufo serve ${GUFO_MODALITY} --model ${GUFO_MODEL} --host ${GUFO_HOST} --port ${GUFO_PORT} $GUFO_SERVER_ARGS $GUFO_ARGS
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q gufo
# The first start downloads both Qwen4 shards (about 36 GB) in the background.
systemctl start --no-block gufo
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
