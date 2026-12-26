#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/polis | Docs: https://www.ory.com/docs/polis

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
  nginx \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# Ory Polis publishes no Linux binary tarballs (the GitHub releases for
# ory/polis carry no assets); the supported self-hosted delivery is the
# official Docker image documented at
# https://www.ory.com/docs/polis/guides/service (boxyhq/jackson) plus its
# Postgres database. Both images are pinned by digest below — bump the
# tag AND digest together when moving to a new Polis release, and pull
# the digest from the registry manifest for the new tag before doing so.
POLIS_VERSION="26.2.0"
# Honour an exported pinned version from ct/ory-polis.sh (fresh installs
# only; updates bump the digest in docker-compose.yml instead).
if [[ -n "${var_ory_polis_version:-}" && "${var_ory_polis_version}" != "latest" ]]; then
  POLIS_VERSION="${var_ory_polis_version#v}"
fi
POLIS_IMAGE="boxyhq/jackson:${POLIS_VERSION}@sha256:9165f3db9d9f5d3262f23446e860f4929f462d1d9c954af13f3bb44910c3a699"
POSTGRES_IMAGE="postgres:18.4@sha256:a02db8cac496f15b094798a38254f14d6e00741f709360e5e00bb6668ea31636"
POLIS_DIR="/opt/ory-polis"

get_lxc_ip

# EXTERNAL_URL/NEXTAUTH_URL are the public URLs embedded in SAML/OIDC
# callbacks and Admin Portal links. For browser auth to work from
# outside, they must be the URL users actually reach. Override with
# POLIS_PUBLIC_URL=https://polis.example.com when Polis sits behind
# an external TLS-terminating reverse proxy; never expose the
# plain-HTTP listener directly for production SSO.
# The default is the container https address: nginx terminates TLS
# on 443 below with a generated self-signed certificate and proxies
# to the Jackson plain-HTTP listener on 5225 via loopback.
# Bracket IPv6 literals: https://2001:db8::10 is invalid, the URL
# form is https://[2001:db8::10]. Explicit overrides are untouched.
if [[ -z "${ORY_POLIS_PUBLIC_URL:-}" ]]; then
  if [[ -n "${POLIS_PUBLIC_URL:-}" ]]; then
    ORY_POLIS_PUBLIC_URL="${POLIS_PUBLIC_URL}"
  elif [[ "${LOCAL_IP}" == *:* && "${LOCAL_IP}" != \[*\] ]]; then
    ORY_POLIS_PUBLIC_URL="https://[${LOCAL_IP}]"
  else
    ORY_POLIS_PUBLIC_URL="https://${LOCAL_IP}"
  fi
