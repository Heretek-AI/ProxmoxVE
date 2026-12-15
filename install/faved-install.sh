#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/denho/faved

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

# Faved's canonical install is its Docker image (denho/faved, port
# 8080:80; storage mounted at /var/www/html/storage). Resolve the newest
# upstream release: GitHub tag "vX.Y.Z" maps to Docker Hub tag "X.Y.Z"
# (upstream's publishing workflow strips the leading "v"; verified
# live: denho/faved:v2.10.1 is HTTP 404 on Docker Hub, 2.10.1 is 200).
# Strip the "v" before using it as the image tag. Fall back to
# "latest" if the release cannot be resolved.
IMAGE_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/denho/faved/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null)" || IMAGE_TAG=""
if [[ "$IMAGE_TAG" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  IMAGE_TAG="${BASH_REMATCH[1]}"
else
  IMAGE_TAG="latest"
fi

msg_info "Creating Faved Directories"
mkdir -p /opt/faved/storage
# The image runs Apache/PHP as www-data (UID 33) and needs the bind-mounted
# storage directory writable so it can create the SQLite database and the
# img/ directory there on first run (upstream Quick Installation mounts a
# named volume at the same path).
chown 33:33 /opt/faved/storage
chmod 0775 /opt/faved/storage
msg_ok "Created Faved Directories"

msg_info "Creating Faved Compose File"
cat <<EOF >/opt/faved/docker-compose.yml
services:
  apache-php:
    image: denho/faved:${IMAGE_TAG}
    container_name: faved-web-app
    restart: unless-stopped
    working_dir: /var/www/html
    volumes:
      - ./storage:/var/www/html/storage
    ports:
      - "8080:80"
EOF
msg_ok "Created Faved Compose File"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/faved.service
[Unit]
Description=Faved - Bookmark Manager (Docker)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/faved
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

msg_info "Pulling Faved Image (denho/faved:${IMAGE_TAG})"
cd /opt/faved || exit
$STD docker compose pull
msg_ok "Pulled Faved Image"

msg_info "Starting Faved Service"
systemctl enable -q --now faved
msg_ok "Started Faved Service"

motd_ssh
customize
cleanup_lxc
