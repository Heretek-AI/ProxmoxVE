#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/steve-community/steve

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/overleaf-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SteVe (Steckdosenverwaltung, upstream steve-community/steve, GPL-3.0)
# is an OCPP 1.2/1.5/1.6 charge-point management system: a Spring Boot
# WAR (Java 25, embedded Jetty) backed by an external MariaDB/MySQL
# database.
#
# A Homebrew-tap formula was assessed and rejected as a BLOCKER (see
# Heretek-AI/homebrew-tap PR 238, docs/steve-assessment.md in the tap):
# upstream publishes source only (zero release assets), and both the
# Flyway migration and jOOQ code generation run inside the Maven
# generate-sources phase against a live database. The resulting WAR
# also carries no migration SQL and no Flyway runtime, so it cannot
# create its schema on a poured machine. The assessment's supported
# installer alternative is exactly this Docker Compose deployment:
# build upstream's own Docker layout (eclipse-temurin JDK 25 runtime
# image with the pinned source tree mounted at /code, beside MariaDB
# 10.11.16) inside the LXC, so Flyway runs against the real database
# and the schema persists in the database volume.
#
# This installer reproduces upstream's docker-compose.yml topology with
# these documented adaptations:
#   1. Both base images are pinned by tag AND digest (eclipse-temurin
#      25-jdk and mariadb 10.11.16, resolved live from Docker Hub on
#      2026-12-16). The app image is upstream's Dockerfile base; the
#      Maven build itself runs at container start from the pinned
#      steve-3.15.0 source tarball (sha256 verified before extraction).
#   2. Upstream's Dockerfile CMD waits for MariaDB with a downloaded
#      dockerize binary and rebuilds on every start. Here Compose gates
#      the app on the MariaDB healthcheck, and the entrypoint caches the
#      built WAR in /opt/steve/app/target keyed by STEVE_VERSION plus
#      the sha256 of application-docker.properties, so ordinary restarts
#      do not rebuild while a version or config change does.
#   3. Upstream publishes MariaDB's 3306 port on all interfaces and
#      leaves changeme/1234 credentials in application-docker.properties.
#      This installer publishes no 3306 port at all (the database is
#      reachable only on the Compose network), generates a random
#      database password and web admin password per install into
#      /opt/steve/.env (mode 0600) before the first build, and writes
#      the web credentials to /root/steve-credentials.txt (mode 0600,
#      never printed). Existing secrets are preserved verbatim.
#   4. The published port defaults to 0.0.0.0:18150 (the assigned
#      wave54 port; upstream's Docker default is 8180) mapped to the
#      container's 8180. Charge points on the LAN must reach it, so it
#      is not loopback-only by default; set VAR_STEVE_HOST=127.0.0.1
#      before creating the container to bind loopback behind a local
#      reverse proxy, or a specific LAN IPv4. The service speaks plain
#      HTTP: put a WebSocket-capable TLS reverse proxy in front before
#      exposing it beyond a trusted LAN.
#   5. State is the MariaDB named volume (steve_db-data), which holds
#      both the schema Flyway creates at build time and all transaction
#      history. The updater snapshots config/source and preserves the
#      volume; back it up before updates because a migrated database
#      cannot be assumed readable by an older release.
# Docker runs inside this unprivileged LXC (nesting/keyctl are enabled
# by ct/steve.sh); no host Docker socket is passed through.
STEVE_DIR="/opt/steve"
STEVE_APP_DIR="${STEVE_DIR}/app"
STEVE_ENV_FILE="${STEVE_DIR}/.env"
STEVE_COMPOSE_FILE="${STEVE_DIR}/docker-compose.yml"
STEVE_ENTRYPOINT_FILE="${STEVE_DIR}/steve-entrypoint.sh"
STEVE_CREDS_FILE="/root/steve-credentials.txt"

