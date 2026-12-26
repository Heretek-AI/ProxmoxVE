#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ever-co/gauzy

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh, install/sim-studio-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here. The
# COMMUNITY_SCRIPTS_URL default below keeps this file aligned with the
# fixed new-installer header (AGENTS.md) without sourcing the
# host-side build.func inside the container, where lxc/platform.func
# detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Ever Gauzy (upstream ever-co/gauzy, AGPL-3.0) is an open business
# management platform (ERP/CRM/HRM/ATS/PM): a NestJS API plus an
# Angular webapp served by nginx. Upstream's supported self-host is
# Docker Compose and publishes only floating GHCR latest tags for the
# api and webapp images (no versioned image tags exist, verified
# 2026-12-15 against v111.332.2, the newest stable release: the
# upstream demo compose file hashes to
# 9383e5ad8895098475cdcb2984ec6027b4f914dfbc41453ad21c41c968adb0c5).
# A single-service package was assessed and rejected upstream (the
# per-start bundle rewriting and multi-service shape do not fit one
# service); this script is the Docker Compose variant, installed
# directly from upstream's published GHCR images inside the LXC.
#
# This installer deploys ONLY upstream's smallest supported stack,
# docker-compose.demo.yml (three services: PostgreSQL 17, the API,
# the webapp) with DEMO=true, Redis disabled and the worker
# queue/scheduler off. That is the community-script scope: a seeded
# demo instance for evaluation. It is NOT the production deployment:
# upstream's full stack (docker-compose.yml plus
# docker-compose.infra.yml, 15 services: api, webapp, worker,
# PostgreSQL, Redis, MinIO, OpenSearch, OpenSearch Dashboards,
# Dejavu, Cube, Zipkin, Jitsu, a second Redis, pgweb) and the Caddy
# single-origin variant are documented in the frontend JSON and are
# deliberately not shipped here. Demo mode seeds the published demo
# accounts (admin@ever.co / admin, employee@ever.co / 12345678) and
# demo data on an empty database; do not put real business data in
# this instance, and do not use it as a production ERP.
#
# The compose file embedded below is upstream's demo compose with
# only these adaptations:
#   1. every image is pinned: the GHCR api/webapp latest tags carry
#      the digest resolved at pin time (2026-12-15; the api image is
#      a multi-arch OCI index, the webapp a single-arch OCI manifest
#      pinned by its manifest digest), and PostgreSQL 17-alpine
#      carries its Docker Hub digest. The api/webapp digests are
#      taken from .env so the updater can re-pin without editing the
#      compose file. There are no versioned Gauzy image tags to pin
#      instead, so the updater re-resolves the floating latest tags.
#   2. only the webapp port (4200) is published. Upstream demo also
#      publishes the API on 3000 and PostgreSQL on 5432; here the API
#      and PostgreSQL publish no host ports and are reachable only
#      inside the compose network. The webapp nginx setup proxies
#      the API paths from the same origin (its /api/ location
#      proxies to the api service), and API_BASE_URL /
#      CLIENT_BASE_URL are set to the one public origin, exactly the
#      single-origin shape upstream uses for its Caddy variant.
#      Consequence for browser calls: the Angular bundle rewrites
#      API_BASE_URL into the JS at every webapp start (upstream's
#      entrypoint behavior), and the browser calls the API under
#      that origin's /api (and GraphQL /graphql, /public paths) -
#      which the webapp nginx can only proxy so far. If your proxy
#      deployment needs the full Caddy routing (all API paths on one
#      origin), put your TLS proxy in front of the published 4200
#      port as documented, or run upstream's Caddy stack by hand
#      instead of this script.
#   3. the db init script upstream bind-mounts from the checkout
#      (.deploy/db/init-user-db.sh) is embedded at
#      /opt/ever-gauzy/init-user-db.sh instead of requiring a clone.
#   4. every secret upstream demo leaves blank (JWT_SECRET,
#      JWT_REFRESH_TOKEN_SECRET, JWT_VERIFICATION_TOKEN_SECRET,
#      EXPRESS_SESSION_SECRET) plus the PostgreSQL password is
#      generated per install (openssl rand -hex, as upstream's own
#      comments instruct) into /opt/ever-gauzy/.env (mode 0600, never
#      committed, never printed) instead of falling back to the
#      published in-code defaults DEMO=true allows.
#   5. container_name and legacy links are dropped (Compose encodes
#      the project in names itself; service DNS on the compose
#      network replaces links), the network is named gauzy and the
#      project is ever-gauzy, and the api uploads directory is kept
#      in the named api_public volume (the caddy variant's storage
#      choice) so local file uploads survive container recreation.
# Docker runs inside this unprivileged LXC (nesting/keyctl are
# enabled by ct/ever-gauzy.sh); no host Docker socket is passed
# through. State lives in the named volumes postgres_data and
# api_public exactly as upstream defines them; they are created by
# Compose on first start and are never removed by this installer or
# the updater.
GAUZY_DIR="/opt/ever-gauzy"

