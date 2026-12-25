#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/l4rm4nd/VoucherVault
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# VoucherVault's upstream-supported Linux delivery is its official Docker
# Compose stack (docker/docker-compose-sqlite.yml in README.md "Usage":
# l4rm4nd/vouchervault + redis:7-alpine, SQLite in ./volume-data/database,
# web portal on port 8000). This script follows that stack honestly in an
# unprivileged Debian 13 LXC instead of inventing a native install.
#
# Image tags are pinned to series lines, as upstream recommends ("pinning
# a minor version series tag such as 1.32.x ... is safer for automatic
# upgrades"): VOUCHERVAULT_IMAGE_TAG=1.32.x moves with 1.32.x patches but
# does not silently jump to a new minor, and REDIS_IMAGE_TAG=7-alpine
# moves within Redis 7. Bump either tag in /opt/vouchervault/.env to move
# lines deliberately, after backing up /opt/vouchervault/volume-data.
VOUCHERVAULT_IMAGE_TAG="1.32.x"
REDIS_IMAGE_TAG="7-alpine"
VOUCHERVAULT_DIR="/opt/vouchervault"

# DOMAIN is mandatory upstream: it defines Django ALLOWED_HOSTS and
# CSRF_TRUSTED_ORIGINS, and may be a comma-separated list of FQDNs/IPs.
# Default to this container's IP so unattended installs work, and let
# operators override with var_vouchervault_domain (e.g. before running
# ct/vouchervault.sh) or by editing DOMAIN in ${VOUCHERVAULT_DIR}/.env
# and restarting the service. DOMAIN is written verbatim into .env, so
# reject anything that is not a plain comma-separated host/IP list
# before it can inject extra .env lines.
VOUCHERVAULT_DOMAIN="${var_vouchervault_domain:-${LOCAL_IP:-}}"
if [[ -z "$VOUCHERVAULT_DOMAIN" || ${#VOUCHERVAULT_DOMAIN} -gt 512 ||
  ! "$VOUCHERVAULT_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(,[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)*$ ||
  "$VOUCHERVAULT_DOMAIN" == *".."* || "$VOUCHERVAULT_DOMAIN" == *".-"* ||
  "$VOUCHERVAULT_DOMAIN" == *"-."* ]]; then
  msg_error "Invalid or missing VoucherVault DOMAIN '${VOUCHERVAULT_DOMAIN}': use an FQDN or IP address (or a comma-separated list such as vouchers.example.com,192.0.2.10), e.g. set var_vouchervault_domain before running ct/vouchervault.sh."
  exit 1
fi

# Schedule/expiry behaviour depends on the timezone. UTC keeps unattended
# installs working; set var_vouchervault_tz (e.g. Europe/Berlin, upstream's
# compose default) before running ct/vouchervault.sh, or edit TZ in
# ${VOUCHERVAULT_DIR}/.env and restart the service. TZ is written verbatim
# into ${VOUCHERVAULT_DIR}/.env, so reject anything that is not a plain
# tzdata zone name (letters, digits, /, _, +, -) before it can inject
# extra .env lines or break compose interpolation.
VOUCHERVAULT_TZ="${var_vouchervault_tz:-UTC}"
if [[ ! "$VOUCHERVAULT_TZ" =~ ^[A-Za-z0-9_/+-]+$ ]]; then
  msg_error "Invalid timezone '${VOUCHERVAULT_TZ}': use a tzdata zone name such as UTC or Europe/Berlin."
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

msg_info "Installing VoucherVault ${VOUCHERVAULT_IMAGE_TAG}"
# Upstream persists the SQLite database (and uploads) in the
# ./volume-data/database bind mount at /opt/app/database, and the app
# container runs as www-data (UID/GID 33) and refuses to start unless it
# can read/write that directory. Create it owned by 33:33 here so the
# first start does not fail on volume permissions.
install -d -m 0755 "${VOUCHERVAULT_DIR}"
install -d -m 0755 "${VOUCHERVAULT_DIR}/volume-data/database"
$STD chown -R 33:33 "${VOUCHERVAULT_DIR}/volume-data/database"

# Minimal compose stack following upstream docker/docker-compose-sqlite.yml:
# app (SQLite, port 8000) plus redis:7-alpine for the Django-Celery-Beat
# expiry-notification tasks. Values are interpolated from the adjacent
# .env file (also read explicitly via --env-file), exactly as upstream's
# sample compose does; SECRET_KEY is required there so a missing secret
# fails fast instead of silently generating a per-start key.
cat >"${VOUCHERVAULT_DIR}/docker-compose.yml" <<'COMPOSEEOF'
services:
  app:
    image: "l4rm4nd/vouchervault:${VOUCHERVAULT_IMAGE_TAG:-1.32.x}"
    container_name: vouchervault
    restart: unless-stopped
    environment:
      - DOMAIN=${DOMAIN:-localhost}
      - SECURE_COOKIES=${SECURE_COOKIES:-False}
      - EXPIRY_THRESHOLD_DAYS=${EXPIRY_THRESHOLD_DAYS:-90}
      - TZ=${TZ:-UTC}
      - SECRET_KEY=${SECRET_KEY:?Set SECRET_KEY in .env}
    ports:
      - "8000:8000"
    volumes:
      - ./volume-data/database:/opt/app/database

  redis:
    image: "redis:${REDIS_IMAGE_TAG:-7-alpine}"
    container_name: vouchervault-redis
    restart: unless-stopped
    expose:
      - "6379"
COMPOSEEOF

# .env sits next to the compose file and is read by compose interpolation.
# It holds the generated Django SECRET_KEY, so it is written under a
# restrictive umask and kept mode 600; it is never committed and never
# printed. verb_ip6 enables `set -x` under dev_mode=trace, which would
# echo the secret to stderr; suspend tracing around secret handling and
# restore the prior state afterwards.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
VOUCHERVAULT_SECRET_KEY="$(openssl rand -hex 32)"
ENV_TMP="$(mktemp)"
(
  umask 077
  {
    printf 'VOUCHERVAULT_IMAGE_TAG=%s\n' "$VOUCHERVAULT_IMAGE_TAG"
    printf 'REDIS_IMAGE_TAG=%s\n' "$REDIS_IMAGE_TAG"
    printf 'DOMAIN=%s\n' "$VOUCHERVAULT_DOMAIN"
    printf 'SECURE_COOKIES=False\n'
    printf 'EXPIRY_THRESHOLD_DAYS=90\n'
    printf 'TZ=%s\n' "$VOUCHERVAULT_TZ"
    printf 'SECRET_KEY=%s\n' "$VOUCHERVAULT_SECRET_KEY"
  } >"$ENV_TMP"
)
chmod 0600 "$ENV_TMP"
mv "$ENV_TMP" "${VOUCHERVAULT_DIR}/.env"
chmod 0600 "${VOUCHERVAULT_DIR}/.env"
unset VOUCHERVAULT_SECRET_KEY ENV_TMP
if ((trace_was_on)); then set -x; fi

# Re-download/updater used by update_script in ct/vouchervault.sh. It re-pulls
# the pinned image series lines and recreates the containers; all state lives
# in the ./volume-data bind mount, so no data backup step is needed here
# (operators should still back up /opt/vouchervault/volume-data before
# updating, per upstream backup guidance).
cat >"${VOUCHERVAULT_DIR}/vouchervault-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/vouchervault
if ! docker compose -f /opt/vouchervault/docker-compose.yml --env-file /opt/vouchervault/.env pull; then
  printf 'docker compose pull failed; check journalctl -u vouchervault.\n' >&2
  exit 1
fi
docker compose -f /opt/vouchervault/docker-compose.yml --env-file /opt/vouchervault/.env up -d --remove-orphans
UPDATEEOF
chmod +x "${VOUCHERVAULT_DIR}/vouchervault-update.src"
msg_ok "Installed VoucherVault ${VOUCHERVAULT_IMAGE_TAG}"

msg_info "Creating systemd service"
cat >/etc/systemd/system/vouchervault.service <<'SVCEOF'
[Unit]
Description=VoucherVault voucher and gift-card manager (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/vouchervault
ExecStart=/usr/bin/docker compose -f /opt/vouchervault/docker-compose.yml --env-file /opt/vouchervault/.env up -d --remove-orphans
ExecStop=/usr/bin/docker compose -f /opt/vouchervault/docker-compose.yml --env-file /opt/vouchervault/.env down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting VoucherVault"
$STD docker compose -f "${VOUCHERVAULT_DIR}/docker-compose.yml" --env-file "${VOUCHERVAULT_DIR}/.env" pull
$STD systemctl enable --now vouchervault
msg_ok "Started VoucherVault"

motd_ssh
customize
cleanup_lxc
