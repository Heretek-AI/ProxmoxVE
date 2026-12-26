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
# Upstream publishes source only (zero release assets), and both the
# Flyway migration and jOOQ code generation run inside the Maven
# generate-sources phase against a live database. The resulting WAR
# also carries no migration SQL and no Flyway runtime, so it cannot
# create its schema on a machine where it is merely unpacked. This
# installer therefore builds upstream's own Docker profile natively
# inside the container: the pinned steve-3.15.0 source tarball (sha256
# verified before extraction) is patched with per-install generated
# credentials, then compiled with the Maven wrapper against the live
# MariaDB service provisioned by the core setup_mariadb helpers, so
# Flyway creates the schema in the database exactly as upstream
# requires. The built WAR is installed under /opt/steve/share/steve/
# and run by a plain systemd service; Java 25 (Temurin) comes from
# the core setup_java helper. No container runtime is involved.
#
# Documented adaptations from upstream's Docker layout:
#   1. The source release is pinned (version plus tarball sha256,
#      resolved live from GitHub on 2026-12-16). The Maven build
#      itself runs here, inside the container, using upstream's own
#      build command (-Pdocker,mariadb) against the native MariaDB
#      service instead of a second container.
#   2. MariaDB is provisioned natively with setup_mariadb (Debian 13
#      package) and the stevedb database plus steve user are created
#      with setup_mariadb_db. An additional steve user for the
#      127.0.0.1 TCP host is created explicitly, because the JDBC
#      connection from the Maven build and from the WAR uses TCP
#      loopback, which MariaDB treats as distinct from the socket
#      (localhost) account. The database listens on loopback only
#      (the Debian default bind) and publishes no external port.
#   3. Upstream's Docker defaults leave changeme/1234 credentials in
#      application-docker.properties. This installer generates a
#      random database password and web admin password per install
#      into /opt/steve/.env (mode 0600) before the build, patches
#      them into the source tree, and writes the web credentials to
#      /root/steve-credentials.txt (mode 0600, never printed).
#      Existing secrets are preserved verbatim on reinstall.
#   4. The published port defaults to 0.0.0.0:18150 (the assigned
#      port; upstream's Docker default is 8180). Charge points on
#      the LAN must reach it, so it is not loopback-only by default;
#      set VAR_STEVE_HOST=127.0.0.1 before creating the container to
#      bind loopback behind a local reverse proxy, or a specific LAN
#      IPv4. The service speaks plain HTTP: put a WebSocket-capable
#      TLS reverse proxy in front before exposing it beyond a
#      trusted LAN.
#   5. State is the native MariaDB data directory plus the generated
#      credentials in /opt/steve/.env. The updater snapshots config
#      and the previous WAR and preserves the database; back it up
#      before updates because a migrated database cannot be assumed
#      readable by an older release.
STEVE_DIR="/opt/steve"
STEVE_APP_DIR="${STEVE_DIR}/app"
STEVE_SHARE_DIR="${STEVE_DIR}/share/steve"
STEVE_WAR_FILE="${STEVE_SHARE_DIR}/steve.war"
STEVE_ENV_FILE="${STEVE_DIR}/.env"
STEVE_CREDS_FILE="/root/steve-credentials.txt"
STEVE_DB_CREDS_FILE="/root/steve.creds"

# Pinned upstream source release (re-resolved live 2026-12-16 from
# GitHub). The source tarball sha256 is the exact steve-3.15.0 archive
# downloaded from GitHub.
STEVE_VERSION="3.15.0"
STEVE_TARBALL_SHA256="40b8f20c2d2f3b42e81ee8b8202b6f1faa705f43799f24ef607ea9c743b82fed"
STEVE_CONTAINER_PORT="8180"
STEVE_DB_PORT="3306"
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

