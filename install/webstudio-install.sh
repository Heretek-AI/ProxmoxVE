#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/webstudio-is/webstudio | https://github.com/webstudio-community/webstudio-self-host

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# WebStudio upstream (webstudio-is/webstudio) publishes no Docker image and
# no release tarball for self-hosting: its official self-hosting page points
# at the community Docker Compose deployment (webstudio-community/
# webstudio-self-host, backed by webstudio-community/webstudio-fork images
# ghcr.io/webstudio-community/builder and .../webstudio-publisher). The fork
# publishes only the `latest` tag (no versioned tags), so the install is
# pinned to an exact compose file + builder/publisher image digests.
# Re-verify before bumping:
#   git ls-remote https://github.com/webstudio-community/webstudio-self-host.git refs/heads/main
#   curl -fsSL https://raw.githubusercontent.com/webstudio-community/webstudio-self-host/<commit>/docker-compose.yml | sha256sum
#   TOKEN=$(curl -fsSL "https://ghcr.io/token?service=ghcr.io&scope=repository:webstudio-community/builder:pull" | jq -r .token)
#   curl -fsSL -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.oci.image.index.v1+json" \
#     https://ghcr.io/v2/webstudio-community/builder/manifests/latest | jq -r '.manifests[]|select(.platform.architecture!="unknown")|"\(.platform.architecture) \(.digest)"'
WEBSTUDIO_SELFHOST_COMMIT="98950f1bbf68fd2bb59a478eb97ec16aca5116bb"
WEBSTUDIO_COMPOSE_URL="https://raw.githubusercontent.com/webstudio-community/webstudio-self-host/${WEBSTUDIO_SELFHOST_COMMIT}/docker-compose.yml"
WEBSTUDIO_COMPOSE_SHA256="424f9054a570957b8c53b0d82e892709974751f62a003fa793e1424deb6cce4f"
BUILDER_IMAGE="ghcr.io/webstudio-community/builder@sha256:0181944ded220f03e3845480a649aa3f05f0e345006629f8965588784de99c03"
PUBLISHER_IMAGE="ghcr.io/webstudio-community/webstudio-publisher@sha256:6fd333cb14edf43ee442c952782215b7ef9797715c0c39fb30d0f9da15216e56"
WEBSTUDIO_DIR="/opt/webstudio"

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

msg_info "Installing WebStudio ${WEBSTUDIO_SELFHOST_COMMIT}"
install -d -m 0755 "$WEBSTUDIO_DIR"
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "${WEBSTUDIO_DIR}/docker-compose.yml.tmp" \
  "$WEBSTUDIO_COMPOSE_URL"
if ! echo "${WEBSTUDIO_COMPOSE_SHA256}  ${WEBSTUDIO_DIR}/docker-compose.yml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded docker-compose.yml failed SHA-256 verification; refusing to install."
  rm -f "${WEBSTUDIO_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${WEBSTUDIO_DIR}/docker-compose.yml.tmp" "${WEBSTUDIO_DIR}/docker-compose.yml"
msg_ok "Downloaded docker-compose.yml (SHA-256 verified)"

get_lxc_ip

# DEPLOYMENT_URL is required (upstream refuses to start on an empty value).
# Default to the container IP over plain HTTP for LAN use; override with
# var_webstudio_deployment_url (e.g. https://webstudio.example.com behind a
# reverse proxy) at container creation time.
WEBSTUDIO_DEPLOYMENT_URL="${var_webstudio_deployment_url:-http://${LOCAL_IP}:3000}"
WEBSTUDIO_PUBLISHER_HOST="${var_webstudio_publisher_host:-}"
WEBSTUDIO_DEV_LOGIN_EMAIL="${var_webstudio_dev_login_email:-admin@example.com}"

msg_info "Generating WebStudio secrets"
POSTGRES_PASSWORD="$(openssl rand -hex 16)"
AUTH_SECRET="$(openssl rand -hex 32)"
PGRST_JWT_SECRET="$(openssl rand -hex 64)"
AUTH_WS_CLIENT_SECRET="$(openssl rand -hex 32)"
TRPC_SERVER_API_TOKEN="$(openssl rand -hex 32)"
MINIO_ROOT_PASSWORD="$(openssl rand -hex 16)"

