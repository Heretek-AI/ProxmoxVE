#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://papermerge.dev | Github: https://github.com/papermerge/papermerge-core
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

# Papermerge 3.x has no supported bare-metal pip install: the
# papermerge-core project on PyPI is stale (2.1.5, 2023), and the
# source-tree setup in upstream CONTRIBUTING.md is a development
# setup (uv sync plus a Vite/yarn frontend dev server on a separate
# port, with simulated identity headers), not a production install.
# Upstream's documented production path for 3.5.3 is Docker Compose
# (docs.papermerge.io/latest/setup/docker-compose): the web app
# image (papermerge/papermerge, serving FastAPI plus the built UI
# on in-container port 80) with PostgreSQL and Redis, an OCR worker
# (papermerge/ocrworker, OCRmyPDF/Tesseract inside the image; CPU-
# bound, no GPU needed or used), and a path-template worker, all
# talking over Redis queues (Celery). This script therefore follows
# the honest Docker-Compose-in-LXC pattern: Docker Engine inside
# the (unprivileged, nesting-enabled) guest via core's setup_docker,
# with the stack pinned to the 3.5.3 image matrix from upstream
# docker/README.md and docker-compose docs. Only the web app port
# is published (8000:80); PostgreSQL, Redis and Solr stay on the
# internal Compose network. Search follows upstream's I3+OCR
# Compose example (Solr backend, PAPERMERGE__SEARCH__URL=
# solr://solr:8983/pmg, plus the papermerge/i3worker indexer):
# in the 3.5.3 webapp image the search URL defaults to unset and
# the Xapian salinic backend is not installed (setting a xapian://
# URL makes the entrypoint's index-schema apply fail with
# ModuleNotFoundError: salinic.backends.xapian — verified against
# the published image), so Solr is the working backend for 3.5.3.
# The optional S3 sync worker is not deployed.
APP_DIR="/opt/papermerge"
COMPOSE_FILE="${APP_DIR}/compose.yaml"
ENV_FILE="${APP_DIR}/.env"
PM_PORT="8000"
PAPERMERGE_VERSION="3.5.3"
OCRWORKER_VERSION="0.3.1"
PATH_TMPL_VERSION="0.4.1"
I3WORKER_VERSION="0.3"
POSTGRES_VERSION="16.1"
REDIS_VERSION="7.2"
SOLR_VERSION="9.7"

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

# Generate the database password, the Papermerge secret key, and the
# initial admin password here; they are written only into the
# mode-0600 env file and never printed. verb_ip6 enables `set -x`
# under dev_mode=trace, which would echo both secrets to stderr;
# suspend tracing around secret handling and restore it afterwards.
# The generated passwords are hex-only, so they are safe to embed in
# the postgresql:// URL without URL-encoding.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
mkdir -p "$APP_DIR"
PM_DB_PASSWORD="$(openssl rand -hex 24)"
PM_SECRET_KEY="$(openssl rand -hex 32)"
PM_ADMIN_PASSWORD="$(openssl rand -hex 16)"
ENV_TMP="$(mktemp)"
(
  umask 077
  {
    printf 'PAPERMERGE__SECURITY__SECRET_KEY=%s\n' "$PM_SECRET_KEY"
    printf 'PAPERMERGE__AUTH__USERNAME=admin\n'
    printf 'PAPERMERGE__AUTH__PASSWORD=%s\n' "$PM_ADMIN_PASSWORD"
    printf 'PAPERMERGE__DATABASE__URL=postgresql://papermerge:%s@db:5432/papermerge\n' "$PM_DB_PASSWORD"
    printf 'PAPERMERGE__REDIS__URL=redis://redis:6379/0\n'
    printf 'PAPERMERGE__MAIN__MEDIA_ROOT=/var/media/pmg\n'
    printf 'PAPERMERGE__SEARCH__URL=solr://solr:8983/pmg\n'
    printf 'PAPERMERGE__OCR__LANG_CODES=eng,deu\n'
    printf 'PAPERMERGE__OCR__DEFAULT_LANG_CODE=eng\n'
    printf 'POSTGRES_USER=papermerge\n'
    printf 'POSTGRES_DB=papermerge\n'
    printf 'POSTGRES_PASSWORD=%s\n' "$PM_DB_PASSWORD"
  } >"$ENV_TMP"
)
chmod 0600 "$ENV_TMP"
mv "$ENV_TMP" "$ENV_FILE"
unset PM_DB_PASSWORD PM_SECRET_KEY PM_ADMIN_PASSWORD
if ((trace_was_on)); then set -x; fi

