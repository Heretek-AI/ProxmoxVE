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

# Create .env private from the first write: with the inherited umask
# 022 the redirection would create it 0644 inside the 0755 directory,
# readable by other local users until a later chmod could apply.
WAHA_SAVED_UMASK=$(umask)
umask 077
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
# Store received media in the bind-mounted ./media directory
# (/app/.media in the container) instead of WAHA's in-container
# default /tmp/whatsapp-files, so it survives container recreation.
WHATSAPP_FILES_FOLDER=/app/.media
# QR codes are shown in the Dashboard instead of the container logs.
WAHA_PRINT_QR=False
EOF
umask "${WAHA_SAVED_UMASK}"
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

# Updater used by update_script in ct/waha.sh. An existing install's
# compose file still carries the image digest pin from its own
# install day, so pulling alone could never move to a newer WAHA
# release: the updater fetches the current architecture-specific
# pin from the installer in this repository, rewrites only the
# image: line (with the previous compose file restored if the edit
# fails validation), then pulls and recreates the container. .env
# and the bind-mounted sessions/ + media/ directories are never
# touched (back up sessions/ before bumping the pinned digest
# upstream — it holds the paired WhatsApp credentials).
cat >"${WAHA_DIR}/waha-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/waha
installer_url="https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main/install/waha-install.sh"
installer_src=$(curl -fsSL --max-time 30 --proto '=https' --proto-redir '=https' --tlsv1.2 "$installer_url") || {
  printf 'Failed to fetch the current WAHA image pin from %s\n' "$installer_url" >&2
  exit 1
}
waha_version=$(printf '%s\n' "$installer_src" | sed -n 's/^WAHA_VERSION="\([^"]*\)"$/\1/p' | head -n 1)
case "$(dpkg --print-architecture)" in
  amd64) image_template=$(printf '%s\n' "$installer_src" | sed -n 's/^WAHA_IMAGE_AMD64="\([^"]*\)"$/\1/p' | head -n 1) ;;
  arm64) image_template=$(printf '%s\n' "$installer_src" | sed -n 's/^WAHA_IMAGE_ARM64="\([^"]*\)"$/\1/p' | head -n 1) ;;
  *)
    printf 'Unsupported architecture: %s\n' "$(dpkg --print-architecture)" >&2
    exit 1
    ;;
esac
waha_image="${image_template//\$\{WAHA_VERSION\}/$waha_version}"
if [[ -z "$waha_version" || -z "$image_template" ]] || ! printf '%s' "$waha_image" | grep -Eq '^devlikeapro/waha:noweb(-arm)?-[0-9]+(\.[0-9]+)*@sha256:[0-9a-f]{64}$'; then
  printf 'Could not resolve a valid WAHA image pin from %s\n' "$installer_url" >&2
  exit 1
fi
compose_file=/opt/waha/docker-compose.yml
cp "$compose_file" "${compose_file}.pre-update"
restore_compose() {
  mv "${compose_file}.pre-update" "$compose_file"
}
if ! sed -i "s|^[[:space:]]*image:.*|    image: ${waha_image}|" "$compose_file"; then
  restore_compose
  printf 'Failed to update the WAHA image in %s; restored previous compose file\n' "$compose_file" >&2
  exit 1
fi
if ! grep -q "image: ${waha_image}" "$compose_file" || ! docker compose config -q; then
  restore_compose
  printf 'Updated compose file failed validation; restored previous image pin\n' >&2
  exit 1
fi
printf 'Updating WAHA to %s\n' "$waha_image"
if ! docker compose pull; then
  # Keep the backup until the pull succeeds: on failure restore the
  # previous pin so the stack stays restartable from the cached
  # image instead of pointing at an image that was never pulled.
  restore_compose
  printf 'docker compose pull failed; restored previous compose file. Check journalctl -u waha.\n' >&2
  exit 1
fi
rm -f "${compose_file}.pre-update"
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
# Overall five-minute deadline, and every probe is individually
# bounded: curl has no default transfer timeout, so an accepted but
# never-completed response must not stall the loop indefinitely.
WAHA_DEADLINE=$(($(date +%s) + 300))
while [[ "$WAHA_HEALTHY" != "1" && $(date +%s) -lt $WAHA_DEADLINE ]]; do
  # /ping is the unauthenticated liveness endpoint (no API key needed),
  # so the probe never puts a secret in the process list.
  if curl -fsS --max-time 5 --connect-timeout 3 http://127.0.0.1:3000/ping >/dev/null 2>&1; then
    WAHA_HEALTHY=1
    break
  fi
  WAHA_REMAINING=$((WAHA_DEADLINE - $(date +%s)))
  if [[ "$WAHA_REMAINING" -le 0 ]]; then
    break
  elif [[ "$WAHA_REMAINING" -lt 5 ]]; then
    sleep "$WAHA_REMAINING"
  else
    sleep 5
  fi
done
if [[ "$WAHA_HEALTHY" != "1" ]]; then
  msg_error "WAHA did not answer http://127.0.0.1:3000/ping within 5 minutes; check: journalctl -u waha, docker compose -f ${WAHA_DIR}/docker-compose.yml logs"
  exit 1
fi
msg_ok "WAHA is healthy"

motd_ssh
customize
cleanup_lxc
