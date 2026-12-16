#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/grimmory-tools/grimmory

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Grimmory settings. All values can be preset for unattended installs.
#   GRIMMORY_VERSION      Tap package version (default: 3.6.0, the
#                         version pinned by homebrew-tap pkg/packages.json
#                         and its formula). Keep the pin in step with the
#                         tap package; see the releases-shaped manifest
#                         note at tap_pkg_install below.
#   GRIMMORY_HOST         Listen address written to the env file as
#                         SERVER_ADDRESS (default: var_grimmory_host
#                         from the ct script, else 127.0.0.1, the tap
#                         formula service bind. Set 0.0.0.0 or a LAN
#                         address only behind a TLS reverse proxy: the
#                         Spring Boot server speaks plain HTTP.)
#   GRIMMORY_PORT         Listen port (default: var_grimmory_port from
#                         the ct script, else 18102, the tap registry
#                         port; upstream's Docker default is 6060)
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package grimmory-latest rolling release)
# The standalone package is upstream's pinned grimmory.jar release
# asset (the Spring Boot fat jar built with JDK 25, --enable-preview,
# with the Angular web UI embedded under BOOT-INF/classes/static) plus
# the formula launcher wrapper with its java/var defaults relocated.
# It bundles no JRE: the host runtime is provisioned via setup_java
# (Temurin JDK 25 from the Adoptium repo) and verified before the
# service is enabled. MariaDB is upstream's compose database and runs
# in this container via the core setup_mariadb helpers (database and
# user "grimmory"); Flyway migrations embedded in the jar run on first
# start against it. The installer generates the MariaDB password once
# into the mode-0600 per-service env file and credentials file and never
# regenerates over an existing env file. Upstream has no editable config
# file: all settings are environment variables in that env file.
GRIMMORY_VERSION="${GRIMMORY_VERSION:-3.6.0}"
GRIMMORY_HOST="${GRIMMORY_HOST:-${var_grimmory_host:-127.0.0.1}}"
GRIMMORY_PORT="${GRIMMORY_PORT:-${var_grimmory_port:-18102}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
GRIMMORY_DEFAULT_HOST="127.0.0.1"
GRIMMORY_DEFAULT_PORT="18102"
GRIMMORY_HEALTH_PATH="/api/v1/healthcheck"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services grimmory.env). It
# holds the generated MariaDB role password, so it is mode 0600.
GRIMMORY_ENV_FILE="/opt/grimmory/grimmory.env"
GRIMMORY_CREDS_FILE="/root/grimmory-credentials.txt"
GRIMMORY_DATA_DIR="/opt/grimmory/var/data"
GRIMMORY_BOOKDROP_DIR="/opt/grimmory/var/bookdrop"
GRIMMORY_BOOKS_DIR="/opt/grimmory/var/books"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
grimmory_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

grimmory_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! grimmory_port_valid GRIMMORY_PORT "$GRIMMORY_PORT"; then
  exit 1
fi
if ! grimmory_host_valid "$GRIMMORY_HOST"; then
  msg_error "Invalid GRIMMORY_HOST value: $GRIMMORY_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$GRIMMORY_VERSION" == "latest" || ! "$GRIMMORY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GRIMMORY_VERSION" == *".."* ]]; then
  msg_error "Invalid GRIMMORY_VERSION value: $GRIMMORY_VERSION (expected an exact version such as 3.6.0)"
  exit 1
fi

