#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hakwerk/labca

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. LabCA is delivered as a multi-container Docker
# Compose stack (build/docker-compose.yml at tag v26.04); the release
# labca-gui_*.deb assets are the GUI binary packaged for the gui image, not
# a standalone server, so the stack is deployed with Docker Compose.
# Upstream publishes no checksum/signature assets for the compose file, so
# the download is verified against the SHA-256 recorded here (re-verify
# before bumping: curl the same URL at the new tag and compare). The three
# LabCA images are pinned by the same 26.04 tag via LABCA_IMAGE_VERSION.
LABCA_VERSION="26.04"
LABCA_TAG="v26.04"
LABCA_COMPOSE_URL="https://raw.githubusercontent.com/hakwerk/labca/${LABCA_TAG}/build/docker-compose.yml"
LABCA_COMPOSE_SHA256="db282b3a77102f064180ad1a4dca592b86615474fcdbb3891ace94c6f8f4cf76"
LABCA_DIR="/opt/labca"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-compose-plugin \
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# LABCA_FQDN is baked into the generated nginx/Caddy config and the Boulder
# issuer config by the control container, and upstream refuses to start on
# an IP address alone (there must be a DNS name). Prompt for it (or take
# var_labca_fqdn) and fall back to the container IP when unattended.
LABCA_FQDN="${var_labca_fqdn:-}"
if [[ -z "$LABCA_FQDN" ]]; then
  read -rp "${TAB3}Enter the LabCA FQDN (DNS name for this CA, e.g. ca.example.com): " LABCA_FQDN || LABCA_FQDN=""
fi
if [[ -z "$LABCA_FQDN" ]]; then
  LABCA_FQDN="${IP:-127.0.0.1}"
  msg_warn "No FQDN given; using ${LABCA_FQDN}. LabCA needs a real DNS name before ACME will issue; set var_labca_fqdn or edit ${LABCA_DIR}/.env and restart."
fi
if [[ ! "$LABCA_FQDN" =~ ^[A-Za-z0-9._-]+$ ]]; then
  msg_error "Invalid FQDN: ${LABCA_FQDN}"
  exit 1
fi

msg_info "Installing LabCA ${LABCA_VERSION}"
install -d -m 0755 "$LABCA_DIR"
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "${LABCA_DIR}/docker-compose.yml.tmp" \
  "$LABCA_COMPOSE_URL"
if ! echo "${LABCA_COMPOSE_SHA256}  ${LABCA_DIR}/docker-compose.yml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded docker-compose.yml failed SHA-256 verification; refusing to install."
  rm -f "${LABCA_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${LABCA_DIR}/docker-compose.yml.tmp" "${LABCA_DIR}/docker-compose.yml"

# Pin image tags and the FQDN. .env sits next to the compose file and is
# read by both compose interpolation (LABCA_FQDN, LABCA_IMAGE_VERSION) and
# the labca-control container (LABCA_FQDN).
{
  echo "LABCA_FQDN=${LABCA_FQDN}"
  echo "LABCA_IMAGE_VERSION=${LABCA_VERSION}"
} >"${LABCA_DIR}/.env"
chmod 0644 "${LABCA_DIR}/.env"

# Re-download/updater used by update_script in ct/labca.sh. It re-pulls the
# stack images and recreates containers; data lives in named volumes, so no
# data backup step is needed here (operators should still export a LabCA
# backup from the GUI before updating a CA).
cat >"${LABCA_DIR}/labca-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/labca
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u labca.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${LABCA_DIR}/labca-update.src"
msg_ok "Installed LabCA ${LABCA_VERSION}"

msg_info "Creating systemd service"
cat >/etc/systemd/system/labca.service <<'SVCEOF'
[Unit]
Description=LabCA private ACME certificate authority (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/labca
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting LabCA"
$STD docker compose -f "${LABCA_DIR}/docker-compose.yml" --env-file "${LABCA_DIR}/.env" pull
$STD systemctl enable --now labca
msg_ok "Started LabCA"

motd_ssh
customize
cleanup_lxc