msg_info "Creating Papermerge Compose Configuration"
cat >"$COMPOSE_FILE" <<EOF
services:
  webapp:
    image: papermerge/papermerge:${PAPERMERGE_VERSION}
    container_name: papermerge-webapp
    env_file:
      - .env
    ports:
      - "${PM_PORT}:80"
    volumes:
      - media_root:/var/media/pmg
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
      solr:
        condition: service_healthy
    restart: unless-stopped
  ocr_worker:
    image: papermerge/ocrworker:${OCRWORKER_VERSION}
    container_name: papermerge-ocr-worker
    command: worker
    env_file:
      - .env
    environment:
      OCR_WORKER_ARGS: "-Q ocr -c 2"
    volumes:
      - media_root:/var/media/pmg
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
    restart: unless-stopped
  path_template_worker:
    image: papermerge/path-tmpl-worker:${PATH_TMPL_VERSION}
    container_name: papermerge-path-tmpl-worker
    command: worker
    env_file:
      - .env
    environment:
      PATH_TMPL_WORKER_ARGS: "-Q path_tmpl -c 2"
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
    restart: unless-stopped
  i3worker:
    image: papermerge/i3worker:${I3WORKER_VERSION}
    container_name: papermerge-i3-worker
    command: worker
    env_file:
      - .env
    environment:
      I3_WORKER_ARGS: "-Q i3 -c 2"
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
      solr:
        condition: service_healthy
    restart: unless-stopped
  solr:
    image: solr:${SOLR_VERSION}
    container_name: papermerge-solr
    volumes:
      - solr_data:/var/solr
    command:
      - solr-precreate
      - pmg
    healthcheck:
      test: ["CMD-SHELL", "curl -fs http://localhost:8983/solr/admin/info/system?wt=json >/dev/null"]
      interval: 5s
      timeout: 10s
      retries: 12
      start_period: 20s
    restart: unless-stopped
  db:
    image: postgres:${POSTGRES_VERSION}
    container_name: papermerge-db
    env_file:
      - .env
    volumes:
      - pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U papermerge -d papermerge"]
      interval: 5s
      timeout: 10s
      retries: 5
      start_period: 10s
    restart: unless-stopped
  redis:
    image: redis:${REDIS_VERSION}
    container_name: papermerge-redis
    command: redis-server --appendonly yes
    volumes:
      - redis_data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 10s
      retries: 5
      start_period: 10s
    restart: unless-stopped
volumes:
  pgdata:
  media_root:
  solr_data:
  redis_data:
EOF
msg_ok "Created Papermerge Compose Configuration"

msg_info "Creating systemd Service"
cat >/etc/systemd/system/papermerge.service <<'SVCEOF'
[Unit]
Description=Papermerge document management (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/papermerge
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd Service"

msg_info "Pulling and Starting Papermerge ${PAPERMERGE_VERSION}"
$STD docker compose -f "$COMPOSE_FILE" pull || {
  msg_error "Pull of Papermerge ${PAPERMERGE_VERSION} images failed!"
  exit 1
}
$STD systemctl enable --now papermerge || {
  msg_error "Failed to start Papermerge!"
  exit 1
}
msg_ok "Started Papermerge ${PAPERMERGE_VERSION}"

msg_info "Checking Papermerge Web UI"
# Bounded per request (--max-time, so an accepted-but-silent
# connection cannot stall the loop) and overall (180s deadline:
# first start runs migrations and can take a few minutes).
ready=0
probe_url="http://127.0.0.1:${PM_PORT}/"
_health_deadline=$(($(date +%s) + 180))
while (($(date +%s) < _health_deadline)); do
  if curl -fsSL --connect-timeout 2 --max-time 3 -o /dev/null "$probe_url" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 3
done
if [[ $ready -eq 1 ]]; then
  msg_ok "Papermerge is responding on port ${PM_PORT}"
else
  msg_warn "Papermerge did not answer on ${probe_url} within 180s yet; check 'journalctl -u papermerge' and 'docker compose -f ${COMPOSE_FILE} logs'"
fi

motd_ssh
customize
cleanup_lxc
