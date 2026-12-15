#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://unopim.com

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# UnoPim (Laravel PIM) is deployed exactly as upstream documents
# self-hosting with its pre-built images: webkul/unopim (Apache+PHP)
# under Docker Compose with PostgreSQL 16, Redis 7.2, Elasticsearch
# 8.17, a queue worker, a scheduler and loopback-only Mailpit. The
# compose file embedded below is upstream's compose.yaml verbatim
# (re-verified 2026-12-15 against tag v3.1.4) except these documented
# adaptations required by running it inside an LXC and pinning
# reproducibly:
#   1. the app port is published on all interfaces as 80:80 instead of
#      ${APP_PORT:-8000}:80, so the LAN reaches the dedicated container
#      on the standard HTTP port like any other Heretek app;
#   2. APP_URL is seeded with this container's LAN address
#      (http://<IP>) instead of http://localhost:8000;
#   3. every image is a Compose variable pair (repo:tag@digest)
#      recorded in .env, so installs pin a tag+digest and the updater
#      can bump/roll back without editing the compose file;
#   4. INSTALLER_ADMIN_EMAIL/PASSWORD are passed to the app service
#      (upstream's .env.docker documents them; the 3.1.4 compose.yaml
#      omits them) with a per-install generated password, so the
#      AdminsTableSeeder creates admin@example.com with a known
#      secret instead of writing storage/app/admin-credentials.txt;
#   5. DB_PASSWORD is generated per install instead of upstream's
#      committed sample value "unopim".
# All other properties (healthchecks, depends_on conditions, Redis
# queue retry-after, Elasticsearch single-node settings, loopback-only
# Mailpit, log rotation) are upstream's. Docker runs inside the LXC
# (nested); no host socket passthrough.
UNOPIM_DIR="/opt/unopim"

# Pinned upstream images (re-verified 2026-12-15 via the Docker Hub API;
# linux/amd64 + linux/arm64 where published). Only the latest 3.x minor
# receives patch releases (upstream SECURITY.md), so the pin is the
# newest 3.1.x patch at install time.
UNOPIM_PINNED_VERSION="3.1.4"
UNOPIM_PINNED_DIGEST="sha256:063fb1cfe03176b5ec38abed6a945fd51911ae6d6f5494cff04e1d450b99da87"
UNOPIM_QUEUE_PINNED_DIGEST="sha256:0532607c5bb2f458991cd74b1c45941326c159becf18420167dfa4ea071de51c"
POSTGRES_DIGEST="sha256:38fc304aa5b136f221507ef048367b45c83eb46f171b72bb944de128966a79d6"
REDIS_DIGEST="sha256:2f66de68111e64c3927859f158f8e666066dae2b97d9f82770a6f37a5aa1c335"
ELASTICSEARCH_DIGEST="sha256:0681af5779b516b0652df86aa1db52e225f2d4e68bb3a3099534377b7f788739"
MAILPIT_DIGEST="sha256:81370195cd4a0eab9604d17c2617a7525b0486f9365555253b6c5376c6350f1a"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_unopim_version is exported by ct/unopim.sh so it survives
# lxc-attach; exported values are honoured unattended.
UNOPIM_REQUESTED="${var_unopim_version:-}"
if [[ -n "${UNOPIM_REQUESTED}" && "${UNOPIM_REQUESTED}" != "latest" ]]; then
  UNOPIM_REQUESTED="${UNOPIM_REQUESTED#v}"
