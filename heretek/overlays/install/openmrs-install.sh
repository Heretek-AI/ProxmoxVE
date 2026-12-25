#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openmrs/openmrs-distro-referenceapplication

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenMRS 3.x Reference Application (O3) is deployed exactly as upstream
# documents: the official Docker images from openmrs/
# openmrs-distro-referenceapplication under Docker Compose -- an nginx
# gateway, an O3 frontend (nginx), the Java backend (Tomcat, internal
# port 8080) and MariaDB -- with a generated .env holding the database
# and admin passwords. The compose file embedded below is upstream's
# docker-compose.yml (re-verified 2026-12-15 against tag 3.8.0 and
# main) except documented adaptations needed inside an LXC and for
# reproducible, secret-safe installs:
#   1. the gateway port is published as 8080:80 instead of 80:80, so the
#      LAN reaches the dedicated container on a non-privileged port
#      like any other Heretek app (the unprivileged LXC root can bind
#      80, but 8080 matches this catalogue's convention);
#   2. image tags/digests are Compose variables recorded in .env
#      (OPENMRS_TAG / OPENMRS_*_DIGEST and MARIADB_DIGEST), so installs
#      pin a tag+digest pair and the updater can bump/roll back without
#      editing the compose file -- never the floating qa/latest tags;
#   3. the MariaDB user/password, MariaDB root password and the OpenMRS
#      admin password are interpolated from a generated mode-0600 .env
#      instead of upstream's committed sample value "openmrs";
#   4. OMRS_CONFIG_MODULE_WEB_ADMIN is "false" (upstream production
#      guidance: modules must not be installable through the web UI)
#      and OMRS_ADMIN_USER_PASSWORD is set from the generated .env so
#      the first-boot admin password is never the documented default
#      Admin123.
# OMRS_CONFIG_AUTO_UPDATE_DATABASE / CREATE_TABLES stay "true" exactly
# as upstream's base compose: a fresh install must bootstrap an empty
# database on first start. Docker runs inside the LXC (nested); no host
# socket passthrough.
OPENMRS_DIR="/opt/openmrs"
OPENMRS_PORT="8080"

# Pinned upstream images (re-verified 2026-12-15 via the Docker Hub API
# https://hub.docker.com/v2/repositories/openmrs/<image>/tags/<tag>):
#   openmrs/openmrs-reference-application-3-gateway:3.8.0
#   openmrs/openmrs-reference-application-3-frontend:3.8.0
#   openmrs/openmrs-reference-application-3-backend:3.8.0
#   mariadb:10.11.7 (upstream's pinned database image)
# 3.8.0 is the newest stable tag of
# openmrs/openmrs-distro-referenceapplication (the git tag stream also
# carries 3.8.0-rc.* prereleases; GitHub releases are empty for this
# repo). Each OpenMRS image publishes linux/amd64 and linux/arm64.
OPENMRS_TAG="3.8.0"
OPENMRS_GATEWAY_DIGEST="sha256:d3d74a4ac174c9c1af03126ab947dbeeb71773e68bb0140231b6e4a43952673d"
OPENMRS_FRONTEND_DIGEST="sha256:248bf9bb307b737f04bb78ee0ef5d0a51e5e3c621a3064c7a88ff8c37b898aeb"
OPENMRS_BACKEND_DIGEST="sha256:a065687b9086c0249ca1eaca10c3a8c82b124acca7eebd61364b16b26a30dc76"
MARIADB_DIGEST="sha256:27292753bb759cd22be72e3c8192f1259ef47010c8634b5da0bc886845efe9fd"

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
# var_openmrs_version is exported by ct/openmrs.sh so it survives
# lxc-attach; exported values are honoured unattended.
OPENMRS_REQUESTED="${var_openmrs_version:-}"
if [[ -n "${OPENMRS_REQUESTED}" && "${OPENMRS_REQUESTED}" != "latest" ]]; then
  OPENMRS_REQUESTED="${OPENMRS_REQUESTED#v}"
