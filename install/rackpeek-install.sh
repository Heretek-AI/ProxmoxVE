#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Timmoth/RackPeek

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

# RackPeek's canonical install is its multi-arch Docker image
# (aptacode/rackpeek, port 8080). Resolve the newest upstream release:
# GitHub tag "RackPeek-X.Y.Z" maps to Docker Hub tag "vX.Y.Z".
# Fall back to "latest" if the release cannot be resolved.
IMAGE_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/Timmoth/RackPeek/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null | sed 's/^RackPeek-v\{0,1\}/v/')" || IMAGE_TAG=""
if [[ ! "$IMAGE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  IMAGE_TAG="latest"
fi

msg_info "Creating RackPeek Directories"
mkdir -p /opt/rackpeek/config
# The image runs as UID 1654 (APP_UID) and needs the bind-mounted config
# directory writable so it can create config.yaml and its DataProtection
# keys there (upstream README/install guide requirement for bind mounts).
chown 1654:0 /opt/rackpeek/config
chmod 0775 /opt/rackpeek/config
msg_ok "Created RackPeek Directories"

msg_info "Creating RackPeek Compose File"
cat <<EOF >/opt/rackpeek/docker-compose.yml
services:
  rackpeek:
    image: aptacode/rackpeek:${IMAGE_TAG}
    container_name: rackpeek
    restart: unless-stopped
    ports:
      - "8080:8080"
    volumes:
      - ./config:/app/config
    environment:
      - RPK_YAML_DIR=/app/config
EOF
msg_ok "Created RackPeek Compose File"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/rackpeek.service
[Unit]
Description=RackPeek - Infrastructure Inventory (Docker)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/rackpeek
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

msg_info "Pulling RackPeek Image (aptacode/rackpeek:${IMAGE_TAG})"
cd /opt/rackpeek || exit
$STD docker compose pull
msg_ok "Pulled RackPeek Image"

msg_info "Starting RackPeek Service"
systemctl enable -q --now rackpeek
msg_ok "Started RackPeek Service"

motd_ssh
customize
cleanup_lxc