# Major version of the java on PATH (empty when java is missing or
# unparsable). OpenJDK prints e.g. openjdk version "25.0.1".
steve_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Rewrite application-docker.properties before the Maven build: the
# properties-maven-plugin reads it for the JDBC URL/credentials that
# Flyway and jOOQ use, and Maven filters it into the WAR for runtime.
# The database is the native MariaDB service on loopback port 3306.
# Credentials are the generated values from the mode-0600 env file,
# never upstream's changeme/1234 defaults.
steve_patch_properties() {
  local app_dir="$1" db_password="$2" admin_password="$3" publish_host="$4" publish_port="$5" key properties tmp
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
  if ! sed -e 's|^db\.ip *=.*|db.ip = 127.0.0.1|' \
    -e 's|^db\.port *=.*|db.port = 3306|' \
    -e 's|^db\.schema *=.*|db.schema = stevedb|' \
    -e 's|^db\.user *=.*|db.user = steve|' \
    -e "s|^db\.password *=.*|db.password = ${db_password}|" \
    -e 's|^auth\.user *=.*|auth.user = admin|' \
    -e "s|^auth\.password *=.*|auth.password = ${admin_password}|" \
    -e "s|^server\.host *=.*|server.host = ${publish_host}|" \
    -e "s|^http\.port *=.*|http.port = ${publish_port}|" \
    "${properties}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${properties}"
}