fi
if [[ -n "${OPENMRS_REQUESTED}" && "${OPENMRS_REQUESTED}" != "latest" && ! "${OPENMRS_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid OpenMRS version: ${var_openmrs_version:-} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# openmrs-update [latest | X.Y.Z]: rewrites only the OpenMRS image pins
# (tag + gateway/frontend/backend digests) in .env, pulls before
# touching the running stack, stops it, snapshots the .env (pins +
# generated secrets; the databases live in the Compose volumes) for
# manual recovery, recreates the stack, polls the gateway health
# endpoint, and rolls the pin back if the new release never becomes
# healthy. Upgrading the backend runs Liquibase migrations against the
# MariaDB volume on first start of the new images
# (OMRS_CONFIG_AUTO_UPDATE_DATABASE=true), so a failed upgrade is rolled
# back by pin only -- if the new backend already migrated the schema,
# the previous images cannot read it and the retained .env snapshot
# plus a database backup are the manual recovery path (documented in
# frontend/public/json/openmrs.json). The MariaDB image pin is never
# bumped by an application update.
msg_info "Creating OpenMRS Updater"
cat <<'OUPDATE' >/usr/local/bin/openmrs-update
#!/usr/bin/env bash
# Usage: openmrs-update [latest | X.Y.Z]
set -euo pipefail

OPENMRS_DIR="${OPENMRS_DIR:-/opt/openmrs}"
COMPOSE_FILE="${OPENMRS_DIR}/docker-compose.yml"
ENV_FILE="${OPENMRS_DIR}/.env"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${OPENMRS_LOCK_FILE:-/var/lock/openmrs-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another openmrs-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no OpenMRS installation found at ${OPENMRS_DIR}" >&2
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

# resolve_digest IMAGE TAG: multi-arch index digest from Docker Hub.
# Fails closed: any unparseable/missing digest aborts the update.
resolve_digest() {
  local image="$1" tag="$2"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/${image}/tags/${tag}" |
    jq -r '.digest // empty'
}

resolve_tag() {
  local requested="$1" tag=""
  if [[ "${requested}" == "latest" ]]; then
    # Newest stable X.Y.Z tag (prereleases like 3.8.0-rc.1 are skipped;
    # the floating "latest" git tag is not a release version).
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      'https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-backend/tags?page_size=100' |
      jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | .name' |
      sort -V | tail -n 1)"
  else
    tag="${requested#v}"
  fi
  printf '%s' "${tag}"
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid OpenMRS release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get OPENMRS_TAG)"
[[ "${previous_tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed OpenMRS version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
previous_gateway_digest="$(env_get OPENMRS_GATEWAY_DIGEST)"
previous_frontend_digest="$(env_get OPENMRS_FRONTEND_DIGEST)"
previous_backend_digest="$(env_get OPENMRS_BACKEND_DIGEST)"
for _digest in "${previous_gateway_digest}" "${previous_frontend_digest}" "${previous_backend_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed OpenMRS image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "OpenMRS ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new backend may migrate the MariaDB volume in
# place, after which the older images cannot read it (see rollback note
# in the header).
if [[ "$(printf '%s\n%s\n' "${previous_tag}" "${tag}" | sort -V | tail -n 1)" != "${tag}" ]]; then
  echo "ERROR: resolved OpenMRS ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

gateway_digest="$(resolve_digest openmrs/openmrs-reference-application-3-gateway "${tag}")"
frontend_digest="$(resolve_digest openmrs/openmrs-reference-application-3-frontend "${tag}")"
backend_digest="$(resolve_digest openmrs/openmrs-reference-application-3-backend "${tag}")"
[[ "${gateway_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid gateway image digest for tag ${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}
[[ "${frontend_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid frontend image digest for tag ${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}
[[ "${backend_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid backend image digest for tag ${tag}; leaving ${previous_tag} unchanged" >&2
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
  echo "ERROR: ${why}; rolling back image pin to ${previous_tag}" >&2
  # Restore the previous pin first so any recreate uses the old images.
  env_set OPENMRS_TAG "${previous_tag}" || true
  env_set OPENMRS_GATEWAY_DIGEST "${previous_gateway_digest}" || true
  env_set OPENMRS_FRONTEND_DIGEST "${previous_frontend_digest}" || true
  env_set OPENMRS_BACKEND_DIGEST "${previous_backend_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pin; a failure here leaves the old
    # pin recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${OPENMRS_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart openmrs >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (.env: pins + generated secrets) for manual recovery; it is never auto-restored. The database lives in the Compose volumes (db-data, openmrs-data); back them up before updating - a backend that already migrated the schema cannot be rolled back by pin alone." >&2
  fi
}

# Rollback on any failure. The trap is armed only after the previous
# pin has been read and the new digests validated, so the lock and
# validation exits above intentionally have no trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "openmrs/openmrs-reference-application-3-gateway:${tag}"
docker pull "openmrs/openmrs-reference-application-3-frontend:${tag}"
docker pull "openmrs/openmrs-reference-application-3-backend:${tag}"

# Snapshot before the new backend can migrate anything: stop the stack,
# then copy .env (pins + generated secrets). The snapshot is kept for
# manual recovery, never auto-restored (a downgrade cannot read newer
# schema, and auto-restoring would silently discard writes accepted by
# the new release). A failed stop aborts before the copy: never snapshot
# a live stack. The armed trap restarts the old release.
recovery_needed=1
systemctl stop openmrs
backup_dir="${OPENMRS_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pins (OpenMRS images only; the MariaDB pin is untouched) and
# recreate the stack through the systemd unit.
env_set OPENMRS_TAG "${tag}" || { echo "ERROR: failed to pin OPENMRS_TAG=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set OPENMRS_GATEWAY_DIGEST "${gateway_digest}" || { echo "ERROR: failed to pin OPENMRS_GATEWAY_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set OPENMRS_FRONTEND_DIGEST "${frontend_digest}" || { echo "ERROR: failed to pin OPENMRS_FRONTEND_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set OPENMRS_BACKEND_DIGEST "${backend_digest}" || { echo "ERROR: failed to pin OPENMRS_BACKEND_DIGEST in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1
systemctl restart openmrs

# The systemd unit is oneshot (docker compose up -d), so `systemctl
# restart` returning only proves the containers were created. Poll the
# gateway health endpoint (200 once the backend finished starting;
# first start runs schema creation, Liquibase migrations and the demo
# content initializer, so allow a generous window) before declaring
# success. On timeout the EXIT trap restores the previous pin.
healthy=0
health_tries="${OPENMRS_HEALTH_TRIES:-120}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=120 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1:8080/openmrs/health/started >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 5
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: OpenMRS ${tag} did not become healthy on port 8080" >&2
  exit 1
fi

trap - EXIT
echo "Installed OpenMRS ${tag}"
OUPDATE
chmod +x /usr/local/bin/openmrs-update
msg_ok "Created OpenMRS Updater"

msg_info "Installing OpenMRS ${OPENMRS_TAG}"
install -d -m 0755 "$OPENMRS_DIR" "${OPENMRS_DIR}/backups"

# Resolve the install pin before writing any file. Default is the
# pinned release above; "latest" or an explicit X.Y.Z (exported by
# ct/openmrs.sh) resolves the concrete tag and its three Docker Hub
# index digests, failing closed on anything unparseable.
INSTALL_TAG="${OPENMRS_TAG}"
INSTALL_GATEWAY_DIGEST="${OPENMRS_GATEWAY_DIGEST}"
INSTALL_FRONTEND_DIGEST="${OPENMRS_FRONTEND_DIGEST}"
INSTALL_BACKEND_DIGEST="${OPENMRS_BACKEND_DIGEST}"
if [[ "${OPENMRS_REQUESTED:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-backend/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | .name' |
    sort -V | tail -n 1)"
  INSTALL_GATEWAY_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-gateway/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
  INSTALL_FRONTEND_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-frontend/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
  INSTALL_BACKEND_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-backend/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
elif [[ -n "${OPENMRS_REQUESTED:-}" ]]; then
  INSTALL_TAG="${OPENMRS_REQUESTED}"
  INSTALL_GATEWAY_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-gateway/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
  INSTALL_FRONTEND_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-frontend/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
  INSTALL_BACKEND_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-backend/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
fi
[[ "${INSTALL_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid OpenMRS release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
for _digest in "${INSTALL_GATEWAY_DIGEST}" "${INSTALL_FRONTEND_DIGEST}" "${INSTALL_BACKEND_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve a valid OpenMRS image digest for ${INSTALL_TAG}"
    exit 1
  }
done

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: OMRS_DB_PASSWORD, MYSQL_ROOT_PASSWORD and
# OMRS_ADMIN_USER_PASSWORD are the MariaDB credentials, the MariaDB root
# password and the first-boot OpenMRS admin password. Generate a fresh
# high-entropy value per install (never committed, never reused), write
# them under a restrictive umask so the file is never briefly
# world-readable, and keep it mode 600. Changing OMRS_DB_PASSWORD or
# MYSQL_ROOT_PASSWORD after the MariaDB volume is initialized does NOT
# rotate the live database passwords (MariaDB only applies them on an
# empty data directory), so an existing .env is preserved verbatim on
# reinstall; the admin password can be rotated later inside OpenMRS.
if [[ ! -e "${OPENMRS_DIR}/.env" ]]; then
  OMRS_DB_PASSWORD_VALUE="$(openssl rand -hex 32)"
  MYSQL_ROOT_PASSWORD_VALUE="$(openssl rand -hex 32)"
  OMRS_ADMIN_PASSWORD_VALUE="$(openssl rand -hex 16)"
  for _secret in "${OMRS_DB_PASSWORD_VALUE}" "${MYSQL_ROOT_PASSWORD_VALUE}" "${OMRS_ADMIN_PASSWORD_VALUE}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{32,64}$ ]] || {
      msg_error "Failed to generate an OpenMRS secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${OPENMRS_DIR}/.env"
# OpenMRS Reference Application runtime configuration.
# Secrets below are generated per install; keep this file mode 600.
TAG=${INSTALL_TAG}
OPENMRS_TAG=${INSTALL_TAG}
OPENMRS_GATEWAY_DIGEST=${INSTALL_GATEWAY_DIGEST}
OPENMRS_FRONTEND_DIGEST=${INSTALL_FRONTEND_DIGEST}
OPENMRS_BACKEND_DIGEST=${INSTALL_BACKEND_DIGEST}
MARIADB_DIGEST=${MARIADB_DIGEST}

OMRS_DB_USER=openmrs
OMRS_DB_PASSWORD=${OMRS_DB_PASSWORD_VALUE}
MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD_VALUE}
OMRS_ADMIN_USER_PASSWORD=${OMRS_ADMIN_PASSWORD_VALUE}
EOF
  )
  chmod 600 "${OPENMRS_DIR}/.env"
fi
chmod 600 "${OPENMRS_DIR}/.env"
msg_ok "Created OpenMRS Config"

# --- docker-compose.yml: upstream verbatim + documented adaptations ---------
# Upstream: https://github.com/openmrs/openmrs-distro-referenceapplication
# (docker-compose.yml at tag 3.8.0). Adaptations (see header): gateway
# port 8080:80, digest-pinned images via .env, generated DB/admin
# secrets, OMRS_CONFIG_MODULE_WEB_ADMIN=false +
# OMRS_ADMIN_USER_PASSWORD from .env. The demo-content defaults
# (SPA_CONFIG_URLS core_demo, AUTO_UPDATE/CREATE_TABLES true) are
# upstream's and kept so a fresh install bootstraps itself.
cat >"${OPENMRS_DIR}/docker-compose.yml" <<'EOF'
services:
  gateway:
    image: openmrs/openmrs-reference-application-3-gateway:${OPENMRS_TAG}@${OPENMRS_GATEWAY_DIGEST}
    restart: "unless-stopped"
    depends_on:
      - frontend
      - backend
    ports:
      - "8080:80"

  frontend:
    image: openmrs/openmrs-reference-application-3-frontend:${OPENMRS_TAG}@${OPENMRS_FRONTEND_DIGEST}
    restart: "unless-stopped"
    environment:
      SPA_PATH: /openmrs/spa
      API_URL: /openmrs
      SPA_CONFIG_URLS: /openmrs/spa/config-core_demo.json
      SPA_DEFAULT_LOCALE:
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost/"]
      timeout: 5s
    depends_on:
      - backend

  backend:
    image: openmrs/openmrs-reference-application-3-backend:${OPENMRS_TAG}@${OPENMRS_BACKEND_DIGEST}
    restart: "unless-stopped"
    depends_on:
      - db
    environment:
      OMRS_CONFIG_MODULE_WEB_ADMIN: "false"
      OMRS_ADMIN_USER_PASSWORD: ${OMRS_ADMIN_USER_PASSWORD}
      OMRS_CONFIG_AUTO_UPDATE_DATABASE: "true"
      OMRS_CONFIG_CREATE_TABLES: "true"
      OMRS_CONFIG_CONNECTION_SERVER: db
      OMRS_CONFIG_CONNECTION_DATABASE: openmrs
      OMRS_CONFIG_CONNECTION_USERNAME: ${OMRS_DB_USER:-openmrs}
      OMRS_CONFIG_CONNECTION_PASSWORD: ${OMRS_DB_PASSWORD}
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8080/openmrs"]
      timeout: 5s
    volumes:
      - openmrs-data:/openmrs/data

  # MariaDB
  db:
    image: mariadb:10.11.7@${MARIADB_DIGEST}
    restart: "unless-stopped"
    command: "mysqld --character-set-server=utf8mb4 --collation-server=utf8mb4_general_ci"
    healthcheck:
      test: "mysql --user=${OMRS_DB_USER:-openmrs} --password=${OMRS_DB_PASSWORD} --execute \"SHOW DATABASES;\""
      interval: 3s
      timeout: 1s
      retries: 5
    environment:
      MYSQL_DATABASE: openmrs
      MYSQL_USER: ${OMRS_DB_USER:-openmrs}
      MYSQL_PASSWORD: ${OMRS_DB_PASSWORD}
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD}
    volumes:
      - db-data:/var/lib/mysql

volumes:
  openmrs-data: ~
  db-data: ~
EOF
chmod 0644 "${OPENMRS_DIR}/docker-compose.yml"
msg_ok "Installed OpenMRS ${INSTALL_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/openmrs.service <<'EOF'
[Unit]
Description=OpenMRS 3.x Reference Application EMR (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/openmrs
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling OpenMRS Docker Images"
cd "$OPENMRS_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled OpenMRS Docker Images"

msg_info "Starting OpenMRS Service"
$STD systemctl enable --now openmrs
msg_ok "Started OpenMRS Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeout) until the gateway
# health endpoint answers before claiming success. First start creates
# the schema, runs Liquibase migrations and loads the demo content, so
# allow up to 10 minutes on the default container size.
msg_info "Waiting for OpenMRS HTTP server (first start initializes the database)"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/openmrs/health/started >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "OpenMRS did not become ready on port 8080 (check: journalctl -u openmrs -n 50 and docker compose logs backend)"
  exit 1
fi
msg_ok "OpenMRS is ready"

motd_ssh
customize
cleanup_lxc