# Major version of the java on PATH (empty when java is missing or
# unparseable). Temurin prints e.g. openjdk version "25.0.1".
grimmory_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Validate the launcher's GRIMMORY_JAVA default after standalone
# relocation. The relocated wrapper default is "${GRIMMORY_JAVA:-java}"
# (or a plain "java"); an absolute path is accepted only when it is
# executable, so a non-relocated keg pointing at a build-host Homebrew
# path fails closed instead of enabling a dead service.
grimmory_launcher_java_ok() {
  local value="$1"
  case "$value" in
  \$\{GRIMMORY_JAVA:-java\} | java)
    return 0
    ;;
  /*)
    [[ -x "$value" ]] && return 0
    ;;
  *)
    # Anything else is rejected below.
    ;;
  esac
  return 1
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed non-secret keys below.
grimmory_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GRIMMORY_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS/SERVER_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
grimmory_env_host() {
  local host=""
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    host="$(grimmory_env_value SERVER_ADDRESS)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GRIMMORY_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

grimmory_env_port() {
  local port=""
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    port="$(grimmory_env_value SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GRIMMORY_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GRIMMORY_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
grimmory_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream health route. In upstream
# v3.6.0 (HealthcheckController) GET /api/v1/healthcheck answers
# HTTP 200 with a JSON body carrying message "Pong" and nested
# data.status "UP"; the route is unauthenticated (SecurityConfig
# permitAll) and runs without querying the database.
grimmory_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"Pong"'* && "$body" == *'"UP"'* ]]
}

grimmory_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(grimmory_probe_host "$(grimmory_env_host)")"
  port="$(grimmory_env_port)"
  probe_url="http://${probe_host}:${port}${GRIMMORY_HEALTH_PATH}"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if grimmory_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the editable per-service env file plus data/bookdrop/books
# directories once. Never overwrites an existing env file: it holds the
# generated MariaDB password, and regenerating over it would break the
# matching database role. Mode 0600 throughout.
grimmory_seed_env() {
  local db_password="$1"
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$GRIMMORY_ENV_FILE")" "$GRIMMORY_DATA_DIR" "$GRIMMORY_BOOKDROP_DIR" "$GRIMMORY_BOOKS_DIR"
  chmod 700 "$GRIMMORY_DATA_DIR" "$GRIMMORY_BOOKDROP_DIR" "$GRIMMORY_BOOKS_DIR"
  (
    umask 077
    {
      printf '# Grimmory service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart grimmory\n'
      printf '# Upstream has no editable config file; all settings are environment variables.\n'
      printf '# DATABASE_PASSWORD is the generated MariaDB role password; never rotate it\n'
      printf '# casually (the matching database role must change too), and back up this\n'
      printf '# file together with the MariaDB data directory.\n'
      printf 'DATABASE_URL=jdbc:mariadb://127.0.0.1:3306/grimmory\n'
      printf 'DATABASE_USERNAME=grimmory\n'
      printf 'DATABASE_PASSWORD=%s\n' "$db_password"
      printf 'SERVER_ADDRESS=%s\n' "$GRIMMORY_HOST"
      printf 'SERVER_PORT=%s\n' "$GRIMMORY_PORT"
      printf 'APP_PATH_CONFIG=%s\n' "$GRIMMORY_DATA_DIR"
      printf 'APP_BOOKDROP_FOLDER=%s\n' "$GRIMMORY_BOOKDROP_DIR"
      printf 'API_DOCS_ENABLED=false\n'
      printf 'DISK_TYPE=LOCAL\n'
    } >"$GRIMMORY_ENV_FILE"
  )
  chmod 600 "$GRIMMORY_ENV_FILE"
}

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Never overwrites an existing file and never
# prints the value to the terminal or journal.
grimmory_write_creds() {
  local db_password="$1"
  if [[ -s "$GRIMMORY_CREDS_FILE" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$GRIMMORY_CREDS_FILE")"
  (
    umask 077
    {
      printf '# Grimmory operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this database.\n'
      printf '# The same password lives in %s (mode 0600).\n' "$GRIMMORY_ENV_FILE"
      printf 'Database: grimmory\n'
      printf 'User: grimmory\n'
      printf 'Password: %s\n' "$db_password"
      printf '# Never rotate this password casually; update the MariaDB role and env file together.\n'
    } >"$GRIMMORY_CREDS_FILE"
  )
  chmod 600 "$GRIMMORY_CREDS_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  ffmpeg \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Java 25 (Temurin JDK)"
JAVA_VERSION="25" setup_java
grimmory_major="$(grimmory_java_major)"
if [[ -z "$grimmory_major" ]] || ((grimmory_major < 25)); then
  msg_error "Grimmory requires Java 25 or newer on PATH (found: ${grimmory_major:-none}); refusing to enable a service the jar would reject."
  exit 1
fi
msg_ok "Installed Java 25 (java -version major ${grimmory_major})"
unset grimmory_major

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (grimmory-latest / grimmory-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the grimmory standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/grimmory-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Grimmory from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"3.6.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install grimmory "$GRIMMORY_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of grimmory failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=grimmory); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/grimmory/current/bin/grimmory ]]; then
  msg_error "Tap package activated but /opt/grimmory/current/bin/grimmory is missing or not executable."
  exit 1
fi
ln -sf /opt/grimmory/current/bin/grimmory /usr/local/bin/grimmory
msg_ok "Installed Grimmory from the tap"

# The launcher embeds its Java runtime path. In the standalone package
# that is relocated to "java" from PATH (the peergos pattern); an
# absolute path that does not exist here means the package was not
# relocated for standalone hosts. Fail closed instead of writing a
# service that cannot start.
grimmory_launcher_java="$(sed -n 's/^GRIMMORY_JAVA="\(.*\)"$/\1/p' "$(readlink -f /opt/grimmory/current/bin/grimmory)" | head -n 1)"
if ! grimmory_launcher_java_ok "$grimmory_launcher_java"; then
  msg_error "Grimmory launcher GRIMMORY_JAVA default '${grimmory_launcher_java:-missing}' is not usable on this host; the standalone package is not relocated. Refusing to enable a dead service."
  exit 1
fi
unset grimmory_launcher_java

msg_info "Seeding Grimmory service environment and MariaDB database"
if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the matching MariaDB role and the persisted Flyway
  # schema. The preserved env file is used as-is.
  msg_info "Existing ${GRIMMORY_ENV_FILE} preserved; secrets not regenerated"
else
  grimmory_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$GRIMMORY_CREDS_FILE"
  )
  MARIADB_DB_NAME="grimmory" MARIADB_DB_USER="grimmory" MARIADB_DB_PASS="$grimmory_db_password" MARIADB_DB_CREDS_FILE="$GRIMMORY_CREDS_FILE" setup_mariadb_db
  chmod 600 "$GRIMMORY_CREDS_FILE"
  grimmory_seed_env "$grimmory_db_password"
  grimmory_write_creds "$grimmory_db_password"
  unset grimmory_db_password
  msg_ok "Generated Grimmory MariaDB password into ${GRIMMORY_ENV_FILE} (mode 0600, never printed)"
fi
mkdir -p "$GRIMMORY_DATA_DIR" "$GRIMMORY_BOOKDROP_DIR" "$GRIMMORY_BOOKS_DIR"
chmod 700 "$GRIMMORY_DATA_DIR" "$GRIMMORY_BOOKDROP_DIR" "$GRIMMORY_BOOKS_DIR"
chmod 600 "$GRIMMORY_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/grimmory.service
[Unit]
Description=Grimmory digital library (Spring Boot)
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
EnvironmentFile=${GRIMMORY_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/grimmory
WorkingDirectory=/opt/grimmory
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q grimmory
systemctl restart grimmory
msg_ok "Created Service"

msg_info "Waiting for Grimmory health probe"
if ! grimmory_wait_for_health; then
  msg_error "Grimmory did not pass the ${GRIMMORY_HEALTH_PATH} probe within 180 seconds on $(grimmory_env_host):$(grimmory_env_port). Check: journalctl -u grimmory -u mariadb"
  exit 1
fi
msg_ok "Grimmory health probe passed"

case "$(grimmory_env_host)" in
127.* | localhost)
  msg_info "Note: Grimmory binds loopback ($(grimmory_env_host):$(grimmory_env_port)) in plain HTTP. For LAN or public use set SERVER_ADDRESS/SERVER_PORT in ${GRIMMORY_ENV_FILE}, put a TLS reverse proxy in front (the packaged Spring Boot server has no TLS listener configured), and restart: systemctl restart grimmory."
  ;;
*)
  msg_info "Warning: Grimmory binds $(grimmory_env_host):$(grimmory_env_port) in plain HTTP (the packaged Spring Boot server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: open /setup in the browser on first visit to create the initial admin account (username, email, password >= 8 characters). No default credentials are seeded; no account exists until the wizard completes."
msg_info "Note: MariaDB runs in this container (database and user grimmory) and Flyway migrations embedded in grimmory.jar apply automatically on first start and each update. Back up the database together with /opt/grimmory/var (data, bookdrop, books); the generated password lives only in ${GRIMMORY_ENV_FILE} and ${GRIMMORY_CREDS_FILE} (both mode 0600)."
msg_info "Note: ffmpeg provides ffprobe for audiobook chapter extraction. Kobo epub-to-kepub conversion additionally needs kepubify on PATH (not bundled by this installer)."
msg_info "Note: updates via /usr/bin/update use tap_pkg_update pinned to the exact version 3.6.0 (the per-package grimmory-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; the pin is kept in step with homebrew-tap pkg/packages.json) and roll back to the previous version when the health probe fails. Until the grimmory standalone artifact is published, install and update fail closed with no version activated."
msg_info "Note: Licence AGPL-3.0-only (upstream grimmory-tools/grimmory)."

motd_ssh
customize
cleanup_lxc