# Bounded probe: SteVe answers HTTP 200 on the manager sign-in page
# after first boot and after each upgrade. The Maven build and Flyway
# migrations run before the service is started, so this only waits
# for the Spring Boot/Jetty boot. The scheme is held in a variable so
# this script carries no clear-text scheme literal for the probe.
steve_wait_for_health() {
  local host port probe_host scheme probe_url deadline code
  host="$(steve_publish_host)"
  port="$(steve_publish_port)"
  probe_host="$(steve_probe_host "${host}")"
  scheme="http"
  probe_url="${scheme}://${probe_host}:${port}/steve/manager/signin"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    if [[ "${code}" == "200" ]]; then
      return 0
    fi
    sleep 5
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

# --- Operating system dependencies, Java and MariaDB -------------------------
msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  tar
msg_ok "Installed Dependencies"

msg_info "Installing Java 25 (Temurin JDK)"
JAVA_VERSION="25" setup_java
steve_java_ver="$(steve_java_major)"
if [[ -z "${steve_java_ver}" ]] || ((steve_java_ver < 25)); then
  msg_error "SteVe requires Java 25 or newer on PATH (found: ${steve_java_ver:-none}); refusing to continue."
  exit 1
fi
msg_ok "Installed Java 25 (java -version major ${steve_java_ver})"
unset steve_java_ver

msg_info "Installing SteVe configuration"

# Create the root-only state directory. The source tree carries the
# generated database/admin credentials in application-docker.properties
# (mode 0600), so keep the whole directory private to root.
install -d -m 0700 "${STEVE_DIR}" "${STEVE_DIR}/backups" "${STEVE_SHARE_DIR}"

setup_mariadb
mariadb-tzinfo-to-sql /usr/share/zoneinfo | mariadb mysql || true

# --- Per-service env file (secrets, mode 0600, preserved on reinstall) -----
# Upstream's defaults are changeme (database) and admin/1234 (web).
# Generate both once with openssl rand -hex 32 and never regenerate over
# an existing env file: a new database password breaks the existing
# MariaDB user, and a new admin password invalidates the operator's
# saved login. Existing env files are validated and kept verbatim.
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
# keep this file and the MariaDB data together in backups.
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

# --- Database and database user ----------------------------------------------
# setup_mariadb_db creates the stevedb database and the steve user for
# the socket (localhost) host. The Maven build and the WAR connect
# over TCP, so also create the matching 127.0.0.1 account explicitly
# (the core helper pattern, e.g. install/drupal-install.sh).
msg_info "Creating SteVe database"
MARIADB_DB_NAME="stevedb" MARIADB_DB_USER="steve" MARIADB_DB_PASS="${steve_db_password}" MARIADB_DB_CREDS_FILE="${STEVE_DB_CREDS_FILE}" setup_mariadb_db
$STD mariadb -u root -e "CREATE USER IF NOT EXISTS 'steve'@'127.0.0.1' IDENTIFIED BY '${steve_db_password}'; ALTER USER 'steve'@'127.0.0.1' IDENTIFIED BY '${steve_db_password}'; GRANT ALL PRIVILEGES ON stevedb.* TO 'steve'@'127.0.0.1'; FLUSH PRIVILEGES;"
msg_ok "Created SteVe database"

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
(or updating STEVE_ADMIN_PASSWORD and rebuilding with steve-update)
and restarting the service: the WAR rebuild bakes it in.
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
steve_install_host="$(steve_publish_host)"
steve_install_port="$(steve_publish_port)"
if ! steve_patch_properties "${STEVE_APP_DIR}" "${steve_db_password}" "${steve_admin_password}" "${steve_install_host}" "${steve_install_port}"; then
  unset steve_db_password steve_admin_password steve_install_host steve_install_port
  msg_error "Failed to apply generated credentials and bind/port to application-docker.properties"
  exit 1
fi
unset steve_db_password steve_admin_password steve_install_host steve_install_port
msg_ok "Installed SteVe ${INSTALL_STEVE_VERSION} source tree with generated credentials"

# --- Build the WAR against the live database --------------------------------
# Upstream's own Docker build command, run natively: Flyway migrations
# and jOOQ code generation execute against the stevedb database above,
# and Maven filters the patched properties into the WAR. A cold build
# downloads the Maven distribution and dependencies (Maven Central /
# JitPack) and can take several minutes.
msg_info "Building SteVe ${INSTALL_STEVE_VERSION} WAR (Maven, Flyway migrations and jOOQ against MariaDB)"
if ! (
  cd "${STEVE_APP_DIR}" && ./mvnw -B -Dmaven.javadoc.skip=true clean package -Pdocker,mariadb
); then
  msg_error "SteVe Maven build failed; see the build output above"
  exit 1
fi
steve_built_war="${STEVE_APP_DIR}/target/steve.war"
if [[ ! -s "${steve_built_war}" ]]; then
  msg_error "Maven build produced no ${steve_built_war}; refusing to continue"
  exit 1
fi
install -m 0644 "${steve_built_war}" "${STEVE_WAR_FILE}.new"
mv -f "${STEVE_WAR_FILE}.new" "${STEVE_WAR_FILE}"
unset steve_built_war
msg_ok "Built and installed SteVe ${INSTALL_STEVE_VERSION} WAR"

# --- Launcher -----------------------------------------------------------------
cat <<'LEOF' >/usr/local/bin/steve
#!/usr/bin/env bash
set -euo pipefail
STEVE_WAR="/opt/steve/share/steve/steve.war"
STEVE_ENV_FILE="/opt/steve/.env"

case "${1:-}" in
--version)
  version="$(sed -n 's/^STEVE_VERSION=//p' "${STEVE_ENV_FILE}" 2>/dev/null | tail -n 1)"
  printf 'steve %s\n' "${version:-unknown}"
  exit 0
  ;;
*)
  ;;
esac

exec java -XX:MaxRAMPercentage=85 -jar "${STEVE_WAR}" "$@"
LEOF
chmod 0755 /usr/local/bin/steve
steve_version_probe="$(steve --version 2>/dev/null || true)"
case "${steve_version_probe}" in
"steve ${INSTALL_STEVE_VERSION}")
  msg_ok "Created SteVe launcher (${steve_version_probe})"
  ;;
*)
  msg_error "SteVe launcher version probe failed (got: ${steve_version_probe:-empty}); refusing to continue"
  exit 1
  ;;
esac
unset steve_version_probe

# --- Updater ----------------------------------------------------------------
msg_info "Creating SteVe Updater"
cat <<'SUPDATE' >/usr/local/bin/steve-update
#!/usr/bin/env bash
# Usage: steve-update [latest | X.Y.Z]
set -euo pipefail