# Pinned upstream source release and base images (re-resolved live
# 2026-12-16 from GitHub/Docker Hub). The source tarball sha256 is the
# exact steve-3.15.0 archive downloaded from GitHub.
STEVE_VERSION="3.15.0"
STEVE_TARBALL_SHA256="40b8f20c2d2f3b42e81ee8b8202b6f1faa705f43799f24ef607ea9c743b82fed"
STEVE_APP_IMAGE="eclipse-temurin:25-jdk@sha256:a3004be8af9de358fb952d3535a3c3475d16d32430b9dff29f91a6fb8f9c8677"
STEVE_DB_IMAGE="mariadb:10.11.16@sha256:8a99982dced50264560fd8ada91aa34c276636bc02713f01f252c540930f9915"
STEVE_CONTAINER_PORT="8180"
STEVE_DEFAULT_HOST="0.0.0.0"
STEVE_DEFAULT_PORT="18150"
STEVE_SECRET_RE='^[0-9a-f]{64}$'
STEVE_CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# --- Validation helpers -----------------------------------------------------
steve_is_ipv4() {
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

steve_validate_host() {
  local name="$1" host="$2"
  if ! steve_is_ipv4 "${host}"; then
    echo "ERROR: Invalid ${name} value: ${host} (expected an IPv4 bind such as 0.0.0.0, 127.0.0.1 or a LAN address)" >&2
    return 1
  fi
}

steve_validate_port() {
  local name="$1" port="$2"
  case "${port}" in
  '' | *[!0-9]*)
    echo "ERROR: Invalid ${name} value: ${port}" >&2
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#${port} < 1 || 10#${port} > 65535)); then
    echo "ERROR: ${name} out of range (1-65535): ${port}" >&2
    return 1
  fi
  return 0
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
steve_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "${STEVE_ENV_FILE}" 2>/dev/null | tail -n 1
}

steve_publish_host() {
  local published
  published="$(steve_env_value STEVE_PUBLISH)"
  printf '%s' "${published%%:*}"
}

steve_publish_port() {
  local published
  published="$(steve_env_value STEVE_PUBLISH)"
  printf '%s' "${published##*:}"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
steve_probe_host() {
  local host="$1"
  case "${host}" in
  0.0.0.0 | 127.* | localhost)
    printf '%s' "127.0.0.1"
    ;;
  *)
    printf '%s' "${host}"
    ;;
  esac
}

# Rewrite application-docker.properties before the Maven build: the
# properties-maven-plugin reads it for the JDBC URL/credentials that
# Flyway and jOOQ use, and Maven filters it into the WAR for runtime.
# The database host is the Compose service name "db"; the database
# stays on the internal Compose network. Credentials are the generated
# values from the mode-0600 env file, never upstream's changeme/1234.
steve_patch_properties() {
  local app_dir="$1" db_password="$2" admin_password="$3" key properties tmp
  properties="${app_dir}/src/main/resources/application-docker.properties"
  if [[ ! -s "${properties}" ]]; then
    echo "ERROR: ${properties} is missing from the SteVe source tree" >&2
    return 1
  fi
  for key in 'db.ip' 'db.port' 'db.schema' 'db.user' 'db.password' 'auth.user' 'auth.password' 'server.host' 'http.port'; do
    if ! grep -qE "^${key}[[:space:]]*=" "${properties}"; then
      echo "ERROR: expected property '${key}' is missing from ${properties}; refusing to build with upstream defaults" >&2
      return 1
    fi
  done
  tmp="$(mktemp "${properties}.XXXXXX")" || return 1
  if ! sed -e 's|^db\.ip *=.*|db.ip = db|' \
    -e 's|^db\.port *=.*|db.port = 3306|' \
    -e 's|^db\.schema *=.*|db.schema = stevedb|' \
    -e 's|^db\.user *=.*|db.user = steve|' \
    -e "s|^db\.password *=.*|db.password = ${db_password}|" \
    -e 's|^auth\.user *=.*|auth.user = admin|' \
    -e "s|^auth\.password *=.*|auth.password = ${admin_password}|" \
    -e 's|^server\.host *=.*|server.host = 0.0.0.0|' \
    -e 's|^http\.port *=.*|http.port = 8180|' \
    "${properties}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${properties}"
}

# Bounded probe: SteVe answers HTTP 200 on the manager sign-in page
# after first boot and after each upgrade. The Maven build and Flyway
# migrations run inside the app container before Jetty listens, and a
# cold build downloads Maven dependencies from Central/JitPack, so the
# window is generous (1200 seconds).
steve_wait_for_health() {
  local host port probe_host probe_url deadline code
  host="$(steve_publish_host)"
  port="$(steve_publish_port)"
  probe_host="$(steve_probe_host "${host}")"
  probe_url="http://${probe_host}:${port}/steve/manager/signin"
  deadline=$((SECONDS + 1200))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    if [[ "${code}" == "200" ]]; then
      return 0
    fi
    sleep 10
  done
  return 1
}