fi
if [[ -n "${UNOPIM_REQUESTED}" && "${UNOPIM_REQUESTED}" != "latest" && ! "${UNOPIM_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid UnoPim version: ${var_unopim_version:-} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi

# resolve_unopim_tag REQUESTED: concrete X.Y.Z tag. "latest" (and empty)
# is the newest 3.x tag on Docker Hub (upstream patches only the latest
# 3.x minor); anything else is an explicit tag. Fails closed: callers
# abort on empty output.
resolve_unopim_tag() {
  local requested="$1" tag=""
  if [[ "${requested}" == "latest" || -z "${requested}" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      'https://hub.docker.com/v2/repositories/webkul/unopim/tags?page_size=100' |
      jq -r '.results[]? | select(.name | test("^3\\.[0-9]+\\.[0-9]+$")) | .name' | sort -V | tail -n 1)"
  else
    tag="v${requested#v}"
    tag="${tag#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_unopim_digest REPO TAG: multi-arch index digest from Docker Hub.
resolve_unopim_digest() {
  local repo="$1" tag="$2" digest=""
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}" | jq -r '.digest // empty')"
  printf '%s' "${digest}"
}

# --- Updater ----------------------------------------------------------------
# unopim-update [latest | X.Y.Z]: rewrites only the app/queue image pins
# (UNOPIM_TAG + UNOPIM_DIGEST + UNOPIM_QUEUE_DIGEST) in .env, resolves
# both digests from Docker Hub, refuses downgrades, pulls before
# touching the running stack, snapshots the PostgreSQL database
# (pg_dumpall) plus .env and a storage tarball for manual recovery,
# recreates the stack (the app entrypoint runs pending migrations on
# start), polls Laravel's /up health endpoint on loopback, and rolls
# the pins back if the new release never becomes healthy. A schema
# already migrated by a newer release cannot be read by the older
# image, so after a failed start the retained snapshot is the rollback
# path (restore it by hand), exactly as upstream's UPGRADE.md expects.
msg_info "Creating UnoPim Updater"
cat <<'UUPDATE' >/usr/local/bin/unopim-update
#!/usr/bin/env bash
# Usage: unopim-update [latest | X.Y.Z]
set -euo pipefail

UNOPIM_DIR="${UNOPIM_DIR:-/opt/unopim}"
COMPOSE_FILE="${UNOPIM_DIR}/docker-compose.yml"
ENV_FILE="${UNOPIM_DIR}/.env"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${UNOPIM_LOCK_FILE:-/var/lock/unopim-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another unopim-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no UnoPim installation found at ${UNOPIM_DIR}" >&2
  exit 1
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line=""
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

resolve_tag() {
  local requested="$1" tag=""
  if [[ "${requested}" == "latest" || -z "${requested}" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      'https://hub.docker.com/v2/repositories/webkul/unopim/tags?page_size=100' |
      jq -r '.results[]? | select(.name | test("^3\\.[0-9]+\\.[0-9]+$")) | .name' | sort -V | tail -n 1)"
  else
    tag="${requested#v}"
  fi
  printf '%s' "${tag}"
}

resolve_digest() {
  local repo="$1" tag="$2" digest=""
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}" | jq -r '.digest // empty')"
  printf '%s' "${digest}"
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid UnoPim release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get UNOPIM_TAG)"
previous_digest="$(env_get UNOPIM_DIGEST)"
previous_queue_digest="$(env_get UNOPIM_QUEUE_DIGEST)"
[[ "${previous_tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed UnoPim version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed UnoPim image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "UnoPim ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the PostgreSQL schema in
# place (the app entrypoint migrates on every start), after which the
# older image cannot read it (see rollback note).
if [[ "$(printf '%s\n%s\n' "${previous_tag}" "${tag}" | sort -V | tail -n 1)" != "${tag}" ]]; then
  echo "ERROR: resolved UnoPim ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

new_digest="$(resolve_digest "webkul/unopim" "${tag}")"
queue_digest="$(resolve_digest "webkul/unopim-queue" "${tag}")"
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for webkul/unopim:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}
[[ "${queue_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for webkul/unopim-queue:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}

backup_dir=""
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image pins to ${previous_tag}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set UNOPIM_TAG "${previous_tag}" || true
  env_set UNOPIM_DIGEST "${previous_digest}" || true
  if [[ "${previous_queue_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    env_set UNOPIM_QUEUE_DIGEST "${previous_queue_digest}" || true
  fi
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pins; a failure here leaves the old
    # pins recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${UNOPIM_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart unopim >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (PostgreSQL dump, .env and storage tarball) for manual recovery; it is never auto-restored." >&2
  fi
}

# Rollback on any failure. The trap is armed only after the previous
# pins have been read and the new digests validated, so the lock and
# validation exits above intentionally have no trap: nothing has been
# touched yet there.
rc=0
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running stack: a slow or failed pull (unknown
# tag, registry outage) leaves the current release serving.
docker pull "webkul/unopim:${tag}"
docker pull "webkul/unopim-queue:${tag}"

# Snapshot before the new image can migrate anything: stop the stack,
# then dump PostgreSQL (pg_dumpall inside the postgres container),
# copy .env and tar the shared storage volume (uploaded media, OAuth
# keys, the persisted APP_KEY). The snapshot is kept for manual
# recovery, never auto-restored (a downgrade cannot read a newer
# schema, and auto-restoring would silently discard writes accepted by
# the new release). A failed stop aborts before the copy: never
# snapshot a live database. The armed trap restarts the old release.
recovery_needed=1
systemctl stop unopim
backup_dir="${UNOPIM_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
docker compose --project-directory "${UNOPIM_DIR}" -f "${COMPOSE_FILE}" up -d unopim-pgsql
pg_ready=0
for _ in $(seq 1 30); do
  if docker compose --project-directory "${UNOPIM_DIR}" -f "${COMPOSE_FILE}" exec -T unopim-pgsql pg_isready -U unopim -d unopim >/dev/null 2>&1; then
    pg_ready=1
    break
  fi
  sleep 2
done
[[ "${pg_ready}" == "1" ]] || {
  echo "ERROR: PostgreSQL did not become ready for the pre-update snapshot" >&2
  exit 1
}
docker compose --project-directory "${UNOPIM_DIR}" -f "${COMPOSE_FILE}" exec -T unopim-pgsql \
  pg_dumpall -U unopim --clean --if-exists >"${backup_dir}/unopim-db.sql"
docker compose --project-directory "${UNOPIM_DIR}" -f "${COMPOSE_FILE}" exec -T unopim \
  tar -cf - -C /var/www/html storage >"${backup_dir}/storage.tar" || true
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pins (app + queue images; PostgreSQL/Redis/Elasticsearch/
# Mailpit pins untouched) and recreate the stack through the systemd
# unit. The app entrypoint applies pending migrations on start.
env_set UNOPIM_TAG "${tag}" || { echo "ERROR: failed to pin UNOPIM_TAG=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set UNOPIM_DIGEST "${new_digest}" || { echo "ERROR: failed to pin UNOPIM_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set UNOPIM_QUEUE_DIGEST "${queue_digest}" || { echo "ERROR: failed to pin UNOPIM_QUEUE_DIGEST in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1
systemctl restart unopim

# The systemd unit is oneshot (docker compose up -d, service unopim),
# so `systemctl restart` returning only proves the containers were
# created. Laravel's /up health endpoint must answer on loopback
# before success is declared (the app publishes 80:80 inside the LXC).
healthy=0
health_tries="${UNOPIM_HEALTH_TRIES:-60}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1/up >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 5
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: UnoPim ${tag} did not become healthy on port 80" >&2
  exit 1
fi

trap - EXIT
echo "Installed UnoPim ${tag}"
UUPDATE
chmod +x /usr/local/bin/unopim-update
msg_ok "Created UnoPim Updater"

msg_info "Installing UnoPim"
install -d -m 0755 "$UNOPIM_DIR" "${UNOPIM_DIR}/backups"

# Resolve the install pin before writing any file. Default is the
# pinned release above; "latest" or an explicit X.Y.Z (exported by
# ct/unopim.sh hits the same resolution) resolves the concrete tag and
# its Docker Hub index digests, failing closed on anything unparseable.
INSTALL_TAG="${UNOPIM_PINNED_VERSION}"
INSTALL_DIGEST="${UNOPIM_PINNED_DIGEST}"
INSTALL_QUEUE_DIGEST="${UNOPIM_QUEUE_PINNED_DIGEST}"
if [[ "${UNOPIM_REQUESTED}" == "latest" || -n "${UNOPIM_REQUESTED}" ]]; then
  INSTALL_TAG="$(resolve_unopim_tag "${UNOPIM_REQUESTED:-latest}")"
  INSTALL_DIGEST="$(resolve_unopim_digest "webkul/unopim" "${INSTALL_TAG}")"
  INSTALL_QUEUE_DIGEST="$(resolve_unopim_digest "webkul/unopim-queue" "${INSTALL_TAG}")"
fi
[[ "${INSTALL_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid UnoPim release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
[[ "${INSTALL_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid UnoPim image digest for ${INSTALL_TAG}"
  exit 1
}
[[ "${INSTALL_QUEUE_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid UnoPim queue image digest for ${INSTALL_TAG}"
  exit 1
}

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: DB_PASSWORD signs nothing but gates the PostgreSQL data;
# INSTALLER_ADMIN_PASSWORD is the first admin's password (the seeder
# bcrypts it and never overwrites existing admin rows). Generate fresh
# high-entropy values per install (never committed, never reused).
# APP_KEY is deliberately left empty: the app entrypoint generates it
# once and persists it to the shared storage volume
# (storage/app/private/.app_key), so queue/scheduler share it and it
# is never replaced. Upstream's compose defaults ship DB_PASSWORD as
# the literal "unopim"; the installer writes generated values under a
# restrictive umask so the file is never briefly world-readable, and
# keeps it mode 600. An existing .env is preserved verbatim on
# reinstall (rotating DB_PASSWORD would lock the app out of its data).
LOCAL_IP="${LOCAL_IP:-$(hostname -I | awk '{print $1}')}"
if [[ ! -e "${UNOPIM_DIR}/.env" ]]; then
  DB_PASSWORD_VALUE="$(openssl rand -hex 32)"
  ADMIN_PASSWORD_VALUE="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 20)"
  for _secret in "${DB_PASSWORD_VALUE}" "${ADMIN_PASSWORD_VALUE}"; do
    [[ -n "${_secret}" ]] || {
      msg_error "Failed to generate an UnoPim secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${UNOPIM_DIR}/.env"
# UnoPim runtime configuration (upstream compose.yaml shape).
# Secrets below are generated per install; keep this file mode 600.
APP_NAME=UnoPim
APP_ENV=production
APP_DEBUG=false
APP_URL=http://${LOCAL_IP}
APP_ADMIN_URL=admin
APP_TIMEZONE=UTC
APP_LOCALE=en_US
APP_CURRENCY=USD
APP_CHANNEL=default
APP_KEY=
DB_DATABASE=unopim
DB_USERNAME=unopim
DB_PASSWORD=${DB_PASSWORD_VALUE}
INSTALLER_ADMIN_EMAIL=admin@example.com
INSTALLER_ADMIN_PASSWORD=${ADMIN_PASSWORD_VALUE}
UNOPIM_IMAGE=webkul/unopim
UNOPIM_TAG=${INSTALL_TAG}
UNOPIM_DIGEST=${INSTALL_DIGEST}
UNOPIM_QUEUE_IMAGE=webkul/unopim-queue
UNOPIM_QUEUE_DIGEST=${INSTALL_QUEUE_DIGEST}
POSTGRES_IMAGE=postgres:16-alpine
POSTGRES_DIGEST=${POSTGRES_DIGEST}
REDIS_IMAGE=redis:7.2-alpine
REDIS_DIGEST=${REDIS_DIGEST}
ELASTICSEARCH_IMAGE=elasticsearch:8.17.0
ELASTICSEARCH_DIGEST=${ELASTICSEARCH_DIGEST}
MAILPIT_IMAGE=axllent/mailpit:v1.21
MAILPIT_DIGEST=${MAILPIT_DIGEST}
EOF
  )
  chmod 600 "${UNOPIM_DIR}/.env"
  # The generated admin password is shown once here and persisted to
  # /root/unopim.creds below (mode 600); it also lives in .env, which
  # the seeder reads on first boot only.
fi
chmod 600 "${UNOPIM_DIR}/.env"
# Re-read the persisted admin password for the credentials file; on a
# reinstall the existing .env keeps its original value.
ADMIN_PASSWORD_VALUE="$(sed -n 's/^INSTALLER_ADMIN_PASSWORD=//p' "${UNOPIM_DIR}/.env" | head -n 1)"
[[ -n "${ADMIN_PASSWORD_VALUE}" ]] || {
  msg_error "Cannot read the UnoPim admin password from ${UNOPIM_DIR}/.env; refusing to continue"
  exit 1
}
msg_ok "Created UnoPim Config"

# --- docker-compose.yml: upstream v3.1.4 + 5 documented adaptations -------
cat >"${UNOPIM_DIR}/docker-compose.yml" <<'EOF'
name: unopim

x-logging: &default-logging
  driver: "json-file"
  options:
    max-size: "10m"
    max-file: "3"

x-app-environment: &app-environment
  APP_NAME: "${APP_NAME:-UnoPim}"
  APP_ENV: "${APP_ENV:-production}"
  APP_DEBUG: "${APP_DEBUG:-false}"
  APP_URL: "${APP_URL:-http://localhost}"
  APP_ADMIN_URL: "${APP_ADMIN_URL:-admin}"
  APP_TIMEZONE: "${APP_TIMEZONE:-UTC}"
  APP_LOCALE: "${APP_LOCALE:-en_US}"
  APP_CURRENCY: "${APP_CURRENCY:-USD}"
  APP_CHANNEL: "${APP_CHANNEL:-default}"
  APP_KEY: "${APP_KEY:-}"
  DB_CONNECTION: pgsql
  DB_HOST: unopim-pgsql
  DB_PORT: "5432"
  DB_PREFIX: ""
  DB_DATABASE: "${DB_DATABASE:-unopim}"
  DB_USERNAME: "${DB_USERNAME:-unopim}"
  DB_PASSWORD: "${DB_PASSWORD:-unopim}"
  CACHE_STORE: redis
  QUEUE_CONNECTION: redis
  REDIS_HOST: unopim-redis
  REDIS_PORT: "6379"
  REDIS_PASSWORD: "null"
  # Must stay above the longest job timeout — ExportBatch scales its own to
  # max(600, rows * 3), and the 90s default would release a still-running
  # export back onto the queue and process it twice.
  REDIS_QUEUE_RETRY_AFTER: "${REDIS_QUEUE_RETRY_AFTER:-7200}"
  ELASTICSEARCH_ENABLED: "${ELASTICSEARCH_ENABLED:-true}"
  ELASTICSEARCH_HOST: unopim-elasticsearch:9200
  ELASTICSEARCH_INDEX_PREFIX: "${ELASTICSEARCH_INDEX_PREFIX:-unopim}"
  MAIL_MAILER: smtp
  MAIL_HOST: unopim-mailpit
  MAIL_PORT: "1025"
  MAIL_FROM_ADDRESS: "${MAIL_FROM_ADDRESS:-admin@example.com}"

x-app-depends: &app-depends
  unopim-pgsql:
    condition: service_healthy
    required: false
  unopim-redis:
    condition: service_healthy
  unopim-elasticsearch:
    condition: service_healthy

services:
  # ---------------------------------------------------------------------------
  # Application (Apache + PHP). Runs migrations on start unless told not to.
  # ---------------------------------------------------------------------------
  unopim:
    image: ${UNOPIM_IMAGE}:${UNOPIM_TAG}@${UNOPIM_DIGEST}
    ports:
      - "80:80"
    volumes:
      - unopim-storage:/var/www/html/storage
    restart: unless-stopped
    environment:
      <<: *app-environment
      UNOPIM_SKIP_MIGRATIONS: "${UNOPIM_SKIP_MIGRATIONS:-false}"
      INSTALLER_ADMIN_EMAIL: "${INSTALLER_ADMIN_EMAIL:-}"
      INSTALLER_ADMIN_PASSWORD: "${INSTALLER_ADMIN_PASSWORD:-}"
    depends_on: *app-depends
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://localhost/up > /dev/null || exit 1"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 120s
    logging: *default-logging

  # ---------------------------------------------------------------------------
  # Queue worker
  # ---------------------------------------------------------------------------
  unopim-queue:
    image: ${UNOPIM_QUEUE_IMAGE}:${UNOPIM_TAG}@${UNOPIM_QUEUE_DIGEST}
    volumes:
      - unopim-storage:/var/www/html/storage
    restart: unless-stopped
    environment:
      <<: *app-environment
      QUEUE_NAMES: "${QUEUE_NAMES:-webhooks,system,completeness,default,publication}"
    depends_on:
      <<: *app-depends
      unopim:
        condition: service_healthy
    logging: *default-logging

  # ---------------------------------------------------------------------------
  # Scheduler (replaces cron)
  # ---------------------------------------------------------------------------
  unopim-scheduler:
    image: ${UNOPIM_QUEUE_IMAGE}:${UNOPIM_TAG}@${UNOPIM_QUEUE_DIGEST}
    entrypoint: ["/var/www/html/dockerfiles/scheduler-entrypoint.sh"]
    volumes:
      - unopim-storage:/var/www/html/storage
    restart: unless-stopped
    environment:
      <<: *app-environment
    depends_on:
      <<: *app-depends
      unopim:
        condition: service_healthy
    logging:
      driver: "json-file"
      options:
        max-size: "5m"
        max-file: "2"

  # ---------------------------------------------------------------------------
  # PostgreSQL 16 (default engine)
  # ---------------------------------------------------------------------------
  unopim-pgsql:
    image: ${POSTGRES_IMAGE}@${POSTGRES_DIGEST}
    volumes:
      - unopim-pgsql-data:/var/lib/postgresql/data
    restart: unless-stopped
    environment:
      POSTGRES_DB: "${DB_DATABASE:-unopim}"
      POSTGRES_USER: "${DB_USERNAME:-unopim}"
      POSTGRES_PASSWORD: "${DB_PASSWORD:-unopim}"
      POSTGRES_INITDB_ARGS: "--encoding=UTF8 --locale=C"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${DB_USERNAME:-unopim} -d ${DB_DATABASE:-unopim}"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 20s
    logging: *default-logging

  # ---------------------------------------------------------------------------
  # Redis 7.2 (cache + queue backend)
  # ---------------------------------------------------------------------------
  unopim-redis:
    image: ${REDIS_IMAGE}@${REDIS_DIGEST}
    volumes:
      - unopim-redis-data:/data
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 3
      start_period: 10s
    logging:
      driver: "json-file"
      options:
        max-size: "5m"
        max-file: "2"

  # ---------------------------------------------------------------------------
  # Elasticsearch 8.17 (product + category search)
  # ---------------------------------------------------------------------------
  unopim-elasticsearch:
    image: ${ELASTICSEARCH_IMAGE}@${ELASTICSEARCH_DIGEST}
    hostname: unopim-elasticsearch
    environment:
      - discovery.type=single-node
      - xpack.security.enabled=false
      - node.name=unopim-elasticsearch
      - cluster.name=unopim
      - "ES_JAVA_OPTS=${ES_JAVA_OPTS:--Xms512m -Xmx512m}"
    volumes:
      - unopim-elasticsearch-data:/usr/share/elasticsearch/data
    restart: unless-stopped
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://localhost:9200/_cluster/health > /dev/null || exit 1"]
      interval: 15s
      timeout: 10s
      retries: 5
      start_period: 45s
    logging: *default-logging

  # ---------------------------------------------------------------------------
  # Mailpit — catches outgoing mail, UI on http://localhost:8025
  # ---------------------------------------------------------------------------
  unopim-mailpit:
    image: ${MAILPIT_IMAGE}@${MAILPIT_DIGEST}
    ports:
      - "127.0.0.1:${FORWARD_MAILPIT_PORT:-8025}:8025"
    restart: unless-stopped
    logging:
      driver: "json-file"
      options:
        max-size: "5m"
        max-file: "2"

volumes:
  unopim-storage:
  unopim-pgsql-data:
  unopim-redis-data:
  unopim-elasticsearch-data:
EOF
chmod 0644 "${UNOPIM_DIR}/docker-compose.yml"
msg_ok "Installed UnoPim ${INSTALL_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/unopim.service <<'EOF'
[Unit]
Description=UnoPim product information management (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/unopim
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling UnoPim Docker Images"
cd "$UNOPIM_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled UnoPim Docker Images"

msg_info "Saving Credentials"
install -m 600 /dev/null /root/unopim.creds
cat <<EOF >/root/unopim.creds
UnoPim Credentials
URL: http://${LOCAL_IP}/admin
Admin email: admin@example.com
Admin password: ${ADMIN_PASSWORD_VALUE}
Database password and all image pins: /opt/unopim/.env (mode 600)
Change the admin password immediately after your first login, then delete this file.
EOF
chmod 600 /root/unopim.creds
unset ADMIN_PASSWORD_VALUE DB_PASSWORD_VALUE
msg_ok "Saved Credentials"

msg_info "Starting UnoPim Service"
$STD systemctl enable --now unopim
msg_ok "Started UnoPim Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created; the app
# entrypoint still has to migrate, seed and index on first boot.
# Wait (bounded by an overall deadline, each probe by its own
# timeouts) until Laravel's /up health endpoint answers on loopback
# before claiming success.
msg_info "Waiting for UnoPim HTTP server"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1/up >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "UnoPim did not become ready on port 80 (check: journalctl -u unopim -n 50; docker compose -f ${UNOPIM_DIR}/docker-compose.yml logs unopim)"
  exit 1
fi
msg_ok "UnoPim is ready"

motd_ssh
customize
cleanup_lxc
