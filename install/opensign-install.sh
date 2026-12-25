#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.opensignlabs.com | Github: https://github.com/OpenSignLabs/OpenSign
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

# OpenSign is published only as Docker images (docs.opensignlabs.com
# self-hosting guide and the upstream README): the canonical
# installation is upstream's docker-compose.yml with four services -
# the client UI (opensign/opensign, port 3000), the Parse-backed
# server (opensign/opensignserver, port 8080), MongoDB, and a Caddy
# reverse proxy that serves the UI and forwards /api/* to the server.
# Upstream publishes the OpenSign images only under the mutable
# `main` tag, so every image below is digest-pinned to the `main`
# manifest published on Docker Hub (re-verified 2026-12-15; bump by
# replacing the digests in docker-compose.yml). This script follows
# the honest Docker-Compose-in-LXC pattern: Docker Engine inside the
# (unprivileged, nesting-enabled) guest via core's setup_docker.
# Deliberate deviations from upstream's compose file, for LAN safety:
# only the Caddy entry ports are published (3001, plus 80/443 so a
# real hostname with automatic TLS works); the client, server and
# MongoDB ports stay on the internal Compose network (upstream
# publishes MongoDB on host port 27018 with no authentication).
# HOST_URL defaults to http://<container-ip>:3001 so the stack is
# reachable on the LAN right after install; set it to
# https://<your-domain> in /opt/opensign/.env (and restart the
# service) to serve it by hostname with Caddy-issued TLS instead.
APP_DIR="/opt/opensign"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
CADDY_FILE="${APP_DIR}/Caddyfile"
OS_PORT="3001"
CLIENT_DIGEST="sha256:383082af21be6462a76710a24296cf0955c42a5d9a3e06da4aab24ee210471fe"
SERVER_DIGEST="sha256:d6d79c624891ef1cb9ecafac95c107eaab2a49d83172bd938c99a6989f9b975b"
MONGO_DIGEST="sha256:cfdf8c0faa29e1c50bc05925ce0851a5f358c43fe0ae352f605e6c17b1969b7b"
CADDY_DIGEST="sha256:ba5419d52b77fc3e52d78418342ed27f009d9d36dbae790d12a5dfbbde1b4ab7"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
$STD systemctl enable --now docker
msg_ok "Installed Docker"

# The container's own address becomes HOST_URL (PUBLIC_URL/SERVER_URL
# derive from it): OpenSign builds absolute signing and invitation
# links from these values, so they must match how operators reach it.
HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ "$HOST_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || HOST_IP="127.0.0.1"
HOST_URL="http://${HOST_IP}:${OS_PORT}"

# Generate the Parse MASTER_KEY, the document-signing certificate
# passphrase and a fresh self-signed PKCS#12 signing certificate here.
# Upstream's example env ships a baked-in PFX certificate whose
# passphrase is public; signing documents with a certificate anyone
# can reproduce would defeat the audit trail, so a per-install
# certificate is generated instead and only the base64 PFX and its
# passphrase are written into the mode-0600 env file (never printed).
# verb_ip6 enables `set -x` under dev_mode=trace, which would echo
# the passphrase to stderr; suspend tracing around secret
# handling and restore it afterwards. The generated values are
# hex-only (passphrase) or base64 (PFX), so they are safe to embed
# in the env file without quoting.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
mkdir -p "$APP_DIR"
MASTER_KEY_VALUE="$(openssl rand -hex 24)"
PASS_PHRASE_VALUE="$(openssl rand -hex 16)"
CERT_DIR="$(mktemp -d)"
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${CERT_DIR}/key.pem" -out "${CERT_DIR}/cert.pem" \
  -days 3650 -subj "/CN=OpenSign" >/dev/null 2>&1
openssl pkcs12 -export \
  -out "${CERT_DIR}/opensign.pfx" \
  -in "${CERT_DIR}/cert.pem" -inkey "${CERT_DIR}/key.pem" \
  -passout "pass:${PASS_PHRASE_VALUE}" >/dev/null 2>&1
