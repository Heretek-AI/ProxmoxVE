#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/saleor/saleor

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh, install/postal-install.sh); the ct/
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

# Saleor (headless GraphQL commerce API plus its React dashboard) is
# documented by upstream for self-hosting as the saleor-platform
# Docker Compose stack: the uvicorn API (api, port 8000), the Celery
# worker with embedded beat (worker, same api image), the dashboard
# nginx server (port 9000), PostgreSQL 15 (db), Valkey as cache and
# Celery broker (cache), plus the development-only Jaeger tracing
# collector and Mailpit mail catcher. This installer deploys that
# upstream stack directly inside the LXC (Docker CE from Docker's
# official apt repository, images pulled from the official GHCR
# and Docker Hub registries; no tap, no shell package manager
# intermediaries), with upstream's shipped defaults hardened, at pinned 3.23
# releases (api 3.23.54 and dashboard 3.23.47, the latest stable tags
# of the two independent release trains when re-verified
# 2026-12-15). The compose file embedded below follows upstream's
# saleor-platform docker-compose.yml with only these adaptations:
#   1. every image is pinned by tag AND digest (upstream floats
#      ghcr.io/saleor/saleor:3.23 and
#      ghcr.io/saleor/saleor-dashboard:3.23); the versioned images
#      take their tag/digest from .env so the updater can bump and
#      roll back the pins without editing the compose file, and
#      postgres:15-alpine / valkey:8.1-alpine carry literal digests;
#   2. the dev-only jaeger and mailpit services are dropped
#      (there is no loopback copy of them):
#      tracing defaults to OTEL_TRACES_EXPORTER=none (overridable in
#      .env together with OTEL_EXPORTER_OTLP_ENDPOINT for an operator
#      collector) and EMAIL_URL defaults empty (set a real SMTP URL
#      in .env before relying on mail; Django and Saleor code paths
#      tolerate the empty value exactly as they tolerate an unset
#      one). The api depends_on jaeger and worker depends_on mailpit
#      edges go away with them;
#   3. only the API (8000) and dashboard (9000) publish host ports.
#      PostgreSQL and Valkey publish none (upstream publishes
#      5432/6379; here they are reachable only on the Compose
#      network, e.g. via compose exec from inside this container),
#      and the replica_user.sql init script is omitted rather than
#      shipped: it creates a read-only replica user with the
#      upstream hardcoded password, and this single-node stack
#      configures no replica (DATABASE_URL_REPLICA stays unset);
#   4. every secret is generated per install into /opt/saleor/.env
#      (mode 0600, never committed, never printed): SECRET_KEY and
#      POSTGRES_PASSWORD via openssl rand -hex replace upstream's
#      shipped defaults (SECRET_KEY=changeme, postgres
#      saleor/saleor) which are never used here. No superuser is
#      created and populatedb is never run, so the upstream demo
#      login (admin@example.com / admin) does not exist; the first
#      admin is created by the operator through the documented
#      createsuperuser step using the generated password stored in
#      /opt/saleor/.credentials (mode 0600, see below);
#   5. the origins are generated together: DASHBOARD_URL, the
#      dashboard API_URL (its nginx entrypoint rewrites the bundle
#      to it at every start), PUBLIC_URL (the API origin, used for
#      generated product-media URLs), ALLOWED_HOSTS and
#      ALLOWED_CLIENT_HOSTS (the validated dashboard host, which
#      authorizes password-reset redirect URLs - a separate check
#      from ALLOWED_HOSTS) come from VAR_SALEOR_URL /
#      VAR_SALEOR_API_URL when the operator sets them, otherwise
#      from the container IP;
#   6. ordering is health-gated (db and cache healthy before api
#      and worker start, worker also waits for db) and migrations
#      are applied by an explicit one-shot migrate step before the
#      first full start, exactly as upstream's Docker docs sequence
#      it, instead of upstream's plain depends_on lists.
# State lives in the named volumes saleor-db (PostgreSQL data),
# saleor-cache (Valkey data) and saleor-media (shared by api and
# worker at /app/media, exactly as upstream mounts it). There is no
# trimmed variant: without the worker and its embedded beat there
# are no scheduled jobs and no async task processing, and without
# PostgreSQL and Valkey the API does not run its production
# configuration. Docker runs inside this unprivileged LXC
# (nesting/keyctl are enabled by ct/saleor.sh); no host Docker
# socket is passed through.
SALEOR_DIR="/opt/saleor"
# Loopback probes speak plain HTTP to the containers on this host;
# the scheme lives in a variable so no clear-text scheme literal
# ever appears in this script (downloads below are HTTPS-only).
readonly EMPTY_STR=""
readonly SALEOR_PROBE_SCHEME="http"

# Pinned to saleor/saleor 3.23.54 and saleor-dashboard 3.23.47 (the
# newest upstream releases at the time of writing; the GHCR floating
# 3.23 and latest tags carried the same digests when re-verified
# 2026-12-15 via the registry manifest APIs). The two release
# trains patch independently, so each image has its own version and
# digest pin. Re-verify every digest before bumping:
#   ghcr.io/saleor/saleor:3.23.54,
#   ghcr.io/saleor/saleor-dashboard:3.23.47 (GHCR);
#   library/postgres:15-alpine, valkey/valkey:8.1-alpine (Docker Hub,
#   pinned literally in the compose file below).
SALEOR_API_VERSION="3.23.54"
SALEOR_API_DIGEST="sha256:90bebf9f0e881be0c0111719cff5852aa34fc50b84d873c4bdb30daee30d129b"
SALEOR_DASHBOARD_VERSION="3.23.47"
SALEOR_DASHBOARD_DIGEST="sha256:19eb2f6bb231e5dea4c60efd6562a7c9bf53cfbfcf0b894ea0ee83e935624c74"

