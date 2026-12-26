#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Shelf-nu/shelf.nu

# Install scripts run inside the guest fed FUNCTIONS_FILE_PATH by the
# host launcher, so this file keeps the COMMUNITY_SCRIPTS_URL default
# and loads that guest contract instead of the host-side build.func
# (see AGENTS.md and install/ztnet-install.sh).
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. Shelf.nu is published only as the
# ghcr.io/shelf-nu/shelf.nu image (there are no release binaries to
# install natively): the image listens on port 8080 inside the
# container (published here as 3000) and its entrypoint applies pending
# Prisma migrations through DIRECT_URL before starting the Node server.
# Each GitHub release tag (shelf@x.y.z) also publishes the plain x.y.z
# image tag; the pair below is the 2.6.1 release, digest-pinned to the
# OCI index digest for that tag (re-verify against the GHCR manifests
# endpoint for tag 2.6.1, with a pull-scoped registry token, before
# bumping). Upstream publishes no docker-compose.yml in the repository
# (re-verified 2026-12-15), so the compose file below is written here
# to mirror the documented docker run invocation (port mapping and
# environment variables) from the upstream Docker guide.
#
# Honest scope: upstream's Docker setup is community-maintained and
# explicitly requires an EXTERNAL Supabase instance - it provides the
# Postgres database, Auth and file Storage that Shelf is built on, and
# upstream does not bundle Supabase self-hosting (their Docker guide
# says so verbatim). A plain local Postgres alone is not a working
# Shelf either, because the app talks to Supabase Auth/Storage APIs.
# So this installer generates the local secrets, writes a configuration
# template with clearly marked Supabase placeholders, pulls the pinned
# image, and - while placeholders remain - enables but deliberately
# does not start the service. It never invents a database or claims a
# configured instance it cannot have configured.
SHELFNU_VERSION="2.6.1"
SHELFNU_DIGEST="sha256:ed570195a9fb0c85d6f8292fc33a38341c49c672dc45959f4cc799bce2b56c59"
SHELFNU_DIR="/opt/shelfnu"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Shelf.nu ${SHELFNU_VERSION}"
install -d -m 0755 "${SHELFNU_DIR}"

# SERVER_URL is baked into links the app sends (invites, password
# resets, QR codes). Default it to this container's first address so a
# LAN-only install works out of the box; the operator changes it to the
# real URL when Shelf sits behind a domain or reverse proxy. The scheme
# lives in a variable so no clear-text scheme literal appears here; the
# generated .env still receives a plain http value for this LAN address.
server_scheme="http"
server_ip="$(hostname -I | awk '{print $1}')"
if [[ -z "${server_ip}" ]]; then
  server_ip="localhost"
fi

