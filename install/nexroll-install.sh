#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/JFLXCLOUD/NeXroll

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# NeXroll's upstream-supported Linux delivery is its official Docker image
# (docs/wiki/Docker.md: jbrns/nexroll, also ghcr.io/jflxcloud/nexroll); the
# Windows .exe installer is a desktop artifact and is not used here. The
# image tag is pinned to the 2.6 line: it moves with 2.6.x patch releases
# (each rebuilt weekly with a fresh yt-dlp) but does not silently jump to a
# new minor, whose database changes could make downgrading awkward. Bump
# NEXROLL_IMAGE_TAG in /opt/nexroll/.env to move lines deliberately, after
# backing up /opt/nexroll/data.
NEXROLL_IMAGE_TAG="2.6"
NEXROLL_DIR="/opt/nexroll"
# Schedule accuracy depends on the timezone. UTC keeps unattended installs
# working; set var_nexroll_tz (e.g. America/New_York) before running
# ct/nexroll.sh, or edit TZ in ${NEXROLL_DIR}/.env and restart the service.
NEXROLL_TZ="${var_nexroll_tz:-UTC}"
# TZ is written verbatim into ${NEXROLL_DIR}/.env, so reject anything that
# is not a plain tzdata zone name (letters, digits, /, _, +, -) before it
# can inject extra .env lines or break compose interpolation.
if [[ ! "$NEXROLL_TZ" =~ ^[A-Za-z0-9_/+-]+$ ]]; then
  msg_error "Invalid timezone '${NEXROLL_TZ}': use a tzdata zone name such as UTC or America/New_York."
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

msg_info "Installing NeXroll ${NEXROLL_IMAGE_TAG}"
install -d -m 0755 "${NEXROLL_DIR}/data/prerolls"

# Minimal compose stack following upstream docs/wiki/Docker.md: the app
# data (SQLite database, encrypted credentials, logs, thumbnails and, by
# default, the prerolls themselves) lives in the single /data bind mount.
# Upstream's sample compose mounts a placeholder host preroll path that
# does not exist on a fresh container, so it is not used verbatim.
cat >"${NEXROLL_DIR}/docker-compose.yml" <<'COMPOSEEOF'
services:
  nexroll:
    image: "jbrns/nexroll:${NEXROLL_IMAGE_TAG:-2.6}"
    container_name: nexroll
    restart: unless-stopped
    ports:
      - "9393:9393"
    environment:
      - TZ=${TZ:-UTC}
      - NEXROLL_PORT=9393
      - NEXROLL_DB_DIR=/data
      - NEXROLL_PREROLL_PATH=/data/prerolls
      - NEXROLL_SECRETS_DIR=/data
    volumes:
      - ./data:/data
COMPOSEEOF

# .env sits next to the compose file and is read by compose interpolation
# (NEXROLL_IMAGE_TAG for the image tag, TZ for the container timezone).
{
  echo "NEXROLL_IMAGE_TAG=${NEXROLL_IMAGE_TAG}"
  echo "TZ=${NEXROLL_TZ}"
} >"${NEXROLL_DIR}/.env"
chmod 0644 "${NEXROLL_DIR}/.env"

# Re-download/updater used by update_script in ct/nexroll.sh. It re-pulls
# the pinned image line and recreates the container; all state lives in
# the ./data bind mount, so no data backup step is needed here (operators
# should still back up /opt/nexroll/data before updating, per upstream).
cat >"${NEXROLL_DIR}/nexroll-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/nexroll
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u nexroll.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${NEXROLL_DIR}/nexroll-update.src"
msg_ok "Installed NeXroll ${NEXROLL_IMAGE_TAG}"

msg_info "Creating systemd service"
cat >/etc/systemd/system/nexroll.service <<'SVCEOF'
[Unit]
Description=NeXroll media-server preroll manager (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/nexroll
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting NeXroll"
$STD docker compose -f "${NEXROLL_DIR}/docker-compose.yml" --env-file "${NEXROLL_DIR}/.env" pull
$STD systemctl enable --now nexroll
msg_ok "Started NeXroll"

motd_ssh
customize
cleanup_lxc
