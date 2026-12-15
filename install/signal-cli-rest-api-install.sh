#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bbernhard/signal-cli-rest-api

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
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

# Signal CLI REST API's canonical install is the upstream Docker image
# bbernhard/signal-cli-rest-api (port 8080, data under
# /home/.local/share/signal-cli inside the container). Pinned to the
# 0.102 release (GitHub tag 0.102 == Docker Hub tag 0.102 == latest at
# verification time, 2026-11-21 image index
# sha256:6b35b3527459aec9c459398de33f4f229239b3f17b0989d4bceb5191ad71fca9)
# so a reinstall is reproducible; /usr/bin/update resolves the newest
# upstream release tag and preserves the env file and data below.
SIGNAL_IMAGE_TAG="0.102"

# Bounded readiness probe against the upstream health endpoint
# (GET /v1/health). The systemd wrapper uses Type=simple with
# `docker compose up`, so the service reports active before the
# JVM-backed API (MODE=json-rpc) is actually serving.
signal_wait_healthy() {
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:8080/v1/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

msg_info "Creating Signal CLI REST API Directories"
mkdir -p /opt/signal-cli-rest-api /var/lib/signal-cli-rest-api/data
# The image runs as signal-api (UID/GID 1000 upstream) and needs the
# bind-mounted config directory writable; it holds the Signal
# registration password and cryptographic keys.
chown 1000:1000 /var/lib/signal-cli-rest-api/data
chmod 750 /var/lib/signal-cli-rest-api/data
msg_ok "Created Signal CLI REST API Directories"

msg_info "Creating Signal CLI REST API Environment"
# Written only if missing (a reinstall/update must never rotate the
# key). AUTH_KEY is generated at install time and stored mode 0600;
# it is passed to the container via the env file but is NOT enforced
# by upstream 0.102 (verified in src/main.go: no AUTH_KEY handling) —
# it does not authenticate the API. See the site notes.
(
  umask 077
  if [[ ! -f /opt/signal-cli-rest-api/signal-cli-rest-api.env ]]; then
    AUTH_KEY="$(openssl rand -hex 32)"
    cat <<EOF >/opt/signal-cli-rest-api/signal-cli-rest-api.env
# Signal CLI REST API environment (upstream env names).
# MODE=json-rpc runs a single signal-cli JVM daemon (fastest, more RAM).
MODE=json-rpc
PORT=8080
# Generated at install time (0600, never committed). Upstream 0.102
# does not enforce AUTH_KEY; it does not authenticate this API. Keep
# port 8080 on a trusted network or behind an authenticating proxy.
AUTH_KEY=${AUTH_KEY}
EOF
  fi
)
chmod 600 /opt/signal-cli-rest-api/signal-cli-rest-api.env
msg_ok "Created Signal CLI REST API Environment"

msg_info "Creating Signal CLI REST API Compose File"
cat <<EOF >/opt/signal-cli-rest-api/docker-compose.yml
services:
  signal-cli-rest-api:
    image: bbernhard/signal-cli-rest-api:${SIGNAL_IMAGE_TAG}
    container_name: signal-cli-rest-api
    restart: unless-stopped
    ports:
      - "8080:8080"
    volumes:
      - /var/lib/signal-cli-rest-api/data:/home/.local/share/signal-cli
    env_file:
      - ./signal-cli-rest-api.env
    security_opt:
      - no-new-privileges:true
EOF
msg_ok "Created Signal CLI REST API Compose File"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/signal-cli-rest-api.service
[Unit]
Description=Signal CLI REST API (Docker)
Documentation=https://github.com/bbernhard/signal-cli-rest-api
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/signal-cli-rest-api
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

msg_info "Pulling Signal CLI REST API Image (bbernhard/signal-cli-rest-api:${SIGNAL_IMAGE_TAG})"
cd /opt/signal-cli-rest-api || exit 1
$STD docker compose pull
msg_ok "Pulled Signal CLI REST API Image"

msg_info "Starting Signal CLI REST API Service"
systemctl enable -q --now signal-cli-rest-api
if ! signal_wait_healthy; then
  msg_error "Signal CLI REST API did not become healthy within 120 seconds. Check: journalctl -u signal-cli-rest-api"
  exit 1
fi
msg_ok "Started Signal CLI REST API Service"

motd_ssh
customize
cleanup_lxc