PFX_BASE64_VALUE="$(base64 -w0 "${CERT_DIR}/opensign.pfx")"
rm -rf "$CERT_DIR"
ENV_TMP="$(mktemp)"
(
  umask 077
  {
    printf 'HOST_URL=%s\n' "$HOST_URL"
    printf 'PUBLIC_URL=%s\n' "$HOST_URL"
    printf 'SERVER_URL=%s/api/app\n' "$HOST_URL"
    printf 'GENERATE_SOURCEMAP=false\n'
    printf 'REACT_APP_APPID=opensign\n'
    printf 'appName=open_sign_server\n'
    printf 'MASTER_KEY=%s\n' "$MASTER_KEY_VALUE"
    printf 'MONGODB_URI=mongodb://mongo-container:27017/OpenSignDB\n'
    printf 'PARSE_MOUNT=/app\n'
    printf 'USE_LOCAL=true\n'
    printf 'DO_SPACE=DOSPACENAME\n'
    printf 'DO_ENDPOINT=ams3.digitaloceanspaces.com\n'
    printf 'DO_BASEURL=https://DOSPACENAME.ams3.digitaloceanspaces.com\n'
    printf 'DO_ACCESS_KEY_ID=\n'
    printf 'DO_SECRET_ACCESS_KEY=\n'
    printf 'DO_REGION=us-west\n'
    printf 'MAILGUN_API_KEY=\n'
    printf 'MAILGUN_DOMAIN=mail.yourdomain.com\n'
    printf 'MAILGUN_SENDER=postmaster@mail.yourdomain.com\n'
    printf 'SMTP_ENABLE=true\n'
    printf 'SMTP_HOST=smtp.yourhost.com\n'
    printf 'SMTP_PORT=443\n'
    printf 'SMTP_USER_EMAIL=mailer@yourdomain.com\n'
    printf 'SMTP_PASS=password\n'
    printf 'PFX_BASE64=%s\n' "$PFX_BASE64_VALUE"
    printf 'PASS_PHRASE=%s\n' "$PASS_PHRASE_VALUE"
    printf 'APP_ID=opensign\n'
  } >"$ENV_TMP"
)
chmod 0600 "$ENV_TMP"
mv "$ENV_TMP" "$ENV_FILE"
unset MASTER_KEY_VALUE PASS_PHRASE_VALUE PFX_BASE64_VALUE
if ((trace_was_on)); then set -x; fi

msg_info "Creating OpenSign Compose Configuration"
cat >"$CADDY_FILE" <<'EOF'
{$HOST_URL} {
    reverse_proxy client:3000
    handle_path /api/* {
        reverse_proxy server:8080
            rewrite * {uri}
    }
}
EOF
chmod 0644 "$CADDY_FILE"

cat >"$COMPOSE_FILE" <<EOF
services:
  server:
    image: opensign/opensignserver:main@${SERVER_DIGEST}
    container_name: OpenSignServer-container
    volumes:
      - opensign-files:/usr/src/app/files
    depends_on:
      - mongo
    env_file:
      - .env
    environment:
      - NODE_ENV=production
      - SERVER_URL=\${HOST_URL:-https://localhost:3001}/api/app
      - PUBLIC_URL=\${HOST_URL:-https://localhost:3001}
    networks:
      - app-network
    restart: unless-stopped
  mongo:
    image: mongo:8@${MONGO_DIGEST}
    container_name: mongo-container
    volumes:
      - data-volume:/data/db
    networks:
      - app-network
    restart: unless-stopped
  client:
    image: opensign/opensign:main@${CLIENT_DIGEST}
    container_name: OpenSign-container
    depends_on:
      - server
    env_file:
      - .env
    networks:
      - app-network
    restart: unless-stopped
  caddy:
    image: caddy:2@${CADDY_DIGEST}
    container_name: caddy-container
    ports:
      - "${OS_PORT}:${OS_PORT}"
      - "80:80"
      - "443:443"
      - "443:443/udp"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
      - caddy_data:/data
      - caddy_config:/config
    networks:
      - app-network
    environment:
      - HOST_URL=\${HOST_URL:-localhost:3001}
    restart: unless-stopped
networks:
  app-network:
    driver: bridge
volumes:
  data-volume:
  caddy_data:
  caddy_config:
  opensign-files:
EOF
chmod 0644 "$COMPOSE_FILE"
msg_ok "Created OpenSign Compose Configuration"

msg_info "Creating systemd Service"
cat >/etc/systemd/system/opensign.service <<'SVCEOF'
[Unit]
Description=OpenSign document signing (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/opensign
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd Service"

msg_info "Pulling and Starting OpenSign"
$STD docker compose -f "$COMPOSE_FILE" pull || {
  msg_error "Pull of OpenSign images failed!"
  exit 1
}
$STD systemctl enable --now opensign || {
  msg_error "Failed to start OpenSign!"
  exit 1
}
msg_ok "Started OpenSign"

msg_info "Checking OpenSign Web UI"
# Bounded per request (--max-time, so an accepted-but-silent
# connection cannot stall the loop) and overall (180s deadline:
# first start initializes the embedded Parse database and can
# take a few minutes on a small container).
ready=0
# Probe via the container IP, not loopback: the Caddyfile site is
# keyed on HOST_URL (http://<container-ip>:3001), so a request with a
# 127.0.0.1 Host header does not match the site.
probe_url="http://${HOST_IP}:${OS_PORT}/"
_health_deadline=$(($(date +%s) + 180))
while (($(date +%s) < _health_deadline)); do
  if curl -fsSL --connect-timeout 2 --max-time 3 -o /dev/null "$probe_url" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 3
done
if [[ $ready -eq 1 ]]; then
  msg_ok "OpenSign is responding on port ${OS_PORT}"
else
  msg_warn "OpenSign did not answer on ${probe_url} within 180s yet; check 'journalctl -u opensign' and 'docker compose -f ${COMPOSE_FILE} logs'"
fi

motd_ssh
customize
cleanup_lxc