# --- Validate install inputs -------------------------------------------------
STEVE_REQUESTED_VERSION="${VAR_STEVE_VERSION:-}"
if [[ -n "${STEVE_REQUESTED_VERSION}" && "${STEVE_REQUESTED_VERSION}" != "latest" ]]; then
  if [[ ! "${STEVE_REQUESTED_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid VAR_STEVE_VERSION: ${VAR_STEVE_VERSION} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "VAR_STEVE_VERSION=${VAR_STEVE_VERSION} is honoured by /usr/bin/update after install; this install deploys the recorded pinned source (or the version already recorded in ${STEVE_ENV_FILE}), then run update to move to ${STEVE_REQUESTED_VERSION}"
fi

STEVE_HOST="${VAR_STEVE_HOST:-${STEVE_DEFAULT_HOST}}"
STEVE_PORT="${VAR_STEVE_PORT:-${STEVE_DEFAULT_PORT}}"
if ! steve_validate_host VAR_STEVE_HOST "${STEVE_HOST}"; then
  exit 1
fi
if ! steve_validate_port VAR_STEVE_PORT "${STEVE_PORT}"; then
  exit 1
fi
STEVE_REQUESTED_PUBLISH="${STEVE_HOST}:${STEVE_PORT}"

# --- Operating system dependencies and Docker ------------------------------
msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  tar
msg_ok "Installed Dependencies"

setup_docker

msg_info "Installing SteVe configuration"

# Create the root-only state directory. The source tree carries the
# generated database/admin credentials in application-docker.properties
# (mode 0600), so keep the whole directory private to root.
install -d -m 0700 "${STEVE_DIR}" "${STEVE_DIR}/backups"

# --- Per-service env file (secrets, mode 0600, preserved on reinstall) -----
# Upstream's defaults are changeme (database) and admin/1234 (web).
# Generate both once with openssl rand -hex 32 and never regenerate over
# an existing env file: a new database password breaks the existing
# MariaDB user/volume, and a new admin password invalidates the
# operator's saved login. Existing env files are validated and kept
# verbatim.
if [[ -e "${STEVE_ENV_FILE}" ]]; then
  existing_db_password="$(steve_env_value STEVE_DB_PASSWORD)"
  existing_admin_password="$(steve_env_value STEVE_ADMIN_PASSWORD)"
  existing_version="$(steve_env_value STEVE_VERSION)"
  existing_tarball_sha="$(steve_env_value STEVE_TARBALL_SHA256)"
  existing_publish="$(steve_env_value STEVE_PUBLISH)"
  if [[ ! "${existing_db_password}" =~ ${STEVE_SECRET_RE} ||
    ! "${existing_admin_password}" =~ ${STEVE_SECRET_RE} ||
    ! "${existing_tarball_sha}" =~ ^[0-9a-f]{64}$ ||
    ! "${existing_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Existing ${STEVE_ENV_FILE} is missing generated secrets or version pins in the shape this installer manages; refusing to overwrite or regenerate it. Repair it or remove it to re-seed."
    unset existing_db_password existing_admin_password existing_tarball_sha
    exit 1
  fi
  existing_publish_host="${existing_publish%%:*}"
  existing_publish_port="${existing_publish##*:}"
  if ! steve_validate_host STEVE_PUBLISH "${existing_publish_host}" ||
    ! steve_validate_port STEVE_PUBLISH "${existing_publish_port}"; then
    unset existing_db_password existing_admin_password existing_tarball_sha existing_publish_host existing_publish_port
    exit 1
  fi
  INSTALL_STEVE_VERSION="${existing_version}"
  INSTALL_TARBALL_SHA256="${existing_tarball_sha}"
  unset existing_db_password existing_admin_password existing_tarball_sha existing_publish_host existing_publish_port
  msg_info "Existing ${STEVE_ENV_FILE} preserved; secrets and version pins not regenerated"
else
  steve_db_password="$(openssl rand -hex 32)"
  steve_admin_password="$(openssl rand -hex 32)"
  if [[ ! "${steve_db_password}" =~ ${STEVE_SECRET_RE} || ! "${steve_admin_password}" =~ ${STEVE_SECRET_RE} ]]; then
    msg_error "Failed to generate SteVe secrets"
    exit 1
  fi
  (
    umask 077
    cat <<EOF >"${STEVE_ENV_FILE}"
# SteVe runtime configuration (generated per install; mode 0600).
# Secrets below are required at build time (Flyway/jOOQ) and at runtime;
# keep this file and the steve_db-data volume together in backups.
STEVE_VERSION=${STEVE_VERSION}
STEVE_TARBALL_SHA256=${STEVE_TARBALL_SHA256}
STEVE_DB_PASSWORD=${steve_db_password}
STEVE_ADMIN_PASSWORD=${steve_admin_password}
STEVE_PUBLISH=${STEVE_REQUESTED_PUBLISH}
EOF
  )
  chmod 0600 "${STEVE_ENV_FILE}"
  INSTALL_STEVE_VERSION="${STEVE_VERSION}"
  INSTALL_TARBALL_SHA256="${STEVE_TARBALL_SHA256}"
  unset steve_db_password steve_admin_password
  msg_ok "Generated database and admin secrets into ${STEVE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 0600 "${STEVE_ENV_FILE}"

steve_db_password="$(steve_env_value STEVE_DB_PASSWORD)"
steve_admin_password="$(steve_env_value STEVE_ADMIN_PASSWORD)"
if [[ ! "${steve_db_password}" =~ ${STEVE_SECRET_RE} || ! "${steve_admin_password}" =~ ${STEVE_SECRET_RE} ]]; then
  msg_error "Could not read valid generated secrets from ${STEVE_ENV_FILE}; refusing to continue"
  unset steve_db_password steve_admin_password
  exit 1
fi

# --- First-admin credentials file (mode 0600, never printed) ---------------
if [[ ! -e "${STEVE_CREDS_FILE}" ]]; then
  (
    umask 077
    cat <<EOF >"${STEVE_CREDS_FILE}"
SteVe - web manager credentials (generated)
============================================
Web UI path: /steve/manager (sign in with the username below)
Username: admin
Generated password: ${steve_admin_password}

OCPP endpoints served on the same host and port:
  SOAP:             /steve/services/CentralSystemService
  WebSocket/JSON:   /steve/websocket/CentralSystemService

Register each charge point under Data Management > Charge Points
before pointing it at SteVe. This password is also stored in
${STEVE_DIR}/.env (mode 0600); keep both files out of version
control and back them up. Change the password by editing
auth.password in ${STEVE_APP_DIR}/src/main/resources/application-docker.properties
(or updating STEVE_ADMIN_PASSWORD and rebuilding) and restarting
the service: the app entrypoint rebuilds on that edit.
EOF
  )
  chmod 0600 "${STEVE_CREDS_FILE}"
fi
chmod 0600 "${STEVE_CREDS_FILE}"
msg_ok "Prepared admin credentials at ${STEVE_CREDS_FILE} (mode 0600, root only)"

# --- Pinned source tree ------------------------------------------------------
msg_info "Downloading SteVe ${INSTALL_STEVE_VERSION} source (pinned sha256)"
install_tmp="$(mktemp -d "${STEVE_DIR}/.steve-src.XXXXXX")"
steve_tarball_url="https://github.com/steve-community/steve/archive/refs/tags/steve-${INSTALL_STEVE_VERSION}.tar.gz"
if ! curl -fsSL "${STEVE_CURL_HTTPS_OPTS[@]}" -o "${install_tmp}/steve.tar.gz" "${steve_tarball_url}"; then
  rm -rf "${install_tmp}"
  unset steve_db_password steve_admin_password
  msg_error "Failed to download ${steve_tarball_url}"
  exit 1
fi
steve_actual_sha="$(sha256sum "${install_tmp}/steve.tar.gz" | awk '{print $1}')"
if [[ "${steve_actual_sha}" != "${INSTALL_TARBALL_SHA256}" ]]; then
  rm -rf "${install_tmp}"
  unset steve_db_password steve_admin_password
  msg_error "SteVe source tarball sha256 mismatch: got ${steve_actual_sha}, expected ${INSTALL_TARBALL_SHA256}; refusing to build"
  exit 1
fi
if ! tar -xzf "${install_tmp}/steve.tar.gz" -C "${install_tmp}"; then
  rm -rf "${install_tmp}"
  unset steve_db_password steve_admin_password
  msg_error "Failed to extract SteVe ${INSTALL_STEVE_VERSION} source tarball"
  exit 1
fi
steve_source_dir="$(find "${install_tmp}" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
if [[ -z "${steve_source_dir}" || ! -f "${steve_source_dir}/pom.xml" || ! -f "${steve_source_dir}/mvnw" ]]; then
  rm -rf "${install_tmp}"
  unset steve_db_password steve_admin_password
  msg_error "Extracted SteVe source tree is missing pom.xml or mvnw"
  exit 1
fi
rm -rf "${STEVE_APP_DIR}"
mv "${steve_source_dir}" "${STEVE_APP_DIR}"
rm -rf "${install_tmp}"
chmod +x "${STEVE_APP_DIR}/mvnw"
if ! steve_patch_properties "${STEVE_APP_DIR}" "${steve_db_password}" "${steve_admin_password}"; then
  unset steve_db_password steve_admin_password
  msg_error "Failed to apply generated credentials and Compose database host to application-docker.properties"
  exit 1
fi
unset steve_db_password steve_admin_password
msg_ok "Installed SteVe ${INSTALL_STEVE_VERSION} source tree with generated credentials"

# --- App entrypoint (builds WAR against the live DB, then runs) -------------
cat <<'PEOF' >"${STEVE_ENTRYPOINT_FILE}"
#!/usr/bin/env bash
set -euo pipefail

cd /code
version="${STEVE_VERSION:-unknown}"
properties="src/main/resources/application-docker.properties"
if [[ ! -f "${properties}" ]]; then
  echo "steve-entrypoint: missing ${properties}; refusing to start" >&2
  exit 1
fi

# Build id covers the released source version and the patched config.
# A version swap (fresh source tree without target/) or an operator
# edit of application-docker.properties triggers a Maven rebuild; an
# ordinary container restart reuses the built target/steve.war.
build_id="${version}:$(sha256sum "${properties}" | awk '{print $1}')"
marker="target/.steve-build-id"
if [[ ! -f target/steve.war || ! -f "${marker}" || "$(cat "${marker}")" != "${build_id}" ]]; then
  echo "steve-entrypoint: building SteVe ${version} with Flyway migrations and jOOQ codegen against the configured MariaDB"
  /bin/sh ./mvnw -B -Dmaven.javadoc.skip=true clean package -Pdocker,mariadb
  mkdir -p target
  printf '%s\n' "${build_id}" >"${marker}"
fi

exec java -XX:MaxRAMPercentage=85 -jar target/steve.war
PEOF
chmod 0755 "${STEVE_ENTRYPOINT_FILE}"

# --- Compose stack ----------------------------------------------------------
cat <<'CEOF' >"${STEVE_COMPOSE_FILE}"
# SteVe + MariaDB Docker Compose stack adapted from upstream
# steve-community/steve docker-compose.yml (pinned 3.15.0).
# Adaptations are documented in install/steve-install.sh:
#   - base images pinned by tag and digest;
#   - MariaDB publishes no host port (internal Compose network only);
#   - generated secrets come from /opt/steve/.env (mode 0600);
#   - the app entrypoint builds the WAR from the mounted source tree
#     against the live database and then runs it;
#   - only the web/OCPP port is published (host 18150 -> container 8180).
services:
  db:
    image: mariadb:10.11.16@sha256:8a99982dced50264560fd8ada91aa34c276636bc02713f01f252c540930f9915
    restart: unless-stopped
    command: ["--default-time-zone=+00:00"]
    environment:
      MYSQL_RANDOM_ROOT_PASSWORD: "yes"
      MYSQL_DATABASE: "stevedb"
      MYSQL_USER: "steve"
      MYSQL_PASSWORD: "${STEVE_DB_PASSWORD:?is required. Set it in /opt/steve/.env}"
      TZ: "+00:00"
    volumes:
      - db-data:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 10s
      timeout: 5s
      retries: 12
      start_period: 30s
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

  app:
    image: eclipse-temurin:25-jdk@sha256:a3004be8af9de358fb952d3535a3c3475d16d32430b9dff29f91a6fb8f9c8677
    restart: unless-stopped
    working_dir: /code
    entrypoint: ["/usr/local/bin/steve-entrypoint.sh"]
    depends_on:
      db:
        condition: service_healthy
    environment:
      STEVE_VERSION: "${STEVE_VERSION:?is required. Set it in /opt/steve/.env}"
    volumes:
      - ./app:/code
      - ./steve-entrypoint.sh:/usr/local/bin/steve-entrypoint.sh:ro
      - maven-repo:/root/.m2
    ports:
      - "${STEVE_PUBLISH:-0.0.0.0:18150}:8180"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  db-data:
  maven-repo:
CEOF
chmod 0644 "${STEVE_COMPOSE_FILE}"

for _image in "${STEVE_APP_IMAGE}" "${STEVE_DB_IMAGE}"; do
  if [[ ! "${_image}" =~ @sha256:[0-9a-f]{64}$ ]]; then
    msg_error "Invalid pinned image reference: ${_image}"
    exit 1
  fi
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${STEVE_COMPOSE_FILE}" | grep -vE '@sha256:[0-9a-f]{64}$' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
msg_info "Creating SteVe Updater"
cat <<'SUPDATE' >/usr/local/bin/steve-update
#!/usr/bin/env bash
# Usage: steve-update [latest | X.Y.Z]
set -euo pipefail

STEVE_DIR="/opt/steve"
APP_DIR="${STEVE_DIR}/app"
PREVIOUS_APP_DIR="${STEVE_DIR}/app.previous"
COMPOSE_FILE="${STEVE_DIR}/docker-compose.yml"
ENV_FILE="${STEVE_DIR}/.env"
ENTRYPOINT_FILE="${STEVE_DIR}/steve-entrypoint.sh"
STEVE_REPO="steve-community/steve"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)
HEX64_RE='^[0-9a-f]{64}$'
SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'

stage_dir=""
backup_dir=""
recovery_needed=0

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# Serialize concurrent updater invocations before any file rewrite: two
# runs would otherwise race on the same files and install one release
# while recording another. The lock file is intentionally never unlinked.
exec 9>"/var/lock/steve-update.lock"
if ! flock -n 9; then
  die "another steve-update is already running"
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" && -f "${ENTRYPOINT_FILE}" ]] ||
  die "no SteVe installation found at ${STEVE_DIR}"

compose() {
  docker compose -p steve --project-directory "${STEVE_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first KEY=value line of the pin file, value unquoted.
env_get() {
  local key="$1" line
  line="$(grep -E "^[[:space:]]*${key}=" "${ENV_FILE}" | head -n 1)" || line=""
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (validated version, sha256 digest, or generated lowercase hex), so
# the sed below cannot break out of the value.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

is_ipv4() {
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

# Patch the new source tree's application-docker.properties the same
# way the installer patches the initial tree. Fails closed if any
# expected property line is missing instead of silently leaving
# upstream's changeme/1234 defaults in the WAR.
patch_properties() {
  local app_dir="$1" db_password="$2" admin_password="$3" key properties tmp
  properties="${app_dir}/src/main/resources/application-docker.properties"
  if [[ ! -s "${properties}" ]]; then
    echo "ERROR: ${properties} is missing from the SteVe source tree" >&2
    return 1
  fi
  for key in 'db.ip' 'db.port' 'db.schema' 'db.user' 'db.password' 'auth.user' 'auth.password' 'server.host' 'http.port'; do
    if ! grep -qE "^${key}[[:space:]]*=" "${properties}"; then
      echo "ERROR: expected property '${key}' is missing from ${properties}; refusing to build with upstream defaults" >&2
      return 1
    fi
  done
  tmp="$(mktemp "${properties}.XXXXXX")" || return 1
  if ! sed -e 's|^db\.ip *=.*|db.ip = db|' \
    -e 's|^db\.port *=.*|db.port = 3306|' \
    -e 's|^db\.schema *=.*|db.schema = stevedb|' \
    -e 's|^db\.user *=.*|db.user = steve|' \
    -e "s|^db\.password *=.*|db.password = ${db_password}|" \
    -e 's|^auth\.user *=.*|auth.user = admin|' \
    -e "s|^auth\.password *=.*|auth.password = ${admin_password}|" \
    -e 's|^server\.host *=.*|server.host = 0.0.0.0|' \
    -e 's|^http\.port *=.*|http.port = 8180|' \
    "${properties}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${properties}"
}

# Read STEVE_PUBLISH from .env and split/validate it. Sets PUBLISH_HOST
# and PUBLISH_PORT; the probe host maps wildcard/loopback binds to
# 127.0.0.1 and a LAN bind to itself.
PUBLISH_HOST=""
PUBLISH_PORT=""
PUBLISH_PROBE_HOST=""
load_publish() {
  local published split_host split_port
  published="$(env_get STEVE_PUBLISH)"
  split_host="${published%%:*}"
  split_port="${published##*:}"
  is_ipv4 "${split_host}" || die "invalid STEVE_PUBLISH host in ${ENV_FILE}: ${split_host}"
  [[ "${split_port}" =~ ^[0-9]+$ ]] && ((10#${split_port} >= 1 && 10#${split_port} <= 65535)) ||
    die "invalid STEVE_PUBLISH port in ${ENV_FILE}: ${split_port}"
  PUBLISH_HOST="${split_host}"
  PUBLISH_PORT="${split_port}"
  case "${split_host}" in
  0.0.0.0 | 127.* | localhost)
    PUBLISH_PROBE_HOST="127.0.0.1"
    ;;
  *)
    PUBLISH_PROBE_HOST="${split_host}"
    ;;
  esac
}

# Bounded probe: the manager sign-in page must answer HTTP 200. A cold
# build of a new source tree runs Maven (Central/JitPack downloads) and
# Flyway migrations before Jetty listens.
wait_for_health() {
  local deadline=$((SECONDS + 1200)) code
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "http://${PUBLISH_PROBE_HOST}:${PUBLISH_PORT}/steve/manager/signin" 2>/dev/null || true)"
    if [[ "${code}" == "200" ]]; then
      return 0
    fi
    sleep 10
  done
  return 1
}

cleanup_stage() {
  if [[ -n "${stage_dir}" && -d "${stage_dir}" ]]; then
    rm -rf "${stage_dir}"
  fi
}

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling SteVe source and pins back to ${previous_version}" >&2
  env_set STEVE_VERSION "${previous_version}" || true
  env_set STEVE_TARBALL_SHA256 "${previous_tarball_sha}" || true
  if [[ -d "${PREVIOUS_APP_DIR}" ]]; then
    if [[ -d "${APP_DIR}" ]]; then
      rm -rf "${APP_DIR}.failed" >/dev/null 2>&1 || true
      mv "${APP_DIR}" "${APP_DIR}.failed" 2>/dev/null || true
    fi
    mv "${PREVIOUS_APP_DIR}" "${APP_DIR}" 2>/dev/null || true
  fi
  if [[ "${recovery_needed}" == "1" ]]; then
    compose up -d >/dev/null 2>&1 || true
    systemctl restart steve >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only; source swap retained as app.failed if present) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The steve_db-data volume was preserved and never removed. The new release may have run Flyway migrations against the database before failing: if so, the restored ${previous_version} cannot be assumed to read it - restore the volume from your own pre-update backup before relying on the rollback." >&2
  cleanup_stage
}

trap 'rc=$?; if [[ $rc -ne 0 ]]; then if [[ "${recovery_needed}" == "1" ]]; then rollback "update failed (exit ${rc})"; else cleanup_stage; fi; fi' EXIT

previous_version="$(env_get STEVE_VERSION)"
previous_tarball_sha="$(env_get STEVE_TARBALL_SHA256)"
db_password="$(env_get STEVE_DB_PASSWORD)"
admin_password="$(env_get STEVE_ADMIN_PASSWORD)"
[[ "${previous_version}" =~ ${SEMVER_RE} ]] ||
  die "cannot read a valid installed SteVe version from ${ENV_FILE}; refusing to update blind"
for _digest in "${previous_tarball_sha}" "${db_password}" "${admin_password}"; do
  [[ "${_digest}" =~ ${HEX64_RE} ]] ||
    die "cannot read a valid installed sha256/secret from ${ENV_FILE}; refusing to update blind"
done
load_publish

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL "${CURL_OPTS[@]}" "https://api.github.com/repos/${STEVE_REPO}/releases/latest" | jq -r '.tag_name // empty')" || tag=""
  [[ "${tag}" =~ ^steve-[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    die "could not resolve a steve-X.Y.Z tag from the GitHub latest release endpoint (got '${tag:-empty}'); refusing to update"
  version="${tag#steve-}"
fi
[[ "${version}" =~ ${SEMVER_RE} ]] ||
  die "invalid SteVe version '${requested}' (expected latest or X.Y.Z); refusing to update"

if [[ "${version}" == "${previous_version}" ]]; then
  if systemctl is-active --quiet steve 2>/dev/null; then
    if ! wait_for_health; then
      echo "SteVe ${version} is installed but the sign-in page is not answering; restarting once"
      systemctl restart steve || die "restarting the steve service failed; see journalctl -u steve"
      wait_for_health || die "SteVe ${version} did not become ready after restart; see journalctl -u steve"
    fi
    echo "SteVe ${version} is already installed and ready"
  else
    echo "SteVe ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the installed one: a new release may
# migrate the MariaDB schema in place, after which the older release
# cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  die "resolved SteVe ${version} is older than installed ${previous_version}; refusing to downgrade"
fi

echo "Updating SteVe ${previous_version} -> ${version}"

# Pull the pinned base images before stopping anything: a slow or
# failed pull leaves the current release serving untouched.
if ! compose pull; then
  die "pulling the pinned SteVe base images failed; leaving ${previous_version} unchanged"
fi

# Download, extract and patch the new source tree into staging before
# touching the running stack. The source tarball has no upstream
# release asset/checksum file, so its sha256 is recorded in .env after
# download; the initial install pin remains the shipped 3.15.0 digest.
stage_dir="$(mktemp -d "${STEVE_DIR}/.update.XXXXXX")" || die "cannot create update staging directory"
tarball="${stage_dir}/steve.tar.gz"
tarball_url="https://github.com/steve-community/steve/archive/refs/tags/steve-${version}.tar.gz"
if ! curl -fsSL "${CURL_OPTS[@]}" -o "${tarball}" "${tarball_url}"; then
  die "failed to download ${tarball_url}; leaving ${previous_version} unchanged"
fi
new_sha="$(sha256sum "${tarball}" | awk '{print $1}')"
[[ "${new_sha}" =~ ${HEX64_RE} ]] || die "could not compute sha256 for SteVe ${version} source tarball"
mkdir -p "${stage_dir}/extract"
if ! tar -xzf "${tarball}" -C "${stage_dir}/extract"; then
  die "failed to extract SteVe ${version} source tarball; leaving ${previous_version} unchanged"
fi
new_app="$(find "${stage_dir}/extract" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
if [[ -z "${new_app}" || ! -f "${new_app}/pom.xml" || ! -f "${new_app}/mvnw" ]]; then
  die "extracted SteVe ${version} source tree is missing pom.xml or mvnw; leaving ${previous_version} unchanged"
fi
patch_properties "${new_app}" "${db_password}" "${admin_password}" ||
  die "failed to apply stored database/admin credentials to SteVe ${version} application-docker.properties"
chmod +x "${new_app}/mvnw"

backup_dir="${STEVE_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
recovery_needed=1
systemctl stop steve
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
cp -a "${ENTRYPOINT_FILE}" "${backup_dir}/steve-entrypoint.sh"
echo "Pre-update config snapshot: ${backup_dir} (steve_db-data volume preserved, not copied)"

# Swap the source tree, keeping the previous one for rollback/manual
# recovery. Moving the built target with it lets the rollback restart
# the previous WAR without rebuilding when the database is compatible.
rm -rf "${PREVIOUS_APP_DIR}"
if [[ -d "${APP_DIR}" ]]; then
  mv "${APP_DIR}" "${PREVIOUS_APP_DIR}"
fi
mv "${new_app}" "${APP_DIR}"
rm -rf "${stage_dir}"
stage_dir=""

env_set STEVE_VERSION "${version}" || die "failed to pin STEVE_VERSION in ${ENV_FILE}"
env_set STEVE_TARBALL_SHA256 "${new_sha}" || die "failed to pin STEVE_TARBALL_SHA256 in ${ENV_FILE}"

systemctl restart steve || die "restarting the steve service on ${version} failed; see journalctl -u steve"
wait_for_health || die "SteVe ${version} did not become ready on port ${PUBLISH_PORT}; see journalctl -u steve and docker compose -p steve --project-directory ${STEVE_DIR} logs"

rm -rf "${APP_DIR}.failed" >/dev/null 2>&1 || true
trap - EXIT
echo "Updated SteVe to ${version}"
SUPDATE
chmod +x /usr/local/bin/steve-update
msg_ok "Created SteVe Updater"

# --- Systemd service --------------------------------------------------------
msg_info "Creating Systemd Service"
cat >/etc/systemd/system/steve.service <<'EOF'
[Unit]
Description=SteVe OCPP charge point management system (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/steve
ExecStart=/usr/bin/docker compose -p steve --project-directory /opt/steve -f /opt/steve/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p steve --project-directory /opt/steve -f /opt/steve/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling SteVe base images (eclipse-temurin 25-jdk and mariadb 10.11.16, digest-pinned)"
$STD docker compose -p steve --project-directory "${STEVE_DIR}" -f "${STEVE_COMPOSE_FILE}" pull
msg_ok "Pulled SteVe base images"

msg_info "Starting SteVe Service"
$STD systemctl enable --now steve
msg_ok "Started SteVe Service"

# The systemd unit is oneshot (compose up -d), so enable --now only
# creates the containers. Wait (bounded) until the sign-in page answers
# before claiming success; the first start builds the WAR with Maven
# against MariaDB (Flyway migrations + jOOQ codegen) and can take
# several minutes on a cold dependency cache.
msg_info "Waiting for SteVe sign-in page on port $(steve_publish_port)"
if ! steve_wait_for_health; then
  msg_error "SteVe did not become ready (check: journalctl -u steve -n 50; docker compose -p steve --project-directory ${STEVE_DIR} logs app db)"
  exit 1
fi
msg_ok "SteVe is ready"

steve_container_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
if [[ -z "${steve_container_ip}" ]]; then
  steve_container_ip="<container-ip>"
fi
steve_display_port="$(steve_publish_port)"
msg_info "Next step: sign in as admin at ${steve_container_ip}:${steve_display_port}/steve/manager with the generated password in ${STEVE_CREDS_FILE} (mode 0600, root only, never printed). Register each charge point under Data Management > Charge Points first, then point it at /steve/services/CentralSystemService (SOAP) or /steve/websocket/CentralSystemService (WebSocket/JSON) on the same host and port."
msg_warn "Plain HTTP on port ${steve_display_port}: SteVe serves the web UI and OCPP endpoints without TLS here. Put a WebSocket-capable TLS reverse proxy in front before exposing it to untrusted networks, or set VAR_STEVE_HOST=127.0.0.1 before creating the container to keep it loopback-only behind a proxy on this host."
msg_info "Config and secrets: ${STEVE_ENV_FILE} (mode 0600) and ${STEVE_CREDS_FILE} (mode 0600). MariaDB is internal only (no 3306 publish) and its data lives in the steve_db-data Docker volume, which holds the schema Flyway created during the build and all transaction history. Updates via /usr/bin/update rewrite nothing in the env file except the version/sha pins and keep the old source as /opt/steve/app.previous for manual recovery; back up the env file, credentials file and volume together before updating. Licence: GPL-3.0."

motd_ssh
customize
cleanup_lxc