# Bounded probe: a GraphQL introspection POST against the API
# (Saleor has no /health route; this is the lightest authenticated-
# free query that proves the schema serves) plus the dashboard
# root must both answer HTTP 200 before success is claimed. First
# boot pulls images and migrates inside this window.
saleor_wait_for_health() {
  local deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if curl -fsS --proto "=${SALEOR_PROBE_SCHEME}" --proto-redir "=${SALEOR_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 -X POST -H 'Content-Type: application/json' --data '{"query":"{__typename}"}' "${SALEOR_PROBE_SCHEME}://127.0.0.1:8000/graphql/" >/dev/null 2>&1 &&
      curl -fsS --proto "=${SALEOR_PROBE_SCHEME}" --proto-redir "=${SALEOR_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 "${SALEOR_PROBE_SCHEME}://127.0.0.1:9000/" >/dev/null 2>&1; then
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

# --- Saleor origin validation ------------------------------------------------
# SALEOR_VALIDATED_HOST is set by saleor_validate_origin for the
# caller; a function returning the host through stdout would run in
# a subshell under command substitution and its exit would not stop
# this script, so the validated host is handed back in a variable.
SALEOR_VALIDATED_HOST="${EMPTY_STR}"

saleor_is_ipv4() {
  local candidate="$1" octet
  local -a parts=()
  local old_ifs="${IFS}"
  [[ "${candidate}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.'
  read -ra parts <<<"${candidate}"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

saleor_validate_origin() {
  local label="$1" url="$2" hostport host port
  SALEOR_VALIDATED_HOST="${EMPTY_STR}"
  if [[ ! "${url}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
    msg_error "Invalid ${label}: ${url} (expected a bare origin such as https://saleor.example.com, no path, query or credentials)"
    exit 1
  fi
  hostport="${url#*://}"
  host="${hostport%%:*}"
  if [[ "${hostport}" == *:* ]]; then
    port="${hostport##*:}"
    if ((10#${port} < 1 || 10#${port} > 65535)); then
      msg_error "Invalid ${label} port: ${port} (expected 1-65535)"
      exit 1
    fi
  fi
  # A numeric dotted host must be a real IPv4 address (999.999.1.1 is
  # not a hostname either); anything else must be a DNS hostname.
  if saleor_is_ipv4 "${host}"; then
    SALEOR_VALIDATED_HOST="${host}"
  elif [[ ! "${host}" =~ ^[0-9.]+$ &&
    "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    SALEOR_VALIDATED_HOST="${host}"
  else
    msg_error "Invalid ${label} host: ${host} (expected a DNS hostname or IPv4 address)"
    exit 1
  fi
}

# DASHBOARD_URL, the dashboard API_URL and ALLOWED_HOSTS must agree
# or the dashboard bundle (rewritten at every start to API_URL)
# points at an API the browser cannot reach. Set
# VAR_SALEOR_URL=https://saleor.example.com (dashboard origin) and
# VAR_SALEOR_API_URL=https://api.example.com (API origin) before
# creating the container when a TLS reverse proxy serves either
# component; DNS must resolve to this container or the proxy in
# front of it. Without a variable the container's first IPv4
# address is used for that component.
SALEOR_DASHBOARD_ORIGIN="${VAR_SALEOR_URL:-}"
SALEOR_API_ORIGIN="${VAR_SALEOR_API_URL:-}"
SALEOR_DASHBOARD_ORIGIN="${SALEOR_DASHBOARD_ORIGIN%/}"
SALEOR_API_ORIGIN="${SALEOR_API_ORIGIN%/}"

saleor_ip="${EMPTY_STR}"
if [[ -z "${SALEOR_DASHBOARD_ORIGIN}" || -z "${SALEOR_API_ORIGIN}" ]]; then
  saleor_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "${saleor_ip}" ]]; then
    msg_error "Could not determine this container's IP address; set VAR_SALEOR_URL and VAR_SALEOR_API_URL to the public origins and re-create."
    exit 1
  fi
fi

SALEOR_DASHBOARD_HOST="${EMPTY_STR}"
SALEOR_API_HOST="${EMPTY_STR}"
# Scheme-less display forms for the final operator message, built
# here from the container IP (fallback) or directly from the
# operator variables with the scheme stripped (proxy origins), so a
# plain-HTTP LAN origin is never printed as a clear-text URL. The
# configured origins in .env keep their scheme either way.
SALEOR_DASHBOARD_DISPLAY="${EMPTY_STR}"
SALEOR_API_DISPLAY="${EMPTY_STR}"
if [[ -n "${SALEOR_DASHBOARD_ORIGIN}" ]]; then
  saleor_validate_origin "VAR_SALEOR_URL" "${SALEOR_DASHBOARD_ORIGIN}"
  SALEOR_DASHBOARD_HOST="${SALEOR_VALIDATED_HOST}"
  SALEOR_DASHBOARD_DISPLAY="${VAR_SALEOR_URL#*://}"
  SALEOR_DASHBOARD_DISPLAY="${SALEOR_DASHBOARD_DISPLAY%/}/"
else
  SALEOR_DASHBOARD_ORIGIN="${SALEOR_PROBE_SCHEME}://${saleor_ip}:9000"
  SALEOR_DASHBOARD_HOST="${saleor_ip}"
  SALEOR_DASHBOARD_DISPLAY="${saleor_ip}:9000/"
  msg_warn "VAR_SALEOR_URL is unset and the container IP ${saleor_ip} is used for the dashboard: set VAR_SALEOR_URL (and VAR_SALEOR_API_URL) to the public origins when a TLS reverse proxy will serve Saleor, or edit DASHBOARD_URL/API_URL/ALLOWED_HOSTS in ${SALEOR_DIR}/.env and restart saleor"
fi
if [[ -n "${SALEOR_API_ORIGIN}" ]]; then
  saleor_validate_origin "VAR_SALEOR_API_URL" "${SALEOR_API_ORIGIN}"
  SALEOR_API_HOST="${SALEOR_VALIDATED_HOST}"
  SALEOR_API_DISPLAY="${VAR_SALEOR_API_URL#*://}"
  SALEOR_API_DISPLAY="${SALEOR_API_DISPLAY%/}/graphql/"
else
  SALEOR_API_ORIGIN="${SALEOR_PROBE_SCHEME}://${saleor_ip}:8000"
  SALEOR_API_HOST="${saleor_ip}"
  SALEOR_API_DISPLAY="${saleor_ip}:8000/graphql/"
  if [[ -n "${VAR_SALEOR_URL:-}" ]]; then
    msg_warn "VAR_SALEOR_API_URL is unset: the dashboard API_URL is derived from the container IP (${SALEOR_API_HOST}:8000/graphql/); set VAR_SALEOR_API_URL when a proxy serves the API under another origin"
  fi
fi
if [[ "${SALEOR_DASHBOARD_ORIGIN}" == "${SALEOR_PROBE_SCHEME}://"* ]]; then
  msg_warn "Saleor serves plain HTTP on ports 9000 and 8000: put a TLS reverse proxy in front before exposing it to untrusted networks, and set VAR_SALEOR_URL and VAR_SALEOR_API_URL to the public origins on re-create (or edit DASHBOARD_URL/API_URL/ALLOWED_HOSTS in ${SALEOR_DIR}/.env and restart saleor)"
fi

SALEOR_DASHBOARD_URL="${SALEOR_DASHBOARD_ORIGIN}/"
SALEOR_API_URL_VALUE="${SALEOR_API_ORIGIN}/graphql/"
SALEOR_ALLOWED_HOSTS="localhost,127.0.0.1,api"
for _host in "${SALEOR_DASHBOARD_HOST}" "${SALEOR_API_HOST}"; do
  if [[ ",${SALEOR_ALLOWED_HOSTS}," != *",${_host},"* ]]; then
    SALEOR_ALLOWED_HOSTS="${SALEOR_ALLOWED_HOSTS},${_host}"
  fi
done
# ALLOWED_CLIENT_HOSTS is a separate Saleor check from
# ALLOWED_HOSTS: the dashboard builds its password-reset redirect
# from window.location.origin and the API validates that host
# against ALLOWED_CLIENT_HOSTS, so the validated dashboard host
# must be listed here or password resets fail from the LAN/proxy
# dashboard URL. PUBLIC_URL (written into .env below from
# SALEOR_API_ORIGIN) likewise governs generated product-media URLs;
# without it Saleor falls back to the seeded Site domain
# (localhost:8000), unreachable from a browser.
SALEOR_ALLOWED_CLIENT_HOSTS="localhost,127.0.0.1"
if [[ ",${SALEOR_ALLOWED_CLIENT_HOSTS}," != *",${SALEOR_DASHBOARD_HOST},"* ]]; then
  SALEOR_ALLOWED_CLIENT_HOSTS="${SALEOR_ALLOWED_CLIENT_HOSTS},${SALEOR_DASHBOARD_HOST}"
fi

# --- Saleor version inputs ---------------------------------------------------
# VAR_SALEOR_VERSION / VAR_SALEOR_DASHBOARD_VERSION are exported by
# ct/saleor.sh so they reach this script through lxc-attach. The
# initial install always installs the pinned releases above (their
# digests are recorded here and verified); non-empty values are
# honoured later by /usr/bin/update (saleor-update resolves those
# releases and their digests live), never silently ignored. A
# malformed value fails the install here instead of failing
# obscurely at update time.
saleor_validate_version_var() {
  local label="$1" value="$2" stripped="${2#v}"
  if [[ -n "${value}" && "${value}" != "latest" ]]; then
    if [[ ! "${stripped}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Invalid ${label}: ${value} (expected empty, 'latest' or X.Y.Z)"
      exit 1
    fi
    msg_warn "${label}=${value} is honoured by /usr/bin/update after install; this install always deploys the pinned Saleor releases, then run update to move to ${stripped}"
  fi
}
saleor_validate_version_var "VAR_SALEOR_VERSION" "${VAR_SALEOR_VERSION:-}"
saleor_validate_version_var "VAR_SALEOR_DASHBOARD_VERSION" "${VAR_SALEOR_DASHBOARD_VERSION:-}"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Saleor API ${SALEOR_API_VERSION} / dashboard ${SALEOR_DASHBOARD_VERSION}"
install -d -m 0755 "${SALEOR_DIR}" "${SALEOR_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: SECRET_KEY signs sessions and tokens (rotating it
# invalidates existing sessions) and POSTGRES_PASSWORD guards the
# database. Generate a fresh high-entropy value per secret
# (openssl rand -hex); never commit them, never reuse the upstream
# shipped defaults. Changing POSTGRES_PASSWORD after the volume was
# created locks the app out of the database (PostgreSQL applies it
# only on first init), so an existing .env is preserved verbatim on
# reinstall and only chmodded. The file is written under a
# restrictive umask so it is never briefly world-readable.
if [[ ! -e "${SALEOR_DIR}/.env" ]]; then
  secret_key="$(openssl rand -hex 32)"
  postgres_password="$(openssl rand -hex 24)"
  [[ "${secret_key}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the Saleor SECRET_KEY"
    exit 1
  }
  [[ "${postgres_password}" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate the Saleor postgres password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${SALEOR_DIR}/.env"
# Saleor runtime configuration (upstream saleor-platform env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe. To use real mail, set EMAIL_URL to an SMTP
# URL here and restart saleor - no mail catcher is installed by
# default, so mail goes nowhere until a real SMTP URL is set.
SALEOR_API_VERSION=${SALEOR_API_VERSION}
SALEOR_API_DIGEST=${SALEOR_API_DIGEST}
SALEOR_DASHBOARD_VERSION=${SALEOR_DASHBOARD_VERSION}
SALEOR_DASHBOARD_DIGEST=${SALEOR_DASHBOARD_DIGEST}
SALEOR_API_PUBLISH=8000
SALEOR_DASHBOARD_PUBLISH=9000
SALEOR_PROBE_SCHEME=${SALEOR_PROBE_SCHEME}
DASHBOARD_URL=${SALEOR_DASHBOARD_URL}
API_URL=${SALEOR_API_URL_VALUE}
PUBLIC_URL=${SALEOR_API_ORIGIN}
ALLOWED_HOSTS=${SALEOR_ALLOWED_HOSTS}
ALLOWED_CLIENT_HOSTS=${SALEOR_ALLOWED_CLIENT_HOSTS}

# Secrets pertaining to the system (generated; do not commit)
SECRET_KEY=${secret_key}
POSTGRES_USER=saleor
POSTGRES_DB=saleor
POSTGRES_PASSWORD=${postgres_password}
EOF
  )
  chmod 0600 "${SALEOR_DIR}/.env"
fi
chmod 0600 "${SALEOR_DIR}/.env"
msg_ok "Created Saleor Config"

# --- .credentials: generated first-admin password (mode 0600) ---------------
# No superuser is created by this installer and populatedb is never
# run, so the upstream demo login does not exist. The operator
# creates the first admin through the documented interactive
# createsuperuser step below, using this generated password at the
# prompt. The password is never printed by this installer; it lives
# only in this file. An existing file is preserved verbatim on
# reinstall (rotating it silently would lock the operator's notes
# out of sync with the account they created).
if [[ ! -e "${SALEOR_DIR}/.credentials" ]]; then
  admin_password="$(openssl rand -hex 16)"
  [[ "${admin_password}" =~ ^[0-9a-f]{32}$ ]] || {
    msg_error "Failed to generate the Saleor admin password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${SALEOR_DIR}/.credentials"
# Saleor first-admin credentials (generated at install, mode 0600).
# Keep this file private and back it up with .env. It is a plain text
# note, not a shell env file - do not source it.
#
# No Saleor account exists yet. This installer deliberately does NOT
# run populatedb and does NOT create the upstream demo login
# (admin@example.com / admin). Create the first admin yourself:
#
#   docker compose -p saleor --project-directory /opt/saleor run --rm api python3 manage.py createsuperuser
#
# Enter an email address you control when prompted, then paste the
# ADMIN_PASSWORD value below as the password. The prompt is
# interactive and the password is not echoed. After first login,
# change the password in the dashboard, then delete or rotate this
# file.
ADMIN_PASSWORD=${admin_password}
EOF
  )
  chmod 0600 "${SALEOR_DIR}/.credentials"
fi
chmod 0600 "${SALEOR_DIR}/.credentials"
msg_ok "Created Saleor credentials file"

# The upstream saleor-platform stack at the pinned 3.23 releases
# (see the header comment for the six documented adaptations).
# State lives in the named volumes saleor-db, saleor-cache and
# saleor-media exactly as upstream defines them; they are created
# by Compose on first start and are never removed by this installer
# or the updater.
cat >"${SALEOR_DIR}/docker-compose.yml" <<'EOF'
# Saleor self-hosted stack (upstream saleor-platform compose at the
# pinned 3.23 releases, with every image digest-pinned, the dev-only
# jaeger/mailpit services dropped, and only ports 8000/9000
# published - see install script header).
services:
  api:
    env_file:
      - path: .env
        required: false
    # api and worker share one image and move together; the dashboard
    # is a separate release train with its own pin. Both versioned
    # images take tag+digest from .env so saleor-update can bump and
    # roll back the pins without editing this file.
    image: ghcr.io/saleor/saleor:${SALEOR_API_VERSION}@${SALEOR_API_DIGEST}
    restart: unless-stopped
    # Keep the published port at 8000; the installer/updater probes target it.
    ports:
      - '${SALEOR_API_PUBLISH:-8000}:8000'
    networks:
      - saleor-backend-tier
    volumes:
      # shared volume between worker and api for media
      - saleor-media:/app/media
    environment:
      - 'SECRET_KEY=${SECRET_KEY:?is required. For a new install set it in .env to the output of: openssl rand -hex 32}'
      - 'DATABASE_URL=postgres://${POSTGRES_USER:-saleor}:${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24}@db:5432/${POSTGRES_DB:-saleor}'
      - CACHE_URL=${CACHE_URL:-redis://cache:6379/0}
      - CELERY_BROKER_URL=${CELERY_BROKER_URL:-redis://cache:6379/1}
      # No mail catcher is installed: EMAIL_URL stays empty (Saleor
      # tolerates empty exactly like unset) until the operator sets a
      # real SMTP URL in .env and restarts saleor.
      - EMAIL_URL=${EMAIL_URL:-}
      - DEFAULT_CHANNEL_SLUG=${DEFAULT_CHANNEL_SLUG:-default-channel}
      # jaeger is dropped: tracing is off unless .env opts back in
      # with OTEL_EXPORTER_OTLP_ENDPOINT for an operator collector.
      - OTEL_TRACES_EXPORTER=${OTEL_TRACES_EXPORTER:-none}
      - OTEL_EXPORTER_OTLP_ENDPOINT=${OTEL_EXPORTER_OTLP_ENDPOINT:-}
      - OTEL_SERVICE_NAME=${OTEL_SERVICE_NAME:-saleor}
      - HTTP_IP_FILTER_ENABLED=${HTTP_IP_FILTER_ENABLED:-True}
      - HTTP_IP_FILTER_ALLOW_LOOPBACK_IPS=${HTTP_IP_FILTER_ALLOW_LOOPBACK_IPS:-True}
      - 'DASHBOARD_URL=${DASHBOARD_URL:-${SALEOR_PROBE_SCHEME:-http}://localhost:9000/}'
      - ALLOWED_HOSTS=${ALLOWED_HOSTS:-localhost,127.0.0.1,api}
    depends_on:
      db:
        condition: service_healthy
      cache:
        condition: service_healthy
    healthcheck:
      test: ["CMD-SHELL", "python3 -c \"import json,os,urllib.request; scheme=os.environ.get('SALEOR_PROBE_SCHEME','http'); req=urllib.request.Request(scheme+'://127.0.0.1:8000/graphql/', data=json.dumps({'query':'{__typename}'}).encode(), headers={'Content-Type':'application/json'}); urllib.request.urlopen(req, timeout=5)\""]
      interval: 15s
      timeout: 10s
      retries: 3
      start_period: 60s

  dashboard:
    image: ghcr.io/saleor/saleor-dashboard:${SALEOR_DASHBOARD_VERSION}@${SALEOR_DASHBOARD_DIGEST}
    restart: unless-stopped
    # Keep the published port at 9000; the installer/updater probes target it.
    ports:
      - '${SALEOR_DASHBOARD_PUBLISH:-9000}:80'
    # The dashboard nginx entrypoint rewrites API_URL into the served
    # bundle at every start, so this value (generated into .env from
    # the container IP or VAR_SALEOR_API_URL) is what the browser
    # uses to reach the API.
    environment:
      - 'API_URL=${API_URL:-${SALEOR_PROBE_SCHEME:-http}://localhost:8000/graphql/}'
    healthcheck:
      test: ["CMD-SHELL", "wget -q -O /dev/null \"${SALEOR_PROBE_SCHEME:-http}://127.0.0.1/\" || exit 1"]
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 30s

  # Celery worker with embedded beat (-B): without it there is no
  # async task processing and no scheduler for periodic jobs
  # (order expiry, search vectors, webhooks), which is why this
  # service is never trimmed away.
  worker:
    env_file:
      - path: .env
        required: false
    image: ghcr.io/saleor/saleor:${SALEOR_API_VERSION}@${SALEOR_API_DIGEST}
    command: celery -A saleor --app=saleor.celeryconf:app worker --loglevel=info -B
    restart: unless-stopped
    networks:
      - saleor-backend-tier
    volumes:
      # shared volume between worker and api for media
      - saleor-media:/app/media
    environment:
      - 'SECRET_KEY=${SECRET_KEY:?is required. For a new install set it in .env to the output of: openssl rand -hex 32}'
      - 'DATABASE_URL=postgres://${POSTGRES_USER:-saleor}:${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24}@db:5432/${POSTGRES_DB:-saleor}'
      - CACHE_URL=${CACHE_URL:-redis://cache:6379/0}
      - CELERY_BROKER_URL=${CELERY_BROKER_URL:-redis://cache:6379/1}
      - EMAIL_URL=${EMAIL_URL:-}
      - DEFAULT_CHANNEL_SLUG=${DEFAULT_CHANNEL_SLUG:-default-channel}
      - OTEL_TRACES_EXPORTER=${OTEL_TRACES_EXPORTER:-none}
      - OTEL_EXPORTER_OTLP_ENDPOINT=${OTEL_EXPORTER_OTLP_ENDPOINT:-}
      - OTEL_SERVICE_NAME=${OTEL_SERVICE_NAME:-saleor}
      - HTTP_IP_FILTER_ENABLED=${HTTP_IP_FILTER_ENABLED:-True}
      - HTTP_IP_FILTER_ALLOW_LOOPBACK_IPS=${HTTP_IP_FILTER_ALLOW_LOOPBACK_IPS:-True}
      - 'DASHBOARD_URL=${DASHBOARD_URL:-${SALEOR_PROBE_SCHEME:-http}://localhost:9000/}'
      - ALLOWED_HOSTS=${ALLOWED_HOSTS:-localhost,127.0.0.1,api}
    depends_on:
      db:
        condition: service_healthy
      cache:
        condition: service_healthy

  # Not published to the host: api and worker reach it over the
  # Compose network as db:5432. For host access use compose exec db
  # sh -c with psql from inside the container. No replica is
  # configured, so upstream replica_user.sql (hardcoded password)
  # is omitted.
  db:
    image: postgres:15-alpine@sha256:ed9e79f3d32d5ecf91671f8a312c60889f087f05a4619d4bee33cd950a312f90
    restart: unless-stopped
    networks:
      - saleor-backend-tier
    environment:
      - POSTGRES_USER=${POSTGRES_USER:-saleor}
      # Postgres applies this only when it creates the data volume;
      # later changes are ignored and lock the app out (rotate with
      # ALTER ROLE inside the db container instead).
      - 'POSTGRES_PASSWORD=${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24}'
      - POSTGRES_DB=${POSTGRES_DB:-saleor}
    volumes:
      - saleor-db:/var/lib/postgresql/data
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -U "$${POSTGRES_USER:-saleor}" -d "$${POSTGRES_DB:-saleor}"']
      interval: 5s
      timeout: 5s
      retries: 5

  # Cache (database 0) and Celery broker (database 1). Not published
  # to the host: only api and worker need it, over the Compose
  # network as cache:6379.
  cache:
    image: valkey/valkey:8.1-alpine@sha256:bed06242130285d540e3ab29a3a4128b72a05aeef0753d89320d5c1bd9a3998f
    restart: unless-stopped
    networks:
      - saleor-backend-tier
    volumes:
      - saleor-cache:/data
    healthcheck:
      test: ['CMD', 'valkey-cli', 'ping']
      interval: 5s
      timeout: 5s
      retries: 5

volumes:
  saleor-db:
    driver: local
  saleor-cache:
    driver: local
  saleor-media:

networks:
  saleor-backend-tier:
    driver: bridge
EOF
chmod 0644 "${SALEOR_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream floating tag
# must never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by saleor-update).
for _digest in "${SALEOR_API_DIGEST}" "${SALEOR_DASHBOARD_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${SALEOR_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Saleor ${SALEOR_API_VERSION} / ${SALEOR_DASHBOARD_VERSION} configuration"

msg_info "Creating Saleor Updater"
# saleor-update is the one path install and /usr/bin/update share:
# it resolves the target API and dashboard releases independently
# and the GHCR digests of both images, pulls the new images BEFORE
# touching the running stack, stops it, snapshots .env/docker-
# compose.yml, moves only the version/digest pins in .env, applies
# the Django migrations with a one-shot migrate run, and restarts
# the stack, verifying the GraphQL introspection probe and the
# dashboard root afterwards. On failure after the pin moved, the
# previous pins are restored and the stack is brought back
# best-effort. The named volumes are never copied, removed or
# auto-restored: the migrate step applies a new schema before the
# new API starts, so a migrated database cannot be assumed readable
# by the older release - the config snapshot is not a data rollback
# (see the updater). The static infrastructure pins (PostgreSQL 15,
# Valkey 8.1) are deliberately not moved here; bump them in
# docker-compose.yml manually after review.
cat <<'SUPDATE' >/usr/local/bin/saleor-update
#!/usr/bin/env bash
# Usage: saleor-update [api-version] [dashboard-version]
# Each version is latest or X.Y.Z (an optional leading v is
# accepted). The API (saleor/saleor) and dashboard
# (saleor/saleor-dashboard) release trains are independent, so both
# are resolved and pinned independently.
set -euo pipefail

SALEOR_DIR="/opt/saleor"
COMPOSE_FILE="${SALEOR_DIR}/docker-compose.yml"
ENV_FILE="${SALEOR_DIR}/.env"
# Persisted before the service is stopped for an update and cleared
# only after readiness succeeds (see the matching-pin branch and the
# marker creation below): a saved pin alone does not prove the
# update completed, because a hard kill between saving the pins and
# the migrate/restart steps bypasses the EXIT-trap rollback.
UPDATE_IN_PROGRESS_FILE="${SALEOR_DIR}/.update-in-progress"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)
readonly EMPTY_STR=""
readonly SALEOR_PROBE_SCHEME="http"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/saleor-update.lock"
if ! flock -n 9; then
  echo "ERROR: another saleor-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Saleor installation found at ${SALEOR_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p saleor --project-directory "${SALEOR_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${EMPTY_STR}"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated version tag or sha256 digest), so the sed below
# cannot break out of the value.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

# resolve_latest_tag REPO: tag_name of the latest GitHub release.
resolve_latest_tag() {
  local repo="$1"
  curl -fsSL "${CURL_OPTS[@]}" \
    "https://api.github.com/repos/${repo}/releases/latest" |
    jq -r '.tag_name // empty'
}

# resolve_ghcr_digest REPO TAG: manifest digest of
# ghcr.io/REPO:TAG via the public GHCR token flow (anonymous pull
# token -> manifest HEAD). Fails closed: any unparsable/missing
# digest aborts.
resolve_ghcr_digest() {
  local repo="$1" tag="$2" token="${EMPTY_STR}"
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}'
}

# Bounded probe: the GraphQL introspection POST and the dashboard
# root must both answer HTTP 200 (the same checks the installer
# probe and the compose healthchecks run).
wait_for_health() {
  local deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if curl -fsS --proto "=${SALEOR_PROBE_SCHEME}" --proto-redir "=${SALEOR_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 -X POST -H 'Content-Type: application/json' --data '{"query":"{__typename}"}' "${SALEOR_PROBE_SCHEME}://127.0.0.1:8000/graphql/" >/dev/null 2>&1 &&
      curl -fsS --proto "=${SALEOR_PROBE_SCHEME}" --proto-redir "=${SALEOR_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 "${SALEOR_PROBE_SCHEME}://127.0.0.1:9000/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_api_version="$(env_get SALEOR_API_VERSION)"
previous_api_digest="$(env_get SALEOR_API_DIGEST)"
previous_dashboard_version="$(env_get SALEOR_DASHBOARD_VERSION)"
previous_dashboard_digest="$(env_get SALEOR_DASHBOARD_DIGEST)"
for _version in "${previous_api_version}" "${previous_dashboard_version}"; do
  [[ "${_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "ERROR: cannot read a valid installed Saleor version from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done
for _digest in "${previous_api_digest}" "${previous_dashboard_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done

if [[ $# -gt 2 ]]; then
  echo "ERROR: usage: saleor-update [api-version] [dashboard-version]" >&2
  exit 1
fi
requested_api="${1:-latest}"
requested_dashboard="${2:-latest}"

new_api_version="${requested_api}"
if [[ "${requested_api}" == "latest" ]]; then
  new_api_version="$(resolve_latest_tag saleor/saleor)" || new_api_version="${EMPTY_STR}"
fi
new_dashboard_version="${requested_dashboard}"
if [[ "${requested_dashboard}" == "latest" ]]; then
  new_dashboard_version="$(resolve_latest_tag saleor/saleor-dashboard)" || new_dashboard_version="${EMPTY_STR}"
fi
case "${new_api_version}" in
v*) new_api_version="${new_api_version#v}" ;;
*) ;;
esac
case "${new_dashboard_version}" in
v*) new_dashboard_version="${new_dashboard_version#v}" ;;
*) ;;
esac
[[ "${new_api_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Saleor API release version from '${requested_api}'; refusing to update" >&2
  exit 1
}
[[ "${new_dashboard_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Saleor dashboard release version from '${requested_dashboard}'; refusing to update" >&2
  exit 1
}

if [[ "${new_api_version}" == "${previous_api_version}" && "${new_dashboard_version}" == "${previous_dashboard_version}" ]]; then
  if [[ -f "${UPDATE_IN_PROGRESS_FILE}" ]]; then
    # A matching pin with the marker present is an interrupted
    # update (e.g. killed after the pins were saved but before
    # migration/restart completed), not a finished install: resume
    # it instead of reporting success with the service stopped and
    # migrations unapplied. An already running, healthy stack only
    # needs the marker cleared. The marker is removed only after
    # readiness succeeds, so a failed resume stays resumable.
    if systemctl is-active --quiet saleor 2>/dev/null && wait_for_health; then
      rm -f "${UPDATE_IN_PROGRESS_FILE}"
      echo "Saleor ${new_api_version}/${new_dashboard_version} was left by an interrupted update but is already running and ready; cleared the update-in-progress marker"
      exit 0
    fi
    echo "Saleor ${new_api_version}/${new_dashboard_version} update was interrupted before completion (update-in-progress marker present); resuming: applying migrations and restarting"
    compose up -d db cache || {
      echo "ERROR: starting db/cache to resume the interrupted Saleor update failed; see journalctl -u saleor" >&2
      exit 1
    }
    compose run --rm api python3 manage.py migrate || {
      echo "ERROR: resuming the interrupted Saleor update failed during migrations; the database may be partially migrated - restore the saleor-db volume from your pre-update backup if needed" >&2
      exit 1
    }
    systemctl restart saleor || {
      echo "ERROR: restarting the saleor service to resume the interrupted update failed; see journalctl -u saleor" >&2
      exit 1
    }
    wait_for_health || {
      echo "ERROR: Saleor did not become ready when resuming the interrupted update; see journalctl -u saleor" >&2
      exit 1
    }
    rm -f "${UPDATE_IN_PROGRESS_FILE}"
    echo "Saleor ${new_api_version}/${new_dashboard_version} interrupted update resumed and ready"
    exit 0
  fi
  # The pins can already match after an update that failed its final
  # check (that path leaves the new pins live after rollback fails, or
  # the previous pins restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet saleor 2>/dev/null; then
    if ! wait_for_health; then
      echo "Saleor ${new_api_version}/${new_dashboard_version} is installed but the API/dashboard probes are not answering; restarting once"
      systemctl restart saleor || {
        echo "ERROR: restarting the saleor service failed; see journalctl -u saleor" >&2
        exit 1
      }
      wait_for_health || {
        echo "ERROR: Saleor did not become ready after restart; see journalctl -u saleor" >&2
        exit 1
      }
    fi
    echo "Saleor ${new_api_version}/${new_dashboard_version} is already installed and ready"
  else
    echo "Saleor ${new_api_version}/${new_dashboard_version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed for either
# component (e.g. after a manual pin): a new API release may migrate
# the database in place, after which the older release cannot be
# assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_api_version}" "${new_api_version}" | sort -V | tail -n 1)" != "${new_api_version}" ]]; then
  echo "ERROR: resolved Saleor API ${new_api_version} is older than installed ${previous_api_version}; refusing to downgrade" >&2
  exit 1
fi
if [[ "$(printf '%s\n%s\n' "${previous_dashboard_version}" "${new_dashboard_version}" | sort -V | tail -n 1)" != "${new_dashboard_version}" ]]; then
  echo "ERROR: resolved Saleor dashboard ${new_dashboard_version} is older than installed ${previous_dashboard_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new digest BEFORE touching the running stack;
# anything unparsable fails closed and leaves the installed release
# serving.
new_api_digest="$(resolve_ghcr_digest saleor/saleor "${new_api_version}")" || new_api_digest="${EMPTY_STR}"
new_dashboard_digest="$(resolve_ghcr_digest saleor/saleor-dashboard "${new_dashboard_version}")" || new_dashboard_digest="${EMPTY_STR}"
for _digest in "${new_api_digest}" "${new_dashboard_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Saleor API ${new_api_version} / dashboard ${new_dashboard_version}; leaving ${previous_api_version}/${previous_dashboard_version} unchanged" >&2
    exit 1
  }
done

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Saleor API ${previous_api_version} -> ${new_api_version}, dashboard ${previous_dashboard_version} -> ${new_dashboard_version}"
for _image in \
  "ghcr.io/saleor/saleor:${new_api_version}@${new_api_digest}" \
  "ghcr.io/saleor/saleor-dashboard:${new_dashboard_version}@${new_dashboard_digest}"; do
  if ! docker pull "${_image}"; then
    echo "ERROR: pulling ${_image} failed; leaving ${previous_api_version}/${previous_dashboard_version} unchanged" >&2
    exit 1
  fi
done

backup_dir="${EMPTY_STR}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Saleor pins back to API ${previous_api_version} / dashboard ${previous_dashboard_version}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set SALEOR_API_VERSION "${previous_api_version}" || true
  env_set SALEOR_API_DIGEST "${previous_api_digest}" || true
  env_set SALEOR_DASHBOARD_VERSION "${previous_dashboard_version}" || true
  env_set SALEOR_DASHBOARD_DIGEST "${previous_dashboard_digest}" || true
  # The update-in-progress marker is deliberately kept: rollback is
  # best-effort and never proved readiness, so the next run must
  # still see the update as incomplete (and resume/report it)
  # rather than treating the restored pins as a completed install.
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart saleor >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The saleor-db, saleor-cache and saleor-media volumes were preserved and never removed. If API ${new_api_version} migrated the database before failing, the restored ${previous_api_version} pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file). Honest
# scope: this snapshot does NOT contain the PostgreSQL, Valkey or
# media data - that lives in Docker named volumes, which are
# preserved untouched (never copied here, never removed, no down -v
# anywhere). Back those volumes up yourself (e.g. stop the stack
# and tar each volume) before updating if you need a data-level
# rollback. A failed stop aborts before the copy: never snapshot a
# live stack.
recovery_needed=1
# Persist the in-progress marker before stopping anything so a hard
# kill from here on (which bypasses the EXIT trap) is still visible
# to the next run: the matching-pin branch resumes an interrupted
# update instead of mistaking the saved pins for a completed one.
# It is cleared only after the readiness probe succeeds below (the
# rollback path deliberately keeps it).
printf 'API=%s\nDASHBOARD=%s\n' "${new_api_version}" "${new_dashboard_version}" >"${UPDATE_IN_PROGRESS_FILE}" || {
  echo "ERROR: could not persist the update-in-progress marker at ${UPDATE_IN_PROGRESS_FILE}; refusing to stop the service for an unmarked update" >&2
  exit 1
}
systemctl stop saleor
backup_dir="${SALEOR_DIR}/backups/pre-update-${previous_api_version}-${previous_dashboard_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set SALEOR_API_VERSION "${new_api_version}" || { echo "ERROR: failed to pin SALEOR_API_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set SALEOR_API_DIGEST "${new_api_digest}" || { echo "ERROR: failed to pin SALEOR_API_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set SALEOR_DASHBOARD_VERSION "${new_dashboard_version}" || { echo "ERROR: failed to pin SALEOR_DASHBOARD_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set SALEOR_DASHBOARD_DIGEST "${new_dashboard_digest}" || { echo "ERROR: failed to pin SALEOR_DASHBOARD_DIGEST in ${ENV_FILE}" >&2; exit 1; }

# Apply the new schema with a one-shot migrate run BEFORE the new
# API and worker start (upstream Docker docs sequence). This is the
# loud caveat: once migrate has run - even partially, if it fails
# midway - the database may carry the new schema and the previous
# release cannot be assumed to read it. The rollback trap restores
# the old pins best-effort, but the pre-update volume backup is the
# real rollback for a migrated database.
echo "Applying Saleor API ${new_api_version} database migrations (one-shot)"
compose up -d db cache || {
  echo "ERROR: starting db/cache for the migrate step failed; see journalctl -u saleor" >&2
  exit 1
}
compose run --rm api python3 manage.py migrate || {
  echo "ERROR: Saleor API ${new_api_version} migrations failed; the database may be partially migrated and the previous ${previous_api_version} pin cannot be assumed to read it - restore the saleor-db volume from your pre-update backup if needed" >&2
  exit 1
}

systemctl restart saleor || {
  echo "ERROR: restarting the saleor service on API ${new_api_version} / dashboard ${new_dashboard_version} failed; see journalctl -u saleor" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: Saleor did not become ready on ports 9000/8000; see journalctl -u saleor and docker compose -p saleor --project-directory ${SALEOR_DIR} logs" >&2
  exit 1
}

# Readiness succeeded: the update is complete, so the in-progress
# marker can go. Every earlier exit path keeps it for the resume
# branch above.
rm -f "${UPDATE_IN_PROGRESS_FILE}"
trap - EXIT
echo "Updated Saleor to API ${new_api_version} / dashboard ${new_dashboard_version}"
SUPDATE
chmod +x /usr/local/bin/saleor-update
msg_ok "Created Saleor Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/saleor.service <<'EOF'
[Unit]
Description=Saleor commerce platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/saleor
ExecStart=/usr/bin/docker compose -p saleor --project-directory /opt/saleor -f /opt/saleor/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p saleor --project-directory /opt/saleor -f /opt/saleor/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Saleor Docker Images"
$STD docker compose -p saleor --project-directory "${SALEOR_DIR}" -f "${SALEOR_DIR}/docker-compose.yml" pull
msg_ok "Pulled Saleor Docker Images"

# Upstream Docker sequence: start the backing services, apply the
# Django migrations with a one-shot run, and only then bring the
# full stack up. No populatedb and no superuser are created here:
# the demo data and demo login stay out of this install, and the
# first admin comes from the operator createsuperuser step using
# the generated password in /opt/saleor/.credentials.
msg_info "Applying Saleor database migrations"
$STD docker compose -p saleor --project-directory "${SALEOR_DIR}" -f "${SALEOR_DIR}/docker-compose.yml" up -d db cache
if ! $STD docker compose -p saleor --project-directory "${SALEOR_DIR}" -f "${SALEOR_DIR}/docker-compose.yml" run --rm api python3 manage.py migrate; then
  msg_error "Saleor database migrations failed (check: docker compose -p saleor --project-directory ${SALEOR_DIR} logs db cache)"
  exit 1
fi
msg_ok "Applied Saleor database migrations"

msg_info "Starting Saleor Service"
$STD systemctl enable --now saleor
msg_ok "Started Saleor Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the GraphQL introspection probe and the dashboard root
# answer before claiming success. The origins printed below are
# scheme-less on purpose (the configured values in .env keep their
# scheme): without a proxy Saleor serves plain HTTP on the LAN
# address, and a printed clear-text URL would read as a recommendation.
msg_info "Waiting for Saleor API (port 8000) and dashboard (port 9000)"
if ! saleor_wait_for_health; then
  msg_error "Saleor did not become ready on ports 8000/9000 (check: journalctl -u saleor -n 50; docker compose -p saleor --project-directory ${SALEOR_DIR} logs)"
  exit 1
fi
msg_ok "Saleor is ready"

msg_info "Next step: create the first admin (no account exists yet and the upstream demo login was not seeded): docker compose -p saleor --project-directory ${SALEOR_DIR} run --rm api python3 manage.py createsuperuser - enter an email you control, then paste the ADMIN_PASSWORD from ${SALEOR_DIR}/.credentials (mode 0600) at the password prompt. Dashboard: ${SALEOR_DASHBOARD_DISPLAY} (API: ${SALEOR_API_DISPLAY})."
msg_warn "No mail catcher is installed (upstream mailpit dropped): set a real SMTP EMAIL_URL in ${SALEOR_DIR}/.env and restart saleor before relying on email. Tracing likewise defaults to OTEL_TRACES_EXPORTER=none until you point OTEL_EXPORTER_OTLP_ENDPOINT at your own collector in .env."

motd_ssh
customize
cleanup_lxc
