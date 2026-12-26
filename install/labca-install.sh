#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hakwerk/labca

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# LABCA_FQDN is baked into the generated nginx/Caddy config and the Boulder
# issuer config by the control container. Upstream requires a DNS name with
# a dot (has_domain()): an IP address or dot-less name is refused, and the
# first value is persisted into config.json in the ldata volume, where
# upstream get_fqdn() keeps returning the saved value even after .env is
# edited. There is therefore no IP fallback here: require a DNS name with
# a dot before any persistent configuration exists. Preset
# var_labca_fqdn (exported by ct/labca.sh, which seeds ca.labca.local when
# unset) for unattended runs; prompt only on a real controlling terminal,
# because installer scripts are fed to the container on stdin, so a plain
# read would consume the rest of this script or return empty at end of
# file in unattended harness runs (stdin from /dev/null). When no value
# arrives through either path, seed the same placeholder so a local first
# install still works.
LABCA_EMPTY=""
LABCA_FQDN_PLACEHOLDER="ca.labca.local"
LABCA_FQDN="${var_labca_fqdn:-$LABCA_EMPTY}"
if [[ -z "${LABCA_FQDN}" && -r /dev/tty ]] && (: </dev/tty >/dev/tty) 2>/dev/null; then
  echo "${TAB3}Enter the LabCA FQDN (DNS name for this CA, e.g. ca.example.com; leave empty for ${LABCA_FQDN_PLACEHOLDER}): " >/dev/tty
  read -r -p "${TAB3}LabCA FQDN: " LABCA_FQDN </dev/tty || LABCA_FQDN="${LABCA_EMPTY}"
fi
if [[ -z "${LABCA_FQDN}" ]]; then
  LABCA_FQDN="${LABCA_FQDN_PLACEHOLDER}"
  msg_info "No var_labca_fqdn preset and no terminal prompt answered; using placeholder FQDN ${LABCA_FQDN_PLACEHOLDER} (set var_labca_fqdn=ca.example.com before creating the container for a real DNS name)"
fi
# Validate per DNS label (RFC 1035): upstream persists the first value
# into config.json, so ca..example.com (empty label), labels over 63
# octets, names over 253 octets, and labels starting/ending with a
# hyphen must be rejected here, before anything is saved.
LABCA_LABEL_OK=1
if [[ -z "$LABCA_FQDN" || ${#LABCA_FQDN} -gt 253 || ! "$LABCA_FQDN" =~ ^[A-Za-z0-9.-]+$ ]] ||
  [[ ! "$LABCA_FQDN" == *.* ]] || [[ "$LABCA_FQDN" == .* ]] || [[ "$LABCA_FQDN" == *. ]] ||
  [[ "$LABCA_FQDN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  LABCA_LABEL_OK=0
else
  IFS='.' read -ra LABCA_LABELS <<<"$LABCA_FQDN"
  for LABCA_LABEL in "${LABCA_LABELS[@]}"; do
    if [[ -z "$LABCA_LABEL" || ${#LABCA_LABEL} -gt 63 ||
      ! "$LABCA_LABEL" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]; then
      LABCA_LABEL_OK=0
      break
    fi
  done
fi
if [[ "$LABCA_LABEL_OK" != "1" ]]; then
  msg_error "Invalid FQDN '${LABCA_FQDN}': a DNS name containing a dot is required (e.g. ca.example.com); an IP address cannot be used. For an existing install that already saved an IP, also fix the saved value: stop the stack (systemctl stop labca), edit config.json at the root of the labca_ldata volume (/opt/labca/data/config.json in the control container, \"fqdn\" key), set LABCA_FQDN in ${LABCA_DIR}/.env to the same DNS name, then systemctl start labca. Editing .env alone is not enough because upstream keeps the saved config.json value."
  exit 1
fi
unset LABCA_LABEL LABCA_LABELS LABCA_LABEL_OK LABCA_EMPTY LABCA_FQDN_PLACEHOLDER

msg_info "Installing LabCA ${LABCA_VERSION}"
install -d -m 0755 "$LABCA_DIR"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${LABCA_DIR}/docker-compose.yml.tmp" \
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