# .env sits next to the compose file and is interpolated by Compose for
# every service. Secrets are generated fresh at install; the dev-login
# password is AUTH_SECRET (see CREDENTIALS.txt). DEPLOYMENT_ENVIRONMENT
# stays at the upstream production default and ALLOW_INSECURE_COOKIES is
# unset, so __Host- session cookies require HTTPS upstream: put a TLS
# reverse proxy in front for anything beyond trusted-LAN testing, or set
# DEPLOYMENT_URL to your public HTTPS URL here.
cat >"${WEBSTUDIO_DIR}/.env" <<EOF
BUILDER_IMAGE=${BUILDER_IMAGE}
PUBLISHER_IMAGE=${PUBLISHER_IMAGE}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
PGRST_JWT_SECRET=${PGRST_JWT_SECRET}
AUTH_SECRET=${AUTH_SECRET}
AUTH_WS_CLIENT_ID=self-hosted
AUTH_WS_CLIENT_SECRET=${AUTH_WS_CLIENT_SECRET}
DEV_LOGIN=true
DEV_LOGIN_EMAIL=${WEBSTUDIO_DEV_LOGIN_EMAIL}
DEPLOYMENT_URL=${WEBSTUDIO_DEPLOYMENT_URL}
PUBLISHER_HOST=${WEBSTUDIO_PUBLISHER_HOST}
TRPC_SERVER_API_TOKEN=${TRPC_SERVER_API_TOKEN}
MINIO_ROOT_USER=minioadmin
MINIO_ROOT_PASSWORD=${MINIO_ROOT_PASSWORD}
S3_ENDPOINT=http://minio:9000
S3_REGION=us-east-1
S3_ACCESS_KEY_ID=minioadmin
S3_SECRET_ACCESS_KEY=${MINIO_ROOT_PASSWORD}
S3_BUCKET=webstudio-assets
EOF
chmod 0600 "${WEBSTUDIO_DIR}/.env"
msg_ok "Generated WebStudio configuration"

# Re-download/updater used by update_script in ct/webstudio.sh. It only
# re-pulls images and recreates containers; state lives in named Docker
# volumes (db-data, uploads, minio-data, published-sites, publisher-work),
# so no data backup step is needed (operators should still snapshot the
# container/VM before updating, and re-pin digests by editing .env).
cat >"${WEBSTUDIO_DIR}/webstudio-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/webstudio
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u webstudio.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${WEBSTUDIO_DIR}/webstudio-update.src"

cat >"${WEBSTUDIO_DIR}/CREDENTIALS.txt" <<EOF
WebStudio Builder login (dev login)
===================================
URL:            ${WEBSTUDIO_DEPLOYMENT_URL}
DEV_LOGIN_EMAIL=${WEBSTUDIO_DEV_LOGIN_EMAIL}
Password:       ${AUTH_SECRET}   (this is AUTH_SECRET; DEV_LOGIN uses it as the password)

Database (PostgreSQL 15 inside the stack):
  Password: ${POSTGRES_PASSWORD}

Shared MinIO/S3 credentials:
  MINIO_ROOT_PASSWORD / S3_SECRET_ACCESS_KEY: ${MINIO_ROOT_PASSWORD}

IMPORTANT:
1. Keep this file private (mode 600). Rotate AUTH_SECRET in
   /opt/webstudio/.env and restart (systemctl restart webstudio) to
   change the dev-login password.
2. DEPLOYMENT_URL is ${WEBSTUDIO_DEPLOYMENT_URL}. Behind a reverse proxy,
   set it to your public HTTPS Builder URL (no trailing slash) in
   /opt/webstudio/.env and restart. Session cookies need HTTPS.
3. For anything beyond a trusted LAN, put GitHub/Google OAuth
   (GH_CLIENT_ID/GH_CLIENT_SECRET or GOOGLE_*) in .env instead of
   DEV_LOGIN, and set a real DEV_LOGIN_EMAIL.
4. Publishing to custom domains needs PUBLISHER_HOST plus wildcard DNS
   (see frontend notes and the upstream self-host README). Without it,
   the Builder still runs; the publisher serves no public sites.
EOF
chmod 0600 "${WEBSTUDIO_DIR}/CREDENTIALS.txt"
msg_ok "Wrote credentials to ${WEBSTUDIO_DIR}/CREDENTIALS.txt"

msg_info "Creating systemd service"
cat >/etc/systemd/system/webstudio.service <<'SVCEOF'
[Unit]
Description=WebStudio visual website builder (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/webstudio
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting WebStudio"
# --env-file is explicit: the unit's WorkingDirectory alone does not make
# Compose read .env for the pull, and the backgrounded pull must fail the
# install (not the unit) when images cannot be fetched.
$STD docker compose -f "${WEBSTUDIO_DIR}/docker-compose.yml" --env-file "${WEBSTUDIO_DIR}/.env" pull
$STD systemctl enable --now webstudio
msg_ok "Started WebStudio"

motd_ssh
customize
cleanup_lxc
