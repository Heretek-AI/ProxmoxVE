#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/devlikeapro/waha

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
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# WAHA publishes no Linux binary tarballs; the supported delivery is the
# official Docker image documented at
# https://waha.devlike.pro/docs/how-to/install/ and
# https://waha.devlike.pro/docs/how-to/engines/#docker-images
# (devlikeapro/waha). The NOWEB variant is used: it talks to WhatsApp Web
# over a WebSocket (Baileys) with no browser, so it needs far less CPU
# and memory than the Chromium-based WEBJS image, and it is the engine
# this installer configures via WHATSAPP_DEFAULT_ENGINE=NOWEB below.
# Both architecture images are pinned by digest — bump the tag AND the
# digest together when moving to a new WAHA release, and pull the digest
# from the registry manifest for the new tag before doing so.
WAHA_VERSION="2026.11.1"
WAHA_IMAGE_AMD64="devlikeapro/waha:noweb-${WAHA_VERSION}@sha256:64aa714ae0c25441e2e94f2bcc91ad2174656c5598d7861be4052c9fe5b53022"
WAHA_IMAGE_ARM64="devlikeapro/waha:noweb-arm-${WAHA_VERSION}@sha256:a16bc49fa4caf83ca1f0515223c147fccd71024380fb805f828736bfb9615b55"
WAHA_DIR="/opt/waha"

case "$(dpkg --print-architecture)" in
amd64) WAHA_IMAGE="${WAHA_IMAGE_AMD64}" ;;
arm64) WAHA_IMAGE="${WAHA_IMAGE_ARM64}" ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture) (WAHA noweb images are published for amd64 and arm64 only)"
  exit 1
  ;;
esac

get_lxc_ip

# WAHA_BASE_URL is the public base URL WAHA embeds in webhook/file URLs.
# It defaults to the container address on plain HTTP. Override with
# WAHA_PUBLIC_URL=https://waha.example.com when WAHA sits behind a
# TLS-terminating reverse proxy; never expose the plain-HTTP listener
# directly to the internet (the API key and paired WhatsApp session
# travel over it).
WAHA_PUBLIC_URL="${WAHA_PUBLIC_URL:-http://${LOCAL_IP}:3000}"
if [[ "${WAHA_PUBLIC_URL}" != https://* ]]; then
  msg_warn "Public URL is plain HTTP (${WAHA_PUBLIC_URL}). Put WAHA behind a TLS-terminating proxy and set WAHA_PUBLIC_URL to its https:// URL before exposing it beyond a trusted LAN (see /opt/waha/.env)."
fi

msg_info "Installing WAHA ${WAHA_VERSION} (NOWEB engine)"
# Private from the start: .env holds the API key and the Dashboard/Swagger
# passwords, and sessions/ holds the paired WhatsApp credentials.
install -d -m 0755 "$WAHA_DIR"
# The container runs as root (the image sets no USER), so root-owned
# 0700 directories stay writable for it while keeping the paired
# WhatsApp credentials in sessions/ unreadable by other local users.
install -d -m 0700 "${WAHA_DIR}/sessions" "${WAHA_DIR}/media"

# Generated at install time and stored only in this container's .env.
WAHA_API_KEY=$(openssl rand -hex 32)
WAHA_DASHBOARD_PASSWORD=$(openssl rand -hex 16)
WHATSAPP_SWAGGER_PASSWORD=$(openssl rand -hex 16)

cat <<EOF >"${WAHA_DIR}/.env"
# WAHA environment. Generated at install time; the secrets below are
# unique to this container — never commit them elsewhere.
# Restart the stack after editing: systemctl restart waha
# Override WAHA_BASE_URL (with an https:// URL) when WAHA is reached
# through a TLS-terminating reverse proxy.

# NOWEB talks to WhatsApp Web over a WebSocket; no browser is run.
WHATSAPP_DEFAULT_ENGINE=NOWEB
WAHA_BASE_URL=${WAHA_PUBLIC_URL}

WAHA_API_KEY=${WAHA_API_KEY}
WAHA_DASHBOARD_USERNAME=admin
WAHA_DASHBOARD_PASSWORD=${WAHA_DASHBOARD_PASSWORD}
WHATSAPP_SWAGGER_USERNAME=admin
WHATSAPP_SWAGGER_PASSWORD=${WHATSAPP_SWAGGER_PASSWORD}

WAHA_LOG_LEVEL=info
# QR codes are shown in the Dashboard instead of the container logs.
WAHA_PRINT_QR=False
EOF
chmod 600 "${WAHA_DIR}/.env"

cat <<EOF >"${WAHA_DIR}/docker-compose.yml"
# WAHA stack, generated at install time. Secrets live only in
# ${WAHA_DIR}/.env (mode 600), referenced via env_file.
services:
  waha:
    image: ${WAHA_IMAGE}
    restart: unless-stopped
    env_file:
      - path: .env
        required: true
    ports:
      - "3000:3000"
    volumes:
      - ./sessions:/app/.sessions
      - ./media:/app/.media
    dns:
      - 1.1.1.1
      - 8.8.8.8
    logging:
      driver: "json-file"
      options:
        max-size: "100m"
        max-file: "10"
EOF
chmod 644 "${WAHA_DIR}/docker-compose.yml"

# Re-download/updater used by update_script in ct/waha.sh. It re-pulls
# the pinned image and recreates the container; sessions and media live
# in the bind-mounted sessions/ and media/ directories, so no data
# backup step is needed here (back up sessions/ before bumping the
# pinned digest — it holds the paired WhatsApp credentials).
cat >"${WAHA_DIR}/waha-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/waha
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u waha.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod 755 "${WAHA_DIR}/waha-update.src"
msg_ok "Installed WAHA ${WAHA_VERSION}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/waha.service
[Unit]
Description=WAHA WhatsApp HTTP API service (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/waha
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Starting WAHA"
$STD docker compose -f "${WAHA_DIR}/docker-compose.yml" pull
$STD systemctl enable --now waha
msg_ok "Started WAHA"

msg_info "Waiting for WAHA health check"
WAHA_HEALTHY=0
for _ in $(seq 1 60); do
  # /ping is the unauthenticated liveness endpoint (no API key needed),
  # so the probe never puts a secret in the process list.
  if curl -fsS http://127.0.0.1:3000/ping >/dev/null 2>&1; then
    WAHA_HEALTHY=1
    break
  fi
  sleep 5
done
if [[ "$WAHA_HEALTHY" != "1" ]]; then
  msg_error "WAHA did not answer http://127.0.0.1:3000/ping within 5 minutes; check: journalctl -u waha, docker compose -f ${WAHA_DIR}/docker-compose.yml logs"
  exit 1
fi
msg_ok "WAHA is healthy"

motd_ssh
customize
cleanup_lxc