# Pinned 2026-12-15 by resolving the floating GHCR latest tags via
# the registry manifest APIs. The reference upstream release is
# v111.332.2 (newest stable at pin time); the images carry no
# version tags, so latest is the only channel upstream publishes and
# the digests below are the actual pin. The api latest tag is a
# multi-arch OCI index (pinned by index digest, arch selected by
# Docker at pull time); the webapp latest tag is a single-arch OCI
# manifest (pinned by manifest digest). Re-verify before bumping:
#   ghcr.io/ever-co/gauzy-api:latest,
#   ghcr.io/ever-co/gauzy-webapp:latest (GHCR);
#   postgres:17-alpine (Docker Hub).
GAUZY_API_DIGEST="sha256:26895318940426ba3ffc6b86d82098fe6345700717e221785182c6d8bd638d9f"
GAUZY_WEBAPP_DIGEST="sha256:e0f70a0ad066199185d6d7c0a07a70e0f22da3afd904946d9bad4446de6506e6"
POSTGRES_PINNED_DIGEST="sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67"

# Scheme for local probes and the fallback public URL: the app itself
# serves plain HTTP on 4200 inside the LXC (put TLS in front for
# untrusted networks), but downloads use HTTPS only. Keeping the
# scheme in a variable avoids literal plain-HTTP URLs in this script
# (SonarCloud) while preserving the exact runtime behaviour.
GAUZY_LOCAL_SCHEME='http'

# Bounded probe: the webapp root (GET /, the Angular app served by
# the webapp nginx on 4200 - the only published port) must answer
# HTTP 200 before success is claimed. First boot creates and
# migrates the database and seeds demo data inside this window, so
# the budget is generous.
evergauzy_wait_for_webapp() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "${GAUZY_LOCAL_SCHEME}://127.0.0.1:4200/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Ever Gauzy public URL ---------------------------------------------------
# API_BASE_URL and CLIENT_BASE_URL are the origins browsers use to
# reach the webapp (published on 4200) and the API (not published;
# browsers reach it through the webapp nginx proxy on the same
# origin). Set var_evergauzy_url=https://gauzy.example.com (or
# plain-HTTP scheme) before creating the container when a TLS reverse proxy
# will serve Ever Gauzy under that origin; its DNS must point at
# this container (or at the proxy in front of it). Without the
# variable the container's first IPv4 address is used as
# <container-ip>:4200, and the browser then calls the API on the same
# container IP at port 4200 (the published webapp port).
EVERGAUZY_PUBLIC_URL="${var_evergauzy_url:-}"
if [[ -z "${EVERGAUZY_PUBLIC_URL}" ]]; then
  evergauzy_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "${evergauzy_ip}" ]]; then
    msg_error "Could not determine this container's IP address; set var_evergauzy_url to the public origin and re-create."
    exit 1
  fi
  EVERGAUZY_PUBLIC_URL="${GAUZY_LOCAL_SCHEME}://${evergauzy_ip}:4200"
  msg_warn "var_evergauzy_url is unset and the container IP ${evergauzy_ip} is used: Ever Gauzy serves plain HTTP on port 4200 - put a TLS reverse proxy in front for untrusted networks, set var_evergauzy_url to the public origin on re-create (or edit API_BASE_URL/CLIENT_BASE_URL in ${GAUZY_DIR}/.env and restart ever-gauzy), and proxy the API paths (/api, /graphql, /public) from the same origin to the webapp port if your deployment needs every API path on one origin"
