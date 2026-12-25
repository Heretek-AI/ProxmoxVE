#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cioraneanu/firefly-pico

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

# Firefly Pico's canonical install is its multi-container Docker image
# (cioraneanu/firefly-pico, port 80 in-container, published as 6976).
# The image bundles nginx + PHP-FPM + Laravel backend + Nuxt frontend +
# Redis/Horizon and uses SQLite by default (DB_CONNECTION=sqlite); its
# data/app_key is auto-generated on first start inside the data volume
# (/var/www/html/database/data). GitHub releases carry no binary assets
# — upstream is Docker-only. Resolve the newest upstream release tag
# (GitHub tag maps 1:1 to the Docker Hub tag); fall back to "latest" if
# the release cannot be resolved.
IMAGE_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/cioraneanu/firefly-pico/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null)" || IMAGE_TAG=""
if [[ ! "$IMAGE_TAG" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  IMAGE_TAG="latest"
fi

# FIREFLY_URL points Pico at the existing Firefly III instance. Upstream
# requires a reachable URL (IP:port such as http://192.168.1.10:8080, or a
# DNS name behind a reverse proxy). Default to this container's own IP
# (the common lab layout: Firefly III as its own LXC); unattended installs
# can set var_firefly_url. FIREFLY_URL is only a default — Pico asks for
# the Firefly III address again during first-run setup if needed.
FIREFLY_URL="${var_firefly_url:-http://${LOCAL_IP}}"

msg_info "Creating Firefly Pico Directories"
mkdir -p /opt/firefly-pico/data
mkdir -p /opt/firefly-pico/icons
# The image runs as www-data (UID 82 in Alpine) — upstream requires the
# bind-mounted data directory writable so it can create its SQLite
# database (database/database.sqlite) and the auto-generated app_key.
# chown to the container's www-data UID/GID; fall back gracefully if the
# names do not resolve inside the LXC.
chown -R 82:82 /opt/firefly-pico/data 2>/dev/null || chown -R www-data:www-data /opt/firefly-pico/data || true
chmod 0775 /opt/firefly-pico/data
msg_ok "Created Firefly Pico Directories"

msg_info "Creating Firefly Pico Compose File"
cat <<EOF >/opt/firefly-pico/docker-compose.yml
services:
  firefly-pico:
    image: cioraneanu/firefly-pico:${IMAGE_TAG}
    container_name: firefly-pico
    restart: unless-stopped
    ports:
      - "6976:80"
    environment:
      - FIREFLY_URL=${FIREFLY_URL}
      # Optional: APP_KEY (base64: + 32 bytes) encrypts the assistant API
      # keys users save; upstream auto-generates and stores it in the data
      # volume on first start when unset, so it survives upgrades.
      # - APP_KEY=base64:<32-byte-key>
      # Optional Ramble AI assistant (any OpenAI-compatible API) and voice
      # transcription endpoints — leave unset for the built-in assistant.
      # - ASSISTANT_LLM_ENDPOINT=https://api.openai.com/v1/chat/completions
      # - ASSISTANT_LLM_MODEL=gpt-4o-mini
      # - ASSISTANT_LLM_API_KEY=your-api-key
      # - ASSISTANT_TRANSCRIPTION_ENDPOINT=https://api.openai.com/v1/audio/transcriptions
      # - ASSISTANT_TRANSCRIPTION_MODEL=gpt-4o-mini-transcribe
      # - ASSISTANT_TRANSCRIPTION_API_KEY=your-api-key
      # - ASSISTANT_ALLOW_PRIVATE_ENDPOINTS=true
    volumes:
      - ./data:/var/www/html/database/data
      # Optional custom icons (.svg/.png/.webp/.jpg) for the icon picker.
      - ./icons:/var/www/html/storage/app/custom-icons:ro
EOF
msg_ok "Created Firefly Pico Compose File"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/firefly-pico.service
[Unit]
Description=Firefly Pico - Firefly III companion (Docker)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/firefly-pico
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=always
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Pulling Firefly Pico Image (cioraneanu/firefly-pico:${IMAGE_TAG})"
cd /opt/firefly-pico || exit
$STD docker compose pull
msg_ok "Pulled Firefly Pico Image"

msg_info "Starting Firefly Pico Service"
systemctl enable -q --now firefly-pico
msg_ok "Started Firefly Pico Service"

motd_ssh
customize
cleanup_lxc