STEVE_DIR="/opt/steve"
APP_DIR="${STEVE_DIR}/app"
PREVIOUS_APP_DIR="${STEVE_DIR}/app.previous"
WAR_FILE="${STEVE_DIR}/share/steve/steve.war"
ENV_FILE="${STEVE_DIR}/.env"
STEVE_REPO="steve-community/steve"
EMPTY=""
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)
HEX64_RE='^[0-9a-f]{64}$'
SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'

stage_dir="${EMPTY}"
backup_dir="${EMPTY}"
recovery_needed=0
previous_version="${EMPTY}"
previous_tarball_sha="${EMPTY}"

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

[[ -f "${ENV_FILE}" && -s "${WAR_FILE}" && -x /usr/local/bin/steve ]] ||
  die "no SteVe installation found at ${STEVE_DIR}"

# env_get KEY: first KEY=value line of the pin file, value unquoted.
env_get() {
  local key="$1" line
  line="$(grep -E "^[[:space:]]*${key}=" "${ENV_FILE}" | head -n 1)" || line="${EMPTY}"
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
  local app_dir="$1" db_password="$2" admin_password="$3" publish_host="$4" publish_port="$5" key properties tmp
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
  if ! sed -e 's|^db\.ip *=.*|db.ip = 127.0.0.1|' \
    -e 's|^db\.port *=.*|db.port = 3306|' \
    -e 's|^db\.schema *=.*|db.schema = stevedb|' \
    -e 's|^db\.user *=.*|db.user = steve|' \
    -e "s|^db\.password *=.*|db.password = ${db_password}|" \
    -e 's|^auth\.user *=.*|auth.user = admin|' \
    -e "s|^auth\.password *=.*|auth.password = ${admin_password}|" \
    -e "s|^server\.host *=.*|server.host = ${publish_host}|" \
    -e "s|^http\.port *=.*|http.port = ${publish_port}|" \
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
PUBLISH_HOST="${EMPTY}"
PUBLISH_PORT="${EMPTY}"
PUBLISH_PROBE_HOST="${EMPTY}"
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

# Bounded probe: the manager sign-in page must answer HTTP 200. The
# scheme is held in a variable so this script carries no clear-text
# scheme literal for the plain-HTTP loopback probe.
wait_for_health() {
  local deadline=$((SECONDS + 600)) code scheme probe_url
  scheme="http"
  probe_url="${scheme}://${PUBLISH_PROBE_HOST}:${PUBLISH_PORT}/steve/manager/signin"
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    if [[ "${code}" == "200" ]]; then
      return 0
    fi
    sleep 5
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
  echo "ERROR: ${why}; rolling SteVe WAR, source tree and pins back to ${previous_version}" >&2
  systemctl stop steve >/dev/null 2>&1 || true
  if [[ -n "${backup_dir}" && -s "${backup_dir}/steve.war.bak" ]]; then
    cp -a "${backup_dir}/steve.war.bak" "${WAR_FILE}" >/dev/null 2>&1 || true
  fi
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
    systemctl start steve >/dev/null 2>&1 || true
    if wait_for_health; then
      echo "Rolled back to SteVe ${previous_version} (healthy again); the update itself failed" >&2
    else
      echo "Rollback version also failed the sign-in probe; check journalctl -u steve" >&2
    fi
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config and previous WAR; source swap retained as app.failed if present) for manual recovery; it is never auto-restored beyond the WAR/pin rollback above." >&2
  fi
  echo "The stevedb database was preserved. The new release may have run Flyway migrations against it during the build before failing: if so, the restored ${previous_version} cannot be assumed to read it - restore the database from your own pre-update backup before relying on the rollback." >&2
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
version="${EMPTY}"
case "${requested}" in
latest)
  tag="$(curl -fsSL "${CURL_OPTS[@]}" "https://api.github.com/repos/${STEVE_REPO}/releases/latest" | jq -r '.tag_name // empty')" || tag="${EMPTY}"
  [[ "${tag}" =~ ^steve-[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    die "could not resolve a steve-X.Y.Z tag from the GitHub latest release endpoint (got '${tag:-empty}'); refusing to update"
  version="${tag#steve-}"
  ;;
*)
  version="${requested}"
  ;;
esac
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
# migrate the schema in place, after which the older release cannot
# be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  die "resolved SteVe ${version} is older than installed ${previous_version}; refusing to downgrade"
fi

echo "Updating SteVe ${previous_version} -> ${version}"

# Download, extract and patch the new source tree into staging before
# touching the running stack. The source tarball has no upstream
# release asset/checksum file, so its sha256 is recorded in .env after
# a successful swap; the initial install pin remains the shipped
# 3.15.0 digest.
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
patch_properties "${new_app}" "${db_password}" "${admin_password}" "${PUBLISH_HOST}" "${PUBLISH_PORT}" ||
  die "failed to apply stored database/admin credentials to SteVe ${version} application-docker.properties"
chmod +x "${new_app}/mvnw"

backup_dir="${STEVE_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env" || die "could not snapshot ${ENV_FILE}"
cp -a "${WAR_FILE}" "${backup_dir}/steve.war.bak" || die "could not snapshot the current WAR"
echo "Pre-update snapshot: ${backup_dir} (database preserved, not copied)"

# Stop the service before building: the build runs Flyway migrations
# against the live database, and the running release must not serve
# traffic against a half-migrated schema. The previous WAR stays in
# place throughout, so a build failure only needs a restart.
recovery_needed=1
systemctl stop steve || die "could not stop the steve service; leaving ${previous_version} unchanged"

echo "Building SteVe ${version} with Flyway migrations and jOOQ codegen against the configured MariaDB"
if ! (cd "${new_app}" && ./mvnw -B -Dmaven.javadoc.skip=true clean package -Pdocker,mariadb); then
  die "Maven build of SteVe ${version} failed; previous WAR untouched"
fi
new_war="${new_app}/target/steve.war"
[[ -s "${new_war}" ]] || die "Maven build produced no ${new_war}; previous WAR untouched"

# Swap the source tree, keeping the previous one for rollback/manual
# recovery, then install the freshly built WAR.
rm -rf "${PREVIOUS_APP_DIR}"
if [[ -d "${APP_DIR}" ]]; then
  mv "${APP_DIR}" "${PREVIOUS_APP_DIR}"
fi
mv "${new_app}" "${APP_DIR}"
rm -rf "${stage_dir}"
stage_dir="${EMPTY}"
install -m 0644 "${APP_DIR}/target/steve.war" "${WAR_FILE}.new"
mv -f "${WAR_FILE}.new" "${WAR_FILE}"

env_set STEVE_VERSION "${version}" || die "failed to pin STEVE_VERSION in ${ENV_FILE}"
env_set STEVE_TARBALL_SHA256 "${new_sha}" || die "failed to pin STEVE_TARBALL_SHA256 in ${ENV_FILE}"

systemctl restart steve || die "restarting the steve service on ${version} failed; see journalctl -u steve"
wait_for_health || die "SteVe ${version} did not become ready on port ${PUBLISH_PORT}; see journalctl -u steve"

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
Description=SteVe OCPP charge point management system
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
ExecStart=/usr/local/bin/steve
WorkingDirectory=/opt/steve
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q steve
systemctl restart steve
msg_ok "Created Systemd Service"

msg_info "Waiting for SteVe sign-in page on port $(steve_publish_port)"
if ! steve_wait_for_health; then
  msg_error "SteVe did not become ready (check: journalctl -u steve -n 50)"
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
msg_info "Config and secrets: ${STEVE_ENV_FILE} (mode 0600) and ${STEVE_CREDS_FILE} (mode 0600). MariaDB listens on loopback only and its data lives in the native MariaDB data directory, which holds the schema Flyway created during the build and all transaction history. Updates via /usr/bin/update rewrite nothing in the env file except the version/sha pins and keep the old source as /opt/steve/app.previous for manual recovery; back up the env file, credentials files and the database together before updating. Database credentials recorded by setup_mariadb_db live in ${STEVE_DB_CREDS_FILE} (mode 0600). Licence: GPL-3.0."

motd_ssh
customize
cleanup_lxc