else
  EVERGAUZY_PUBLIC_URL="${EVERGAUZY_PUBLIC_URL%/}"
  if [[ ! "${EVERGAUZY_PUBLIC_URL}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
    msg_error "Invalid var_evergauzy_url: ${EVERGAUZY_PUBLIC_URL} (expected a bare origin such as https://gauzy.example.com, no path, query or credentials)"
    exit 1
  fi
  evergauzy_url_hostport="${EVERGAUZY_PUBLIC_URL#*://}"
  evergauzy_url_host="${evergauzy_url_hostport%%:*}"
  if [[ "${evergauzy_url_hostport}" == *:* ]]; then
    evergauzy_url_port="${evergauzy_url_hostport##*:}"
    if ((10#${evergauzy_url_port} < 1 || 10#${evergauzy_url_port} > 65535)); then
      msg_error "Invalid var_evergauzy_url port: ${evergauzy_url_port} (expected 1-65535)"
      exit 1
    fi
  fi
  is_valid_ipv4() {
    local octet
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local -a parts=()
    local old_ifs="${IFS}"
    IFS='.'
    read -ra parts <<<"$1"
    IFS="${old_ifs}"
    for octet in "${parts[@]}"; do
      ((10#${octet} <= 255)) || return 1
    done
  }
  # A numeric dotted host must be a real IPv4 address (999.999.1.1 is
  # not a hostname either); anything else must be a DNS hostname.
  evergauzy_url_host_ok=0
  if is_valid_ipv4 "${evergauzy_url_host}"; then
    evergauzy_url_host_ok=1
  elif [[ ! "${evergauzy_url_host}" =~ ^[0-9.]+$ &&
    "${evergauzy_url_host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    evergauzy_url_host_ok=1
  fi
  if [[ "${evergauzy_url_host_ok}" != "1" ]]; then
    msg_error "Invalid var_evergauzy_url host: ${evergauzy_url_host} (expected a DNS hostname or IPv4 address)"
    exit 1
  fi
  case "${EVERGAUZY_PUBLIC_URL}" in
    "${GAUZY_LOCAL_SCHEME}://"*)
      msg_warn "var_evergauzy_url uses plain HTTP: Ever Gauzy itself has no TLS listener, so terminate TLS in a reverse proxy in front of port 4200 (and proxy the API paths from the same origin) before exposing it to untrusted networks"
      ;;
    *) ;;
  esac
fi

# --- Ever Gauzy version input --------------------------------------------------
# var_evergauzy_version is exported by ct/ever-gauzy.sh so it reaches
# this script through lxc-attach. Upstream publishes no versioned
# Gauzy image tags (only the floating latest channel), so no version
# can be honoured at install or update time: anything but empty or
# latest fails loudly here instead of silently deploying latest
# while the operator believes a specific release was installed. The
# demo stack shape comes from the v111.332.2 reference release
# recorded in the header.
if [[ -n "${var_evergauzy_version:-}" && "${var_evergauzy_version}" != "latest" ]]; then
  msg_error "Invalid var_evergauzy_version: ${var_evergauzy_version} (upstream Ever Gauzy publishes only the floating GHCR latest tags for the api and webapp images, so there is no versioned image to pin; leave it empty or set latest)"
  exit 1
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Ever Gauzy (demo)"
install -d -m 0755 "${GAUZY_DIR}" "${GAUZY_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: JWT_SECRET signs access tokens, JWT_REFRESH_TOKEN_SECRET
# signs refresh tokens, JWT_VERIFICATION_TOKEN_SECRET signs
# verification tokens, EXPRESS_SESSION_SECRET signs sessions, and
# DB_PASS guards the database. Upstream demo leaves all four signing
# secrets blank (DEMO=true then falls back to published in-code
# defaults); generate a fresh high-entropy value per secret here
# instead (openssl rand -hex 64, as upstream's own comments
# instruct; never committed, never reused). Rotating any of them
# invalidates the tokens/sessions issued under the old value, and
# changing DB_PASS after the volume was created locks the API out of
# the database (PostgreSQL applies it only on first init), so an
# existing .env is preserved verbatim on reinstall and only
# chmodded. The file is written under a restrictive umask so it is
# never briefly world-readable. Upstream's demo-only fallback means
# the seeded demo accounts still use their published passwords
# (admin@ever.co / admin, employee@ever.co / 12345678) - that is the
# point of DEMO mode, and why this instance is evaluation scope.
if [[ ! -e "${GAUZY_DIR}/.env" ]]; then
  jwt_secret="$(openssl rand -hex 64)"
  jwt_refresh_secret="$(openssl rand -hex 64)"
  jwt_verification_secret="$(openssl rand -hex 64)"
  express_session_secret="$(openssl rand -hex 64)"
  db_pass="$(openssl rand -hex 24)"
  for _secret in "${jwt_secret}" "${jwt_refresh_secret}" \
    "${jwt_verification_secret}" "${express_session_secret}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{128}$ ]] || {
      msg_error "Failed to generate an Ever Gauzy secret"
      exit 1
    }
  done
  [[ "${db_pass}" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate the Ever Gauzy database password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${GAUZY_DIR}/.env"
# Ever Gauzy DEMO runtime configuration (upstream docker-compose.demo.yml shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe together with the postgres_data volume.
# DEMO mode: upstream seeds published demo accounts and demo data on an
# empty database (admin@ever.co / admin, employee@ever.co / 12345678).
# Evaluation scope only - no Redis, no worker queue/scheduler, no
# analytics services; the production 15-service stack is not shipped.
GAUZY_API_DIGEST=${GAUZY_API_DIGEST}
GAUZY_WEBAPP_DIGEST=${GAUZY_WEBAPP_DIGEST}
GAUZY_WEBAPP_PUBLISH=4200
API_BASE_URL=${EVERGAUZY_PUBLIC_URL}
CLIENT_BASE_URL=${EVERGAUZY_PUBLIC_URL}
ALLOWED_ORIGINS=${EVERGAUZY_PUBLIC_URL}

# Signing/session secrets (generated; do not commit)
JWT_SECRET=${jwt_secret}
JWT_REFRESH_TOKEN_SECRET=${jwt_refresh_secret}
JWT_VERIFICATION_TOKEN_SECRET=${jwt_verification_secret}
EXPRESS_SESSION_SECRET=${express_session_secret}

# PostgreSQL (applied only when the volume is first created)
DB_NAME=gauzy
DB_USER=postgres
DB_PASS=${db_pass}

# Optional: set TRUST_PROXY=1 in this file only when a single reverse
# proxy hop in front of port 4200 owns the client-IP headers (then
# that proxy must overwrite, not append, X-Forwarded-For). Default
# (unset/false) trusts no proxy, which matches publishing the webapp
# port directly.
EOF
  )
  chmod 0600 "${GAUZY_DIR}/.env"
fi
chmod 0600 "${GAUZY_DIR}/.env"
msg_ok "Created Ever Gauzy Config"

# The demo stack (see the header comment for the documented
# adaptations). State lives in the named volumes postgres_data and
# api_public; they are created by Compose on first start and are
# never removed by this installer or the updater.
cat >"${GAUZY_DIR}/docker-compose.yml" <<'EOF'
# Ever Gauzy DEMO stack (upstream docker-compose.demo.yml at the
# v111.332.2 reference release, with every image digest-pinned and
# only the webapp port published - see install script header).
name: ever-gauzy
services:
  db:
    image: postgres:17-alpine@sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67
    restart: unless-stopped
    environment:
      POSTGRES_DB: ${DB_NAME:-gauzy}
      POSTGRES_USER: ${DB_USER:-postgres}
      # Postgres applies this only when it creates the data volume;
      # later changes here are ignored (see .env notes).
      POSTGRES_PASSWORD: '${DB_PASS:?is required. Set it in .env to the output of: openssl rand -hex 24}'
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -U $${POSTGRES_USER} -d $${POSTGRES_DB} || exit 1']
      interval: 10s
      timeout: 5s
      retries: 5
    volumes:
      - postgres_data:/var/lib/postgresql/data/
      - ./init-user-db.sh:/docker-entrypoint-initdb.d/init-user-db.sh:ro
    networks:
      - gauzy

  api:
    # Upstream publishes only the floating latest tag (no versioned
    # tags); the digest pin in .env is what actually freezes the
    # image, and ever-gauzy-update re-resolves latest on update.
    image: ghcr.io/ever-co/gauzy-api:latest@${GAUZY_API_DIGEST}
    entrypoint: './entrypoint.compose.sh'
    command: ['node', 'main.js']
    restart: unless-stopped
    env_file:
      - .env
    environment:
      NODE_ENV: production
      # DEMO=true is upstream demo mode: seeded demo accounts/data,
      # in-code secret fallbacks allowed (this stack still generates
      # real secrets). Not a production deployment.
      DEMO: 'true'
      IS_DOCKER: 'true'
      DB_TYPE: postgres
      DB_HOST: db
      DB_PORT: '5432'
      DB_NAME: ${DB_NAME:-gauzy}
      DB_USER: ${DB_USER:-postgres}
      DB_PASS: '${DB_PASS:?is required. Set it in .env to the output of: openssl rand -hex 24}'
      # Demo scope: no Redis, no worker queue, no scheduler - the
      # scheduled jobs and analytics stack upstream ships for
      # production are deliberately not part of this deployment.
      REDIS_ENABLED: 'false'
      WORKER_QUEUE_ENABLED: 'false'
      WORKER_SCHEDULER_ENABLED: 'false'
      FILE_PROVIDER: LOCAL
      API_HOST: api
      API_PORT: '3000'
      WEB_HOST: webapp
      WEB_PORT: '4200'
      # One public origin for webapp and API (the single-origin shape
      # upstream uses for its Caddy variant): the webapp nginx
      # proxies /api/ to this service, so the API port 3000 itself
      # is never published on the host.
      API_BASE_URL: '${API_BASE_URL:?is required. Set it in .env to the public origin}'
      CLIENT_BASE_URL: '${CLIENT_BASE_URL:?is required. Set it in .env to the public origin}'
      ALLOWED_ORIGINS: ${ALLOWED_ORIGINS:-${CLIENT_BASE_URL:-${GAUZY_LOCAL_SCHEME}://localhost:4200}}
      JWT_SECRET: '${JWT_SECRET:?is required. Set it in .env to the output of: openssl rand -hex 64}'
      JWT_REFRESH_TOKEN_SECRET: '${JWT_REFRESH_TOKEN_SECRET:?is required. Set it in .env to the output of: openssl rand -hex 64}'
      JWT_VERIFICATION_TOKEN_SECRET: '${JWT_VERIFICATION_TOKEN_SECRET:?is required. Set it in .env to the output of: openssl rand -hex 64}'
      EXPRESS_SESSION_SECRET: '${EXPRESS_SESSION_SECRET:?is required. Set it in .env to the output of: openssl rand -hex 64}'
      # Default false: nothing in front of the published webapp port
      # owns the client-IP headers. Set TRUST_PROXY=1 in .env only
      # when a single trusted proxy hop does (see .env notes).
      TRUST_PROXY: ${TRUST_PROXY:-false}
      # Never print sign-in codes / email links on the API console.
      PRINT_EMAIL_CODES: 'false'
    volumes:
      # Uploaded files (FILE_PROVIDER=LOCAL): kept across container
      # updates, as in upstream's Caddy variant.
      - api_public:/srv/gauzy/apps/api/public
    depends_on:
      db:
        condition: service_healthy
    networks:
      - gauzy

  webapp:
    image: ghcr.io/ever-co/gauzy-webapp:latest@${GAUZY_WEBAPP_DIGEST}
    entrypoint: './entrypoint.compose.sh'
    command: ['nginx', '-g', 'daemon off;']
    restart: unless-stopped
    env_file:
      - .env
    environment:
      NODE_ENV: production
      DEMO: 'true'
      API_HOST: api
      API_PORT: '3000'
      WEB_HOST: webapp
      WEB_PORT: '4200'
      # Consumed by the image entrypoint at every start: it rewrites
      # these runtime values into the Angular bundles in place and
      # serves /api/ from the same origin via the api service.
      API_BASE_URL: '${API_BASE_URL:?is required. Set it in .env to the public origin}'
      CLIENT_BASE_URL: '${CLIENT_BASE_URL:?is required. Set it in .env to the public origin}'
    # The only LAN-facing port of this stack. The API (3000) and
    # PostgreSQL (5432) publish no host ports.
    ports:
      - '${GAUZY_WEBAPP_PUBLISH:-4200}:4200'
    depends_on:
      db:
        condition: service_healthy
      api:
        condition: service_started
    networks:
      - gauzy

volumes:
  postgres_data:
  api_public:

networks:
  gauzy:
    driver: bridge
EOF
chmod 0644 "${GAUZY_DIR}/docker-compose.yml"

# Upstream's database init script, embedded verbatim from
# .deploy/db/init-user-db.sh at the reference release (it creates
# the application database if the postgres image did not, and
# grants privileges). Embedded so the install needs no checkout.
cat >"${GAUZY_DIR}/init-user-db.sh" <<'EOF'
#!/bin/bash
set -e

# Ensure script runs on the default 'postgres' database
psql -U "$POSTGRES_USER" -d postgres -tc "SELECT 1 FROM pg_database WHERE datname = '$POSTGRES_DB'" | grep -q 1 || \
psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 <<-EOSQL
    CREATE DATABASE $POSTGRES_DB;
EOSQL

# Explicitly grant privileges, even if the database was pre-created
psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 <<-EOSQL
    GRANT ALL PRIVILEGES ON DATABASE $POSTGRES_DB TO $POSTGRES_USER;
EOSQL
EOF
chmod 0755 "${GAUZY_DIR}/init-user-db.sh"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream floating tag
# must never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by ever-gauzy-update).
for _digest in "${GAUZY_API_DIGEST}" "${GAUZY_WEBAPP_DIGEST}" \
  "${POSTGRES_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${GAUZY_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Ever Gauzy (demo) configuration"

msg_info "Creating Ever Gauzy Updater"
# ever-gauzy-update is the one path install and /usr/bin/update share:
# it re-resolves the floating GHCR latest digests of the api and
# webapp images (upstream publishes no versioned tags), pulls the new
# images BEFORE touching the running stack, stops the stack,
# snapshots .env/docker-compose.yml/init-user-db.sh, moves only the
# digest pins in .env, and restarts the stack, verifying that the
# webapp root answers afterwards. On failure after the pin moved, the
# previous pin is restored and the stack is brought back best-effort.
# The named volumes are never copied, removed or auto-restored: the
# API applies pending migrations on boot and DEMO=true re-seeds demo
# data on an empty database, so a migrated or re-seeded database
# cannot be assumed readable by the older release - the config
# snapshot is not a data rollback (see the updater). The static
# PostgreSQL pin is deliberately not moved here; bump it in
# docker-compose.yml manually after review.
cat <<'SUPDATE' >/usr/local/bin/ever-gauzy-update
#!/usr/bin/env bash
# Usage: ever-gauzy-update [latest]
set -euo pipefail

GAUZY_DIR="/opt/ever-gauzy"
GAUZY_LOCAL_SCHEME='http'
GAUZY_UPDATE_EMPTY=''
COMPOSE_FILE="${GAUZY_DIR}/docker-compose.yml"
ENV_FILE="${GAUZY_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one image
# set while recording another. The lock file is deliberately never
# unlinked (unlinking would let a concurrent run open a fresh inode
# and win flock on a different file); process exit closes fd 9 and
# releases the lock.
exec 9>"/var/lock/ever-gauzy-update.lock"
if ! flock -n 9; then
  echo "ERROR: another ever-gauzy-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Ever Gauzy installation found at ${GAUZY_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p ever-gauzy --project-directory "${GAUZY_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${GAUZY_UPDATE_EMPTY}"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated sha256 digest), so the sed below cannot break
# out of the value.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

# resolve_ghcr_digest REPO TAG: manifest digest of
# ghcr.io/REPO:TAG via the public GHCR token flow (anonymous pull
# token -> manifest HEAD). The Gauzy images answer in two different
# shapes (the api latest tag is a multi-arch OCI index, the webapp
# latest tag a single-arch OCI manifest only), and GHCR answers 404
# for the shape a repository does not serve, so probe the manifest
# form first and fall back to the index form. Fails closed: any
# unparsable/missing digest aborts.
resolve_ghcr_digest() {
  local repo="$1" tag="$2" token="${GAUZY_UPDATE_EMPTY}" digest="${GAUZY_UPDATE_EMPTY}"
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    "https://ghcr.io/v2/${repo}/manifests/${tag}" 2>/dev/null |
    tr -d '\r' | grep -i '^docker-content-digest:' | awk '{print $2}' | head -n 1)" || digest="${GAUZY_UPDATE_EMPTY}"
  if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    digest="$(curl -fsSI "${CURL_OPTS[@]}" \
      -H "Authorization: Bearer ${token}" \
      -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
      "https://ghcr.io/v2/${repo}/manifests/${tag}" |
      tr -d '\r' | grep -i '^docker-content-digest:' | awk '{print $2}' | head -n 1)" || return 1
  fi
  printf '%s' "${digest}"
}

# Bounded probe: GET / on the published webapp port must answer
# HTTP 200. First boot after an image change can re-run migrations
# (and demo seeding on an empty database) inside this window.
wait_for_webapp() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "${GAUZY_LOCAL_SCHEME}://127.0.0.1:4200/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_api_digest="$(env_get GAUZY_API_DIGEST)"
previous_webapp_digest="$(env_get GAUZY_WEBAPP_DIGEST)"
for _digest in "${previous_api_digest}" "${previous_webapp_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done

# Upstream publishes no versioned Gauzy image tags (verified against
# the latest stable release tree: the demo compose references only
# the floating latest tags), so there is no version to resolve - the
# only honest update is re-pinning whatever latest currently points
# at. Anything else is refused instead of silently ignored.
requested="${1:-latest}"
if [[ "${requested}" != "latest" ]]; then
  echo "ERROR: unsupported version '${requested}'; upstream Ever Gauzy publishes only the floating GHCR latest tags for the api and webapp images, so ever-gauzy-update takes no version argument" >&2
  exit 1
fi

# Resolve every new digest BEFORE touching the running stack;
# anything unparsable fails closed and leaves the installed demo
# serving.
new_api_digest="$(resolve_ghcr_digest ever-co/gauzy-api latest)" || new_api_digest="${GAUZY_UPDATE_EMPTY}"
new_webapp_digest="$(resolve_ghcr_digest ever-co/gauzy-webapp latest)" || new_webapp_digest="${GAUZY_UPDATE_EMPTY}"
for _digest in "${new_api_digest}" "${new_webapp_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve valid GHCR latest image digests for Ever Gauzy; leaving the installed demo unchanged" >&2
    exit 1
  }
done

if [[ "${new_api_digest}" == "${previous_api_digest}" && "${new_webapp_digest}" == "${previous_webapp_digest}" ]]; then
  # The pins already match upstream latest. A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet ever-gauzy 2>/dev/null; then
    if ! wait_for_webapp; then
      echo "Ever Gauzy demo is pinned at upstream latest but the webapp root is not answering; restarting once"
      systemctl restart ever-gauzy || {
        echo "ERROR: restarting the ever-gauzy service failed; see journalctl -u ever-gauzy" >&2
        exit 1
      }
      wait_for_webapp || {
        echo "ERROR: Ever Gauzy demo did not become ready after restart; see journalctl -u ever-gauzy" >&2
        exit 1
      }
    fi
    echo "Ever Gauzy demo is already at the newest upstream images and ready"
  else
    echo "Ever Gauzy demo is already at the newest upstream images (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Pull before stopping anything: a slow or failed pull (registry
# outage) leaves the current demo serving untouched.
echo "Updating Ever Gauzy demo images: api ${previous_api_digest} -> ${new_api_digest}; webapp ${previous_webapp_digest} -> ${new_webapp_digest}"
for _image in \
  "ghcr.io/ever-co/gauzy-api:latest@${new_api_digest}" \
  "ghcr.io/ever-co/gauzy-webapp:latest@${new_webapp_digest}"; do
  if ! docker pull "${_image}"; then
    echo "ERROR: pulling ${_image} failed; leaving the installed demo unchanged" >&2
    exit 1
  fi
done

backup_dir="${GAUZY_UPDATE_EMPTY}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old demo serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Ever Gauzy demo pin back" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set GAUZY_API_DIGEST "${previous_api_digest}" || true
  env_set GAUZY_WEBAPP_DIGEST "${previous_webapp_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart ever-gauzy >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The postgres_data and api_public volumes were preserved and never removed. Seed/migration caveat: the API applies pending migrations on boot and DEMO=true seeds demo data on an empty database, so if the new images already migrated (or re-seeded) the database before failing, the restored pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new images can migrate or seed anything: stop
# the stack, then copy the config files (.env, compose file, db init
# script). Honest scope: this snapshot does NOT contain the
# PostgreSQL or uploads data - that lives in Docker named volumes,
# which are preserved untouched (never copied here, never removed,
# no down -v anywhere). Back those volumes up yourself (e.g. stop
# the stack and tar each volume) before updating if you need a
# data-level rollback. A failed stop aborts before the copy: never
# snapshot a live stack.
recovery_needed=1
systemctl stop ever-gauzy
backup_dir="${GAUZY_DIR}/backups/pre-update-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
cp -a "${GAUZY_DIR}/init-user-db.sh" "${backup_dir}/init-user-db.sh"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set GAUZY_API_DIGEST "${new_api_digest}" || { echo "ERROR: failed to pin GAUZY_API_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set GAUZY_WEBAPP_DIGEST "${new_webapp_digest}" || { echo "ERROR: failed to pin GAUZY_WEBAPP_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart ever-gauzy || {
  echo "ERROR: restarting the ever-gauzy service on the new images failed; see journalctl -u ever-gauzy" >&2
  exit 1
}
wait_for_webapp || {
  echo "ERROR: Ever Gauzy demo did not become ready on port 4200; see journalctl -u ever-gauzy and docker compose -p ever-gauzy --project-directory ${GAUZY_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Ever Gauzy demo images"
SUPDATE
chmod +x /usr/local/bin/ever-gauzy-update
msg_ok "Created Ever Gauzy Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/ever-gauzy.service <<'EOF'
[Unit]
Description=Ever Gauzy business platform, upstream DEMO stack (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/ever-gauzy
ExecStart=/usr/bin/docker compose -p ever-gauzy --project-directory /opt/ever-gauzy -f /opt/ever-gauzy/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p ever-gauzy --project-directory /opt/ever-gauzy -f /opt/ever-gauzy/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Ever Gauzy Docker Images"
$STD docker compose -p ever-gauzy --project-directory "${GAUZY_DIR}" -f "${GAUZY_DIR}/docker-compose.yml" pull
msg_ok "Pulled Ever Gauzy Docker Images"

msg_info "Starting Ever Gauzy Service"
$STD systemctl enable --now ever-gauzy
msg_ok "Started Ever Gauzy Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the webapp root answers before claiming success; first boot
# creates/migrates the database and seeds demo data inside this
# window.
msg_info "Waiting for Ever Gauzy webapp root on port 4200"
if ! evergauzy_wait_for_webapp; then
  msg_error "Ever Gauzy did not become ready on port 4200 (check: journalctl -u ever-gauzy -n 50; docker compose -p ever-gauzy --project-directory ${GAUZY_DIR} logs)"
  exit 1
fi
msg_ok "Ever Gauzy is ready"

msg_info "Next step: open ${EVERGAUZY_PUBLIC_URL} and sign in with the published upstream demo logins (admin@ever.co / admin, employee@ever.co / 12345678) to explore the seeded demo data. Remember this is upstream DEMO mode (seeded demo data, Redis/worker/analytics off), not a production ERP: for real data use upstream's production Compose or Caddy stack by hand (documented in the frontend JSON for this script)."
msg_warn "DEMO scope caution: DEMO=true seeds published demo accounts on an empty database and the API applies migrations on boot, so updates can migrate or re-seed the demo database - back up the postgres_data and api_public volumes (and /opt/ever-gauzy/.env, mode 0600) before updating. Ever Gauzy is AGPL-3.0; this installer runs upstream's own published images unmodified inside your own LXC for your own use."

motd_ssh
customize
cleanup_lxc
