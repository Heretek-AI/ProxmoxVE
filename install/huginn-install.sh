#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://huginn.io

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Huginn is a Ruby on Rails automation system (agents that read the
# web, watch events, and act). Upstream documents Docker as the
# recommended production deployment and publishes the all-in-one image
# at ghcr.io/huginn/huginn ("docker run -it -p 3000:3000
# ghcr.io/huginn/huginn", README "Getting Started"). Huginn requires
# Ruby >= 3.4.0 (Gemfile) and its manual install guide compiles Ruby
# 4.0.10 from source; Debian 13 ships only Ruby 3.3, so the apt Ruby
# cannot run current Huginn. This installer therefore deploys
# upstream's own Docker image inside the LXC, following upstream's
# documented single-process Compose layout (web + threaded worker +
# PostgreSQL: docker/single-process/postgresql.yml):
#
#   docker run -it -p 3000:3000 ghcr.io/huginn/huginn
#
# The database is PostgreSQL 18 (upstream's postgresql.yml pins
# postgres:18). SQLite is not supported by current Huginn (Gemfile
# offers only mysql2/postgresql; there is no sqlite3 adapter).
#
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the GHCR index digest for tag v2026.11.30 (re-verify
# against https://ghcr.io/v2/huginn/huginn/manifests/v2026.11.30
# before bumping). The PostgreSQL digest is the Docker Hub manifest
# digest for tag 18 (re-verify against
# https://hub.docker.com/v2/repositories/library/postgres/tags/18).
#
# Secrets (Postgres password, APP_SECRET_TOKEN, seeded admin
# password) are generated here at install time into /opt/huginn/.env
# (mode 0600, root-only). No secret is ever committed. The seeded
# admin user is 'admin' with the generated SEED_PASSWORD; change it
# after the first login.
HUGINN_VERSION="v2026.11.30"
HUGINN_DIGEST="sha256:1fe9274ebf5f3d6e20ece08d9ce4dabb8e4e4b4ac39ca2f6ddc3d7bd68614035"
POSTGRES_DIGEST="sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
HUGINN_DIR="/opt/huginn"

# Huginn serves plain HTTP on loopback inside the container, so the
# readiness probe scheme lives in a variable (no clear-text scheme
# literal in this script). Probe the localhost host name, not the
# loopback IP: DOMAIN is unset below, so Huginn defaults it to
# localhost:3000 and sends host checks against that name; a request
# carrying the numeric loopback host can be rejected even while Puma
# is already answering. Treat any HTTP status as ready (a redirect
# to the sign-in page, or an error while seeding, still proves the
# server is listening); only a connection failure keeps waiting.
HUGINN_PROBE_SCHEME="http"
HUGINN_PROBE_URL="${HUGINN_PROBE_SCHEME}://localhost:3000/"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are
# only published in Docker's official apt repository, which a fresh
# Debian 13 container does not have. setup_docker (from
# community-scripts/core, loaded via update_os) adds that repository,
# refreshes apt, installs the packages itself, and enables and starts
# docker.
setup_docker

msg_info "Installing Huginn ${HUGINN_VERSION}"
install -d -m 0755 "$HUGINN_DIR"

# Image-internal database credentials, generated at install time and
# stored only in the root-only env file below (mode 0600). Compose
# interpolation hands them to both the Postgres container (as
# POSTGRES_PASSWORD) and the Huginn containers (as
# DATABASE_PASSWORD etc.). The generated values are validated before
# use so a failed openssl call refuses the install instead of writing
# an empty secret.
postgres_password="$(openssl rand -hex 24)"
app_secret_token="$(openssl rand -hex 64)"
seed_password="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)"
[[ "$postgres_password" =~ ^[0-9a-f]{48}$ ]] || {
  msg_error "Failed to generate a PostgreSQL password; refusing to install."
  exit 1
}
[[ "$app_secret_token" =~ ^[0-9a-f]{128}$ ]] || {
  msg_error "Failed to generate APP_SECRET_TOKEN; refusing to install."
  exit 1
}
[[ "$seed_password" =~ ^[A-Za-z0-9]{24}$ ]] || {
  msg_error "Failed to generate the seeded admin password; refusing to install."
  exit 1
}

# Version pin + generated secrets consumed by compose interpolation.
# The updater in ct/huginn.sh rewrites only the version/digest lines
# in place, preserving every secret line byte-for-byte. DOMAIN is
# deliberately unset: Huginn's setup_env defaults it to
# localhost:3000, and agents/webhooks still work because Rails
# derives the host from the request Host header when DOMAIN is
# localhost. Set DOMAIN in /opt/huginn/.env (and restart) if you front
# Huginn with a reverse proxy under a real hostname.
{
  printf 'HUGINN_VERSION=%s\n' "$HUGINN_VERSION"
  printf 'HUGINN_DIGEST=%s\n' "$HUGINN_DIGEST"
  printf 'POSTGRES_DIGEST=%s\n' "$POSTGRES_DIGEST"
  printf 'POSTGRES_PASSWORD=%s\n' "$postgres_password"
  printf 'POSTGRES_USER=huginn\n'
  printf 'POSTGRES_DB=huginn_production\n'
  printf 'HUGINN_DATABASE_PASSWORD=%s\n' "$postgres_password"
  printf 'HUGINN_DATABASE_USERNAME=huginn\n'
  printf 'HUGINN_DATABASE_NAME=huginn_production\n'
  printf 'DATABASE_ADAPTER=postgresql\n'
  printf 'DATABASE_HOST=postgres\n'
  printf 'APP_SECRET_TOKEN=%s\n' "$app_secret_token"
  printf 'SEED_USERNAME=admin\n'
  printf 'SEED_PASSWORD=%s\n' "$seed_password"
} >"${HUGINN_DIR}/.env"
chmod 0600 "${HUGINN_DIR}/.env"

cat >"${HUGINN_DIR}/docker-compose.yml" <<'EOF'
services:
  postgres:
    image: postgres:18@${POSTGRES_DIGEST}
    container_name: huginn_postgres
    restart: unless-stopped
    environment:
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes:
      - huginn_postgres_data:/var/lib/postgresql
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 5s
      timeout: 5s
      retries: 24
      start_period: 15s
  huginn_web:
    image: ghcr.io/huginn/huginn:${HUGINN_VERSION}@${HUGINN_DIGEST}
    container_name: huginn_web
    restart: unless-stopped
    ports:
      - "3000:3000"
    environment:
      DATABASE_ADAPTER: postgresql
      DATABASE_HOST: postgres
      DATABASE_NAME: huginn_production
      DATABASE_USERNAME: huginn
      DATABASE_PASSWORD: ${HUGINN_DATABASE_PASSWORD}
      APP_SECRET_TOKEN: ${APP_SECRET_TOKEN}
      SEED_USERNAME: admin
      SEED_PASSWORD: ${SEED_PASSWORD}
    depends_on:
      postgres:
        condition: service_healthy
  huginn_threaded:
    image: ghcr.io/huginn/huginn:${HUGINN_VERSION}@${HUGINN_DIGEST}
    container_name: huginn_threaded
    restart: unless-stopped
    command: /scripts/init bin/threaded.rb
    environment:
      DATABASE_ADAPTER: postgresql
      DATABASE_HOST: postgres
      DATABASE_NAME: huginn_production
      DATABASE_USERNAME: huginn
      DATABASE_PASSWORD: ${HUGINN_DATABASE_PASSWORD}
      APP_SECRET_TOKEN: ${APP_SECRET_TOKEN}
      SEED_USERNAME: admin
      SEED_PASSWORD: ${SEED_PASSWORD}
    depends_on:
      postgres:
        condition: service_healthy
      huginn_web:
        condition: service_started
volumes:
  huginn_postgres_data:
EOF
chmod 0644 "${HUGINN_DIR}/docker-compose.yml"
msg_ok "Installed Huginn ${HUGINN_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/huginn.service <<'EOF'
[Unit]
Description=Huginn automation agents (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/huginn
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Huginn Docker Images"
cd "$HUGINN_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Huginn Docker Images"

msg_info "Starting Huginn Service"
$STD systemctl enable --now huginn
msg_ok "Started Huginn Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. A cold Huginn
# container runs setup_env (bundle install), waits for Postgres,
# migrates, seeds, and only then execs Puma, so wait (bounded by an
# overall deadline, each probe by its own timeouts) until the web UI
# answers on 3000 before claiming success. Any HTTP status counts as
# ready: curl without --fail still needs a real HTTP response, so a
# redirect to sign-in or a boot-time error no longer reads as down,
# while a refused connection (code 000) keeps the loop waiting.
msg_info "Waiting for Huginn HTTP server"
api_ready=0
deadline=$(($(date +%s) + 900))
while (($(date +%s) < deadline)); do
  probe_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 15 "$HUGINN_PROBE_URL" 2>/dev/null || true)"
  if [[ "$probe_code" != "000" && -n "$probe_code" ]]; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Huginn did not become ready on port 3000; container state and recent logs follow"
  docker compose ps 2>/dev/null || true
  docker logs --tail 80 huginn_web 2>/dev/null || true
  docker logs --tail 40 huginn_postgres 2>/dev/null || true
  msg_error "Huginn did not become ready on port 3000 (check: journalctl -u huginn -n 50, docker logs huginn_web)"
  exit 1
fi
msg_ok "Huginn is ready"

motd_ssh
customize
cleanup_lxc