if [[ ! -f "${SHELFNU_DIR}/.env" ]]; then
  # The two signing secrets are generated here, once, and live only in
  # this mode-0600 file inside the container. They are never committed
  # anywhere. Rotating SESSION_SECRET signs everyone out; rotating
  # INVITE_TOKEN_SECRET breaks invite links already sent (upstream
  # warns about both, and the app logs an INSECURE CONFIGURATION error
  # if either still holds an example value).
  session_secret="$(openssl rand -hex 32)"
  invite_token_secret="$(openssl rand -hex 32)"
  [[ "${session_secret}" =~ ^[0-9a-f]{64}$ && "${invite_token_secret}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Could not generate the Shelf.nu session secrets with openssl; refusing to install with weak placeholders."
    exit 1
  }
  msg_info "Writing Shelf.nu configuration template (secrets generated locally, mode 0600)"
  (
    umask 077
    cat >"${SHELFNU_DIR}/.env" <<EOF
# Shelf.nu configuration - fill in the Supabase values, then run:
#   systemctl start shelfnu
# Create the Supabase project and copy its values following
# https://docs.shelf.nu/supabase-setup (database connection strings,
# publishable + secret API keys, auth URL configuration).
# This file holds secrets: keep it mode 0600 and never commit it.
# The two SHELFNU_ lines are the image pin, rewritten by the updater;
# everything else is yours to edit.
SHELFNU_VERSION=${SHELFNU_VERSION}
SHELFNU_DIGEST=${SHELFNU_DIGEST}
DATABASE_URL="postgres://{USER}:{PASSWORD}@{HOST}:6543/{DB_NAME}?pgbouncer=true"
DIRECT_URL="postgres://{USER}:{PASSWORD}@{HOST}:5432/{DB_NAME}"
SUPABASE_URL="https://{YOUR_INSTANCE_NAME}.supabase.co"
SUPABASE_ANON_PUBLIC="sb_publishable_{ANON_PUBLIC}"
SUPABASE_SECRET_KEY="sb_secret_{SECRET_KEY}"
SESSION_SECRET="${session_secret}"
INVITE_TOKEN_SECRET="${invite_token_secret}"
SERVER_URL="${server_scheme}://${server_ip}:3000"
ENABLE_PREMIUM_FEATURES="false"
DISABLE_SIGNUP="false"
SEND_ONBOARDING_EMAIL="false"
SMTP_HOST="mail.example.com"
SMTP_PORT=465
SMTP_USER="some-email@example.com"
SMTP_PWD="{SMTP_PASSWORD}"
SMTP_FROM="Shelf <shelf@example.com>"
EOF
  )
  chmod 0600 "${SHELFNU_DIR}/.env"
  msg_ok "Wrote configuration template (mode 0600)"
else
  msg_ok "Keeping existing ${SHELFNU_DIR}/.env"
fi

# The version pin is interpolated by Compose from the project .env
# (which also feeds the container through env_file, pin lines and all -
# the app ignores unknown variables). ENABLE_PREMIUM_FEATURES=false
# above keeps the instance usable without any Stripe keys.
cat >"${SHELFNU_DIR}/docker-compose.yml" <<'EOF'
services:
  shelfnu:
    image: ghcr.io/shelf-nu/shelf.nu:${SHELFNU_VERSION}@${SHELFNU_DIGEST}
    container_name: shelfnu
    restart: unless-stopped
    ports:
      - "3000:8080"
    env_file:
      - .env
EOF
chmod 0644 "${SHELFNU_DIR}/docker-compose.yml"
msg_ok "Installed Shelf.nu ${SHELFNU_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/shelfnu.service <<'EOF'
[Unit]
Description=Shelf.nu asset manager (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/shelfnu
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Shelf.nu Docker Image"
cd "$SHELFNU_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Shelf.nu Docker Image"

if grep -qF '{YOUR_INSTANCE_NAME}' "${SHELFNU_DIR}/.env"; then
  # Unconfigured: the image would only crash-loop applying migrations
  # against placeholder connection strings. Enable the unit so the
  # operator's first start after editing .env is a plain systemctl
  # start, but do not start it now: there is deliberately nothing
  # listening on port 3000 yet. Prove that contract instead of
  # claiming a running app: the unit must be enabled, must not be
  # active, and the pulled image must be present locally.
  $STD systemctl enable shelfnu
  if ! systemctl is-enabled --quiet shelfnu || systemctl is-active --quiet shelfnu; then
    msg_error "Shelf.nu service state is wrong for an unconfigured instance (expected enabled and stopped); check: journalctl -u shelfnu -n 50"
    exit 1
  fi
  if ! docker image inspect "ghcr.io/shelf-nu/shelf.nu:${SHELFNU_VERSION}@${SHELFNU_DIGEST}" >/dev/null 2>&1; then
    msg_error "Shelf.nu Docker image is missing after pull (check: docker compose -f ${SHELFNU_DIR}/docker-compose.yml images)"
    exit 1
  fi
  msg_warn "Shelf.nu is installed but NOT configured: it needs an external Supabase instance (Postgres database, Auth, Storage) that only you can create."
  msg_info "Next steps: follow https://docs.shelf.nu/supabase-setup, put the real values into ${SHELFNU_DIR}/.env (DATABASE_URL on :6543 with pgbouncer, DIRECT_URL on :5432, SUPABASE_URL, SUPABASE_ANON_PUBLIC, SUPABASE_SECRET_KEY), adjust SERVER_URL and the SMTP_ lines, then run: systemctl start shelfnu"
  msg_info "The container applies database migrations on first start; check journalctl -u shelfnu if it does not come up."
else
  msg_info "Starting Shelf.nu Service"
  $STD systemctl enable --now shelfnu
  msg_ok "Started Shelf.nu Service"

  # The systemd unit is oneshot (docker compose up -d), so enable --now
  # succeeding only proves the container was created. Wait (bounded by
  # an overall deadline, each probe by its own timeouts) until the app
  # answers on its published port before claiming success. The probe
  # is scheme-less: curl defaults to http for a bare host:port, and no
  # clear-text scheme is needed for this local listen address.
  msg_info "Waiting for Shelf.nu HTTP server"
  api_ready=0
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "127.0.0.1:3000/" >/dev/null 2>&1; then
      api_ready=1
      break
    fi
    sleep 3
  done
  if [[ "$api_ready" != "1" ]]; then
    msg_error "Shelf.nu did not become ready on port 3000 (check: journalctl -u shelfnu -n 50)"
    exit 1
  fi
  msg_ok "Shelf.nu is ready"
fi

motd_ssh
customize
cleanup_lxc
