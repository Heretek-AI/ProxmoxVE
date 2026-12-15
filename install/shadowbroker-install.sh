#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/BigBodyCobain/Shadowbroker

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

# ShadowBroker's canonical install is Docker Compose running the pre-built
# GHCR images (ghcr.io/bigbodycobain/shadowbroker-backend / -frontend, the
# same images upstream's docker compose pull fetches — verified live
# 2026-12-15: tags 0.4.0..0.9.86 published for linux/amd64 and linux/arm64).
# Resolve the newest upstream release: GitHub release tags are vX.Y.Z while
# the GHCR images are published without the leading "v". Fall back to
# "latest" if the release cannot be resolved.
IMAGE_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/BigBodyCobain/Shadowbroker/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^v//')" || IMAGE_TAG=""
if [[ ! "$IMAGE_TAG" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  IMAGE_TAG="latest"
fi

msg_info "Creating shadowbroker Directories"
mkdir -p /opt/shadowbroker
msg_ok "Created shadowbroker Directories"

msg_info "Creating shadowbroker Environment"
# Upstream Compose refuses to start without ADMIN_KEY (at least 32 random
# characters). Generate one once here — the same openssl recipe the upstream
# README quickstart documents — and never rotate it on reinstall: it is the
# operator key every browser signs in with in LAN mode. The file is
# root-only because it will hold the operator's optional upstream API keys
# (OpenSky, AIS, Global Fishing Watch, Windy, ...) as well. Empty
# placeholders mirror upstream's .env.example; unknown keys are ignored by
# Compose, and filling a value only takes effect after a restart.
if [[ ! -f /opt/shadowbroker/.env ]]; then
  shadowbroker_admin_key="$(openssl rand -hex 32)"
  (
    umask 077
    cat >/opt/shadowbroker/.env <<EOF
# ShadowBroker secrets and optional upstream API keys. This file is read by
# Docker Compose (placed next to docker-compose.yml, per upstream) and must
# stay root-only. Never commit a copy of it anywhere.
# Required operator key (>= 32 random characters upstream). Generated once
# at install time; back it up with the container and sign in with it in the
# dashboard (Settings). LAN mode (below) requires every browser to sign in
# with this key first.
ADMIN_KEY=${shadowbroker_admin_key}
# Optional upstream feed keys (see upstream .env.example for details).
# OpenSky Network OAuth2 (free registration) enables airplane telemetry;
# without it the flights layer falls back to ADS-B-only with gaps.
OPENSKY_CLIENT_ID=
OPENSKY_CLIENT_SECRET=
AIS_API_KEY=
GFW_API_TOKEN=
WINDY_API_KEY=
CARTO_API_KEY=
AIRFRAMES_API_KEY=
FINNHUB_API_KEY=
EOF
  )
  chmod 0600 /opt/shadowbroker/.env
fi
msg_ok "Created shadowbroker Environment"

msg_info "Creating shadowbroker Compose File"
# Adapted from upstream's docker-compose.yml, trimmed to the keys this
# installer manages. Honest deviations, all documented in the site notes:
# - LAN mode is on (BIND=0.0.0.0 + SHADOWBROKER_LAN_MODE=1 + CORS_ORIGINS
#   pinned to this container's IP, mirroring upstream's 'make up-lan') so
#   the dashboard is reachable from the LAN instead of loopback-only.
#   Without LAN mode anyone who can open a 0.0.0.0-bound dashboard gets
#   full operator control (upstream README warning).
# - The backend host port stays loopback-only (127.0.0.1:8000) exactly as
#   upstream publishes it for local diagnostics; the browser only needs
#   the frontend on 3000.
# - backend_data is a named Docker volume (upstream default), so operator
#   state (pins, mesh keys, AI-agent credentials) survives image swaps.
# - Every optional upstream feed knob defaults to upstream's own default
#   when unset by Compose interpolation; set a value in /opt/shadowbroker/.env
#   (e.g. NEWS_ENABLED) and restart to change it.
cat <<EOF >/opt/shadowbroker/docker-compose.yml
services:
  backend:
    image: ghcr.io/bigbodycobain/shadowbroker-backend:${IMAGE_TAG}
    container_name: shadowbroker-backend
    ports:
      - "127.0.0.1:\${BACKEND_PORT:-8000}:8000"
    environment:
      - ADMIN_KEY=\${ADMIN_KEY:?Set ADMIN_KEY to at least 32 random characters in .env}
      - OPENSKY_CLIENT_ID=\${OPENSKY_CLIENT_ID:-}
      - OPENSKY_CLIENT_SECRET=\${OPENSKY_CLIENT_SECRET:-}
      - AIS_API_KEY=\${AIS_API_KEY:-}
      - GFW_API_TOKEN=\${GFW_API_TOKEN:-}
      - WINDY_API_KEY=\${WINDY_API_KEY:-}
      - CARTO_API_KEY=\${CARTO_API_KEY:-}
      - AIRFRAMES_API_KEY=\${AIRFRAMES_API_KEY:-}
      - FINNHUB_API_KEY=\${FINNHUB_API_KEY:-}
      - SHADOWBROKER_LAN_MODE=1
      - CORS_ORIGINS=http://${LOCAL_IP}:3000
      - SHADOWBROKER_ALLOWED_ORIGINS=\${SHADOWBROKER_ALLOWED_ORIGINS:-}
      - SHADOWBROKER_TRUSTED_FRONTEND_HOSTS=frontend,shadowbroker-frontend
      - MESH_INFONET_FLEET_JOIN=\${MESH_INFONET_FLEET_JOIN:-true}
      - MESH_INFONET_ALLOW_CLEARNET_SYNC=\${MESH_INFONET_ALLOW_CLEARNET_SYNC:-false}
      - MESH_MQTT_ENABLED=\${MESH_MQTT_ENABLED:-false}
      - NEWS_ENABLED=\${NEWS_ENABLED:-true}
      - TELEGRAM_OSINT_ENABLED=\${TELEGRAM_OSINT_ENABLED:-true}
    volumes:
      - backend_data:/app/data
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8000/api/health"]
      interval: 15s
      timeout: 10s
      retries: 5
      start_period: 60s
    deploy:
      resources:
        limits:
          memory: \${BACKEND_MEMORY_LIMIT:-4G}
          cpus: '2'

  frontend:
    image: ghcr.io/bigbodycobain/shadowbroker-frontend:${IMAGE_TAG}
    container_name: shadowbroker-frontend
    ports:
      - "0.0.0.0:\${FRONTEND_PORT:-3000}:3000"
    environment:
      - BACKEND_URL=http://backend:8000
      - ADMIN_KEY=\${ADMIN_KEY:?Set ADMIN_KEY to at least 32 random characters in .env}
      - SHADOWBROKER_LAN_MODE=1
      - SHADOWBROKER_ALLOWED_ORIGINS=\${SHADOWBROKER_ALLOWED_ORIGINS:-}
    depends_on:
      backend:
        condition: service_healthy
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "wget", "-q", "--spider", "http://127.0.0.1:3000/"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 20s
    deploy:
      resources:
        limits:
          memory: 512M
          cpus: '1'

volumes:
  backend_data:
EOF
msg_ok "Created shadowbroker Compose File"

msg_info "Creating shadowbroker Service"
cat <<'EOF' >/etc/systemd/system/shadowbroker.service
[Unit]
Description=Shadowbroker OSINT dashboard (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/shadowbroker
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
msg_ok "Created shadowbroker Service"

msg_info "Pulling Shadowbroker Images (ghcr.io/bigbodycobain/shadowbroker-backend:${IMAGE_TAG}, ghcr.io/bigbodycobain/shadowbroker-frontend:${IMAGE_TAG})"
cd /opt/shadowbroker || exit 1
$STD docker compose pull
msg_ok "Pulled Shadowbroker Images"

msg_info "Starting ${APP:-Shadowbroker} Service"
systemctl enable -q --now shadowbroker
# Type=simple with ExecStart=docker compose up: systemd returns as soon as
# the compose process forks. Poll the frontend over loopback with a bounded
# probe (the backend healthchecks healthy before the frontend starts, and
# its first feed warm-up is slow) and fail the install if it never answers.
shadowbroker_ready=0
for shadowbroker_attempt in $(seq 1 30); do
  if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:3000/" >/dev/null 2>&1; then
    shadowbroker_ready=1
    break
  fi
  if [[ "${shadowbroker_attempt}" -lt 30 ]]; then
    sleep 10
  fi
done
if [[ "${shadowbroker_ready}" -ne 1 ]]; then
  msg_error "Shadowbroker did not become reachable on port 3000 within ~5 minutes. Check: journalctl -u shadowbroker"
  exit 1
fi
msg_ok "Started Shadowbroker Service"

motd_ssh
customize
cleanup_lxc
