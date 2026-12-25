#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/arpanghosh8453/open-dronelog | https://www.opendronelog.com

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer header block, like every Heretek install script: the repo URL
# default above identifies this script's repository. The guest-side setup
# stays the FUNCTIONS_FILE_PATH source below (exported by the host-side
# core when it runs this script inside the container); the ct-style
# core/build.func loads must NOT be copied in here - on the host they
# dispatch container creation and would re-run it inside the guest.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Open DroneLog ships two different builds and only one is a server:
# the Linux .deb (open-dronelog_4.0.0_linux_amd64.deb) is the Tauri v2
# desktop GUI (/usr/bin/open-dronelog, Depends: libwebkit2gtk-4.1-0,
# libgtk-3-0; a .desktop entry and no systemd unit or HTTP listener),
# so it cannot serve a browser from a headless LXC. The web build
# (Axum API on PORT 3001 behind nginx on port 80, DuckDB database and
# config under DATA_DIR=/data/drone-logbook) is published only as the
# GHCR image ghcr.io/arpanghosh8453/open-dronelog, which is upstream's
# documented "Docker deployment (Self-hosted Web)". This installer
# therefore follows the pentagi pattern: Docker inside the LXC, a
# compose stack under /opt/open-dronelog, and a systemd unit wrapping
# docker compose. Data persists in the named volume
# open-dronelog_drone-data mounted at /data/drone-logbook (the
# flights.db DuckDB database, config.json, and uploaded files);
# upstream's own compose file uses a named volume, and the image's
# /data/drone-logbook directory ownership makes a plain bind mount
# of a host directory fail with Permission denied inside the
# container unless the host directory is made world-writable.
msg_info "Installing Dependencies"
$STD apt-get install -y \
  curl \
  wget \
  ca-certificates \
  gnupg \
  lsb-release \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  tee /etc/apt/sources.list.d/docker.list >/dev/null

$STD apt-get update
$STD apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
msg_ok "Installed Docker"

msg_info "Creating Directories"
mkdir -p /opt/open-dronelog
msg_ok "Created Directories"

OPEN_DRONELOG_VERSION="${var_open_dronelog_version:-4.0.0}"
if [[ -z "$OPEN_DRONELOG_VERSION" || "$OPEN_DRONELOG_VERSION" == "null" ]]; then
  OPEN_DRONELOG_VERSION="4.0.0"
fi
OPEN_DRONELOG_PORT="${var_open_dronelog_port:-8080}"

msg_info "Writing Open DroneLog Configuration"
cat <<EOF >/opt/open-dronelog/.env
OPEN_DRONELOG_VERSION=${OPEN_DRONELOG_VERSION}
OPEN_DRONELOG_PORT=${OPEN_DRONELOG_PORT}
DATA_DIR=/data/drone-logbook
RUST_LOG=info
KEEP_UPLOADED_FILES=true
# External agent (MCP) access is disabled by default; tokens are
# created per profile in Settings after enabling this.
ODL_MCP_ENABLED=false
# Recommended before exposing the web UI beyond a trusted LAN: set a
# master password required to create or delete profiles, and lock
# individual profiles with passwords in the UI. When unset, anyone
# who can reach the UI can create and delete profiles. Then uncomment
# the PROFILE_CREATION_PASS line in docker-compose.yml and restart.
# PROFILE_CREATION_PASS=change-me
# Optional: supply your own DJI developer API key instead of the
# bundled default (better rate limits for log decryption key fetch).
# DJI_API_KEY=
# Optional: automatic import from a folder mounted into the container
# (see docker-compose.yml). SYNC_LOGS_PATH=/sync-logs
EOF
chmod 600 /opt/open-dronelog/.env
msg_ok "Wrote Configuration"

msg_info "Writing Docker Compose File"
cat <<'EOF' >/opt/open-dronelog/docker-compose.yml
services:
  open-dronelog:
    image: ghcr.io/arpanghosh8453/open-dronelog:${OPEN_DRONELOG_VERSION:-4.0.0}
    container_name: open-dronelog
    hostname: open-dronelog
    restart: unless-stopped
    ports:
      - "${OPEN_DRONELOG_PORT:-8080}:80"
    volumes:
      - drone-data:/data/drone-logbook
      # Optional: mount a folder of flight logs for automatic import,
      # then set SYNC_LOGS_PATH=/sync-logs in .env (see upstream README).
      # - /path/to/your/drone/logs:/sync-logs:ro
    environment:
      - DATA_DIR=/data/drone-logbook
      - RUST_LOG=${RUST_LOG:-info}
      - KEEP_UPLOADED_FILES=${KEEP_UPLOADED_FILES:-true}
      - ODL_MCP_ENABLED=${ODL_MCP_ENABLED:-false}
      # - PROFILE_CREATION_PASS=${PROFILE_CREATION_PASS}
      # - DJI_API_KEY=${DJI_API_KEY}
      # - SYNC_LOGS_PATH=${SYNC_LOGS_PATH}

volumes:
  drone-data:
EOF
msg_ok "Wrote Compose File"

msg_info "Creating Systemd Service"
cat <<EOF >/etc/systemd/system/open-dronelog.service
[Unit]
Description=Open DroneLog - Drone Flight Log Analyzer
After=network.target network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/open-dronelog
EnvironmentFile=/opt/open-dronelog/.env
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=always
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Systemd Service"

msg_info "Pulling Open DroneLog Image"
cd /opt/open-dronelog || exit
$STD docker compose pull
msg_ok "Pulled Open DroneLog Image"

msg_info "Starting Open DroneLog Service"
systemctl daemon-reload
$STD systemctl enable --now open-dronelog
msg_ok "Started Open DroneLog Service"

# systemctl enable --now succeeds once docker compose up was spawned; with
# Type=simple it does not prove the container is running. Confirm it
# before writing the version marker below, otherwise a failed first
# deployment would be recorded as the installed release.
started=0
for attempt in $(seq 1 12); do
  if docker inspect -f '{{.State.Running}}' open-dronelog 2>/dev/null | grep -qx true; then
    started=1
    break
  fi
  sleep 5
done
if [[ "${started}" -ne 1 ]]; then
  msg_error "Open DroneLog container did not reach a running state after start; check: docker compose -f /opt/open-dronelog/docker-compose.yml logs"
  exit 1
fi

# Version marker read by check_for_gh_release in ct/open-dronelog.sh
# (~/.open-dronelog). Without it, an absent marker reads as "not
# current" and every /usr/bin/update re-runs the update sequence.
printf '%s\n' "${OPEN_DRONELOG_VERSION}" >"${HOME:-/root}/.open-dronelog"

motd_ssh
customize
cleanup_lxc