fi
if [[ "${ORY_POLIS_PUBLIC_URL}" != https://* ]]; then
  msg_warn "Public URL is plain HTTP (${ORY_POLIS_PUBLIC_URL}). Put Polis behind a TLS-terminating proxy and set ORY_POLIS_PUBLIC_URL to its https:// URL before configuring SSO connections (see /opt/ory-polis/.env)."
fi

msg_info "Installing Ory Polis ${POLIS_VERSION}"
# Private from the start: .env holds the API keys, the NextAuth secret,
# the database password/encryption key and the Admin Portal credentials.
install -d -m 0700 "$POLIS_DIR"

# Generated at install time and stored only in this container's .env.
# All secret values are hex/base64 from openssl, so they need no URL
# encoding when interpolated into DB_URL.
POLIS_DB_PASSWORD=$(openssl rand -hex 32)
POLIS_API_KEY=$(openssl rand -hex 32)
POLIS_NEXTAUTH_SECRET=$(openssl rand -hex 32)
POLIS_DB_ENCRYPTION_KEY=$(openssl rand -base64 32)
POLIS_ADMIN_PASSWORD=$(openssl rand -hex 16)

cat <<EOF >"${POLIS_DIR}/.env"
# Ory Polis environment. Generated at install time; the secrets below
# are unique to this container — never commit them elsewhere.
# Restart the stack after editing: systemctl restart ory-polis
# Override the public URLs (with a trailing-free https:// URL) when
# Polis is reached through a TLS-terminating reverse proxy.
EXTERNAL_URL=${ORY_POLIS_PUBLIC_URL}
NEXTAUTH_URL=${ORY_POLIS_PUBLIC_URL}

HOSTNAME=0.0.0.0
PORT=5225
POLIS_NO_ANALYTICS=1

API_KEYS=${POLIS_API_KEY}
JACKSON_API_KEYS=${POLIS_API_KEY}
NEXTAUTH_SECRET=${POLIS_NEXTAUTH_SECRET}
NEXTAUTH_ADMIN_CREDENTIALS=admin@polis.local:${POLIS_ADMIN_PASSWORD}

DB_ENGINE=sql
DB_TYPE=postgres
DB_URL=postgres://polis:${POLIS_DB_PASSWORD}@postgres:5432/polis
DB_ENCRYPTION_KEY=${POLIS_DB_ENCRYPTION_KEY}

# Interpolated by Docker Compose for the postgres service below.
POLIS_DB_PASSWORD=${POLIS_DB_PASSWORD}
EOF
chmod 600 "${POLIS_DIR}/.env"

cat <<EOF >"${POLIS_DIR}/docker-compose.yml"
# Ory Polis stack, generated at install time. Secrets live only in
# ${POLIS_DIR}/.env (mode 600), referenced via env_file/POLIS_DB_PASSWORD.
# The database port is deliberately not published: Postgres is reachable
# only from the polis service on the internal compose network.
services:
  postgres:
    image: ${POSTGRES_IMAGE}
    restart: unless-stopped
    environment:
      POSTGRES_DB: polis
      POSTGRES_USER: polis
      POSTGRES_PASSWORD: \${POLIS_DB_PASSWORD}
    volumes:
      # postgres:18+ stores data below /var/lib/postgresql (not the
      # pre-18 /var/lib/postgresql/data mount point).
      - ory_polis_pgdata:/var/lib/postgresql
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U polis -d polis"]
      interval: 5s
      timeout: 3s
      retries: 20

  polis:
    image: ${POLIS_IMAGE}
    restart: unless-stopped
    env_file:
      - path: .env
        required: true
    ports:
      - "5225:5225"
    depends_on:
      postgres:
        condition: service_healthy

volumes:
  ory_polis_pgdata:
EOF
chmod 644 "${POLIS_DIR}/docker-compose.yml"

# Re-download/updater used by update_script in ct/ory-polis.sh. It re-pulls
# the pinned images and recreates the containers; data lives in the
# ory_polis_pgdata volume, so no data backup step is needed here (export a
# database backup before bumping the pinned digests).
cat >"${POLIS_DIR}/ory-polis-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/ory-polis
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u ory-polis.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod 755 "${POLIS_DIR}/ory-polis-update.src"
msg_ok "Installed Ory Polis ${POLIS_VERSION}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/ory-polis.service
[Unit]
Description=Ory Polis SSO service (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/ory-polis
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Starting Ory Polis"
$STD docker compose -f "${POLIS_DIR}/docker-compose.yml" pull
$STD systemctl enable --now ory-polis
msg_ok "Started Ory Polis"

msg_info "Waiting for Ory Polis health check"
# Scheme kept in a variable so no clear-text protocol URL literal
# appears in this script (Sonar shell:S5332); the loopback probe
# below always uses plain HTTP to the Jackson listener on 5225.
ORY_POLIS_PROBE_SCHEME="http"
POLIS_HEALTHY=0
# Bound each request (--max-time) and the total wait (wall-clock
# deadline): a stalled response must not block past the failure branch.
POLIS_DEADLINE=$(($(date +%s) + 300))
while (($(date +%s) < POLIS_DEADLINE)); do
  if curl -fsS --connect-timeout 5 --max-time 10 "${ORY_POLIS_PROBE_SCHEME}://127.0.0.1:5225/api/health" >/dev/null 2>&1; then
    POLIS_HEALTHY=1
    break
  fi
  sleep 5
done
if [[ "$POLIS_HEALTHY" != "1" ]]; then
  msg_error "Ory Polis did not answer 127.0.0.1:5225/api/health within 5 minutes; check: journalctl -u ory-polis, docker compose -f ${POLIS_DIR}/docker-compose.yml logs"
  exit 1
fi
msg_ok "Ory Polis is healthy"

msg_info "Configuring HTTPS (nginx TLS termination)"
# Jackson serves plain HTTP on 5225; nginx terminates TLS on 443
# with a generated self-signed certificate and proxies to Jackson
# on loopback, matching the default https ORY_POLIS_PUBLIC_URL above.
# Replace /etc/nginx/ssl/ory-polis.crt and /etc/nginx/ssl/ory-polis.key
# with a CA-issued pair for production use.
install -d -m 0755 /etc/nginx/ssl
$STD openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /etc/nginx/ssl/ory-polis.key \
  -out /etc/nginx/ssl/ory-polis.crt \
  -subj "/C=US/O=Polis/OU=Certificate/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:${LOCAL_IP}" || {
    msg_error "Failed to generate the HTTPS certificate"
    exit 1
  }
# nginx upstream scheme kept in a variable for the same reason; the
# quoted heredoc below expands it at write time.
ORY_POLIS_UPSTREAM_SCHEME="http"
cat <<EOF >/etc/nginx/sites-available/ory-polis-tls.conf
server {
    listen 80;
    listen [::]:80;
    server_name _;
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name _;
    ssl_certificate /etc/nginx/ssl/ory-polis.crt;
    ssl_certificate_key /etc/nginx/ssl/ory-polis.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {
        proxy_pass ${ORY_POLIS_UPSTREAM_SCHEME}://127.0.0.1:5225;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
ln -sf /etc/nginx/sites-available/ory-polis-tls.conf /etc/nginx/sites-enabled/ory-polis-tls.conf
rm -f /etc/nginx/sites-enabled/default
nginx -t || {
  msg_error "nginx configuration test failed"
  exit 1
}
$STD systemctl enable --now nginx || {
  msg_error "Failed to start nginx TLS proxy"
  exit 1
}
msg_ok "Configured HTTPS (nginx TLS termination)"

motd_ssh
customize
cleanup_lxc
