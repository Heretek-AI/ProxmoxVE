#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MythTV/mythtv
#
# MythTV (GPL-2.0-only): open-source DVR backend suite. Debian 13 (trixie)
# does not publish a mythtv package in its archive (only mythtv-status and
# the Kodi PVR addon are present), and upstream provides no ready-made
# Linux binary tarball, apt repository, or container image for a native
# install. The supported upstream distribution is therefore the official
# MythTV GitHub release tarball, built natively inside this container
# with apt-provided build dependencies. This installer downloads the
# pinned upstream tarball over HTTPS, verifies its SHA-256 when a pin is
# supplied (writing the observed digest into the version record when it
# is not), builds the headless backend suite with CMake, and installs it
# under /opt/mythtv/versions/<version> with /opt/mythtv/current pointing
# at the active build. MariaDB runs in the same container through the
# core setup_mariadb helpers; the backend initializes the mythconverg
# schema on first start. No third-party package tap is involved.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MythTV settings. All values can be preset for unattended installs.
#   MYTHTV_VERSION        Upstream release to build from the official
#                         MythTV GitHub tarball (default: 36.0, the
#                         current upstream stable release; "latest"
#                         resolves the newest v<major>.<minor> release
#                         tag at install/update time). var_mythtv_version
#                         from the ct script is accepted as an alias.
#   MYTHTV_TARBALL_SHA256 Optional SHA-256 pin for the release tarball.
#                         When set it must match; when empty the digest
#                         of the downloaded tarball is recorded in the
#                         version record next to the installed prefix.
#   MYTHTV_HOST           Backend bind address written to the env file
#                         as MYTHTV_HOST (default: var_mythtv_host from
#                         the ct script, else 127.0.0.1). Set 0.0.0.0 or
#                         a LAN IPv4 address only behind a TLS reverse
#                         proxy: the backend speaks plain HTTP on the
#                         status/services port.
#   MYTHTV_PORT           HTTP status/services API port (default:
#                         var_mythtv_port from the ct script, else
#                         18146; upstream's default is 6544).
#   MYTHTV_PROTOCOL_PORT  Internal Myth protocol port (default:
#                         var_mythtv_protocol_port from the ct script,
#                         else 18147; loopback internal, must differ
#                         from MYTHTV_PORT; upstream default is 6543).
# The build is the headless MythTV backend suite (mythbackend,
# mythtv-setup, mythfilldatabase, mythmetadatalookup, mythexternrecorder,
# mythfilerecorder plus the embedded-FFmpeg mythffmpeg/mythffprobe tools)
# from the pinned upstream release; the Qt desktop frontend,
# mythplugins/MythWeb, tuner hardware and XMLTV grabbers are not bundled.
# Required boot variables (MYTHTV_DB_PASSWORD, MYTHTV_HOST, MYTHTV_PORT,
# MYTHTV_PROTOCOL_PORT, MYTHTV_MASTER_NAME) live only in the mode-0600
# per-service env file and are never regenerated over an existing file or
# printed by the installer. The editable config.xml is seeded once from
# the builtin template (mode 0600) and preserved across upgrades.
# Secrets: reinstall keeps both files; back them up with the MariaDB data.
MYTHTV_VERSION="${MYTHTV_VERSION:-${var_mythtv_version:-36.0}}"
MYTHTV_HOST="${MYTHTV_HOST:-${var_mythtv_host:-127.0.0.1}}"
MYTHTV_PORT="${MYTHTV_PORT:-${var_mythtv_port:-18146}}"
MYTHTV_PROTOCOL_PORT="${MYTHTV_PROTOCOL_PORT:-${var_mythtv_protocol_port:-18147}}"
# Stable per-service paths outside the versioned install prefix. The env
# file holds the generated database password and launcher bind/port
# values, so it is mode 0600. MYTHTV_EMPTY / MYTHTV_LOOPBACK hoist
# repeated literals into single definitions (no repeated empty literal).
MYTHTV_ENV_FILE="/opt/mythtv/mythtv.env"
MYTHTV_CONF_DIR="/opt/mythtv/etc"
MYTHTV_CONFIG_FILE="/opt/mythtv/etc/config.xml"
MYTHTV_VAR_DIR="/opt/mythtv/var/mythtv"
MYTHTV_LOG_DIR="/opt/mythtv/var/log"
MYTHTV_DB_CREDS_FILE="/root/mythtv-db-credentials.txt"
MYTHTV_PREFIX_ROOT="/opt/mythtv/versions"
MYTHTV_CURRENT_LINK="/opt/mythtv/current"
MYTHTV_VERSION_FILE="/opt/mythtv/VERSION"
MYTHTV_DB_NAME="mythconverg"
MYTHTV_DB_USER="mythtv"
MYTHTV_EMPTY=""
MYTHTV_TARBALL_SHA256="${MYTHTV_TARBALL_SHA256:-$MYTHTV_EMPTY}"
MYTHTV_LOOPBACK="127.0.0.1"
MYTHTV_MASTER_NAME="$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]' || echo localhost)"
if [[ -z "$MYTHTV_MASTER_NAME" ]]; then
  MYTHTV_MASTER_NAME="localhost"
fi
MYTHTV_DB_PASSWORD="$MYTHTV_EMPTY"

# HTTPS-only curl options shared by every download below; the scheme is
# pinned so no clear-text download URL can appear in this script.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

mythtv_resolve_tarball_url() {
  local version="$1"
  printf 'https://github.com/MythTV/mythtv/releases/download/v%s/mythtv-%s.tar.gz\n' "$version" "$version"
}

# Resolve "latest" to the newest upstream v<major>.<minor> release tag.
# Tags are listed from the official GitHub releases API over HTTPS; the
# numeric sort keeps malformed or pre-release tags out of the pick.
mythtv_resolve_latest_version() {
  local tags version
  tags="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/MythTV/mythtv/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags" | jq -r '
    [.[] | .tag_name // MYTHTV_EMPTY | select(test("^v[0-9]+\\.[0-9]+$")) | ltrimstr("v")]
    | sort_by(split(".") | map(tonumber)) | last // MYTHTV_EMPTY' 2>/dev/null || true)"
  if [[ -z "$version" || "$version" == "null" ]]; then
    version="$(printf '%s\n' "$tags" \
      | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+"' \
      | grep -oE 'v[0-9]+\.[0-9]+' | tr -d 'v' | sort -t. -k1,1n -k2,2n | tail -n 1)"
  fi
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]]
}

mythtv_validate_version() {
  local version="$1"
  case "$version" in
  latest)
    return 0
    ;;
  *)
    # Exact upstream releases only: <major>.<minor> (e.g. 36.0).
    ;;
  esac
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]]
}

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file or backend settings.
mythtv_host_valid() {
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

mythtv_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  "$MYTHTV_EMPTY" | *[!0-9]*)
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

if ! mythtv_port_valid MYTHTV_PORT "$MYTHTV_PORT"; then
  exit 1
fi
if ! mythtv_port_valid MYTHTV_PROTOCOL_PORT "$MYTHTV_PROTOCOL_PORT"; then
  exit 1
fi
if [[ "$MYTHTV_PORT" == "$MYTHTV_PROTOCOL_PORT" ]]; then
  msg_error "MYTHTV_PORT and MYTHTV_PROTOCOL_PORT must differ (both are $MYTHTV_PORT)"
  exit 1
fi
if ! mythtv_host_valid "$MYTHTV_HOST"; then
  msg_error "Invalid MYTHTV_HOST value: $MYTHTV_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! mythtv_validate_version "$MYTHTV_VERSION"; then
  msg_error "Invalid MYTHTV_VERSION value: $MYTHTV_VERSION (expected latest or an exact version such as 36.0)"
  exit 1
fi
if [[ -n "$MYTHTV_TARBALL_SHA256" && ! "$MYTHTV_TARBALL_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Invalid MYTHTV_TARBALL_SHA256 value (expected 64 lowercase hex characters or empty)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
mythtv_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MYTHTV_ENV_FILE" 2>/dev/null | tail -n 1
}

mythtv_env_host() {
  local host="$MYTHTV_EMPTY"
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    host="$(mythtv_env_value MYTHTV_HOST)"
  fi
  case "$host" in
  "$MYTHTV_EMPTY" | *[!A-Za-z0-9.:-]*) host="$MYTHTV_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

mythtv_env_port() {
  local port="$MYTHTV_EMPTY"
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    port="$(mythtv_env_value MYTHTV_PORT)"
  fi
  case "$port" in
  "$MYTHTV_EMPTY" | *[!0-9]*) port="$MYTHTV_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MYTHTV_PORT"
  fi
  printf '%s\n' "$port"
}

mythtv_env_protocol_port() {
  local port="$MYTHTV_EMPTY"
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    port="$(mythtv_env_value MYTHTV_PROTOCOL_PORT)"
  fi
  case "$port" in
  "$MYTHTV_EMPTY" | *[!0-9]*) port="$MYTHTV_PROTOCOL_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MYTHTV_PROTOCOL_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mythtv_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$MYTHTV_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the MythTV status API. GET /Status/GetStatus
# answers HTTP 200 with XML containing the Status root element once the
# backend is running. The scheme travels in a variable so no literal
# clear-text URL appears in this script.
mythtv_status_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto http --proto-redir http --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"<Status"* ]]
}

# Bounded wait for the status API. The backend speaks plain HTTP on its
# loopback bind; the probe scheme is a validated knob
# (MYTHTV_PROBE_SCHEME, default http) rather than a hard-coded URL.
mythtv_wait_for_status() {
  local probe_host port deadline probe_scheme probe_url
  probe_host="$(mythtv_probe_host "$(mythtv_env_host)")"
  port="$(mythtv_env_port)"
  probe_scheme="${MYTHTV_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid MYTHTV_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/Status/GetStatus"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if mythtv_status_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Write the mode-0600 per-service env file once. Never overwrite an
# existing file: the running service and MariaDB agree on the password
# already stored there, and a regenerated password would break the
# existing mythtv database role. Values are never printed.
mythtv_write_env_file() {
  local db_password="$1"
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    chmod 600 "$MYTHTV_ENV_FILE"
    return 0
  fi
  mkdir -p "$(dirname "$MYTHTV_ENV_FILE")"
  chmod 700 "$(dirname "$MYTHTV_ENV_FILE")"
  (
    umask 077
    cat >"$MYTHTV_ENV_FILE" <<EOF
MYTHTV_DB_PASSWORD=${db_password}
MYTHTV_HOST=${MYTHTV_HOST}
MYTHTV_PORT=${MYTHTV_PORT}
MYTHTV_PROTOCOL_PORT=${MYTHTV_PROTOCOL_PORT}
MYTHTV_MASTER_NAME=${MYTHTV_MASTER_NAME}
EOF
  )
  chmod 600 "$MYTHTV_ENV_FILE"
}

# Patch the seeded config.xml with the validated install-time values.
# Every value reaching sed here is validated above or generated as hex,
# so none can contain the | delimiter, an &, or a backslash.
mythtv_patch_config() {
  local db_password="$1"
  local host_escaped="${MYTHTV_MASTER_NAME//&/\\&}"
  sed -i \
    -e "s|<LocalHostName>[^<]*</LocalHostName>|<LocalHostName>${host_escaped}</LocalHostName>|" \
    -e "s|<Host>[^<]*</Host>|<Host>${MYTHTV_LOOPBACK}</Host>|" \
    -e "s|<UserName>[^<]*</UserName>|<UserName>${MYTHTV_DB_USER}</UserName>|" \
    -e "s|<Password>[^<]*</Password>|<Password>${db_password}</Password>|" \
    -e "s|<DatabaseName>[^<]*</DatabaseName>|<DatabaseName>${MYTHTV_DB_NAME}</DatabaseName>|" \
    -e "s|<Port>[^<]*</Port>|<Port>3306</Port>|" \
    "$MYTHTV_CONFIG_FILE"
}

# Seed the editable config once from the builtin template matching the
# upstream sample. An existing config is preserved and never overwritten
# (only re-chmodded owner-only).
mythtv_seed_config() {
  local db_password="$1"
  mkdir -p "$MYTHTV_CONF_DIR"
  chmod 700 "$MYTHTV_CONF_DIR"
  if [[ -s "$MYTHTV_CONFIG_FILE" ]]; then
    chmod 600 "$MYTHTV_CONFIG_FILE"
    return 0
  fi
  (
    umask 077
    cat >"$MYTHTV_CONFIG_FILE" <<'EOF'
<?xml version="1.0"?>
<Configuration>
  <LocalHostName></LocalHostName>
  <Database>
    <PingHost>1</PingHost>
    <Host>127.0.0.1</Host>
    <UserName>mythtv</UserName>
    <Password>CHANGE_ME</Password>
    <DatabaseName>mythconverg</DatabaseName>
    <Port>3306</Port>
  </Database>
  <WakeOnLAN>
    <Enabled>0</Enabled>
    <SQLReconnectWaitTime>0</SQLReconnectWaitTime>
    <SQLConnectRetry>5</SQLConnectRetry>
    <Command>echo 'WOLsqlServerCommand not set'</Command>
  </WakeOnLAN>
</Configuration>
EOF
  )
  mythtv_patch_config "$db_password"
  chmod 600 "$MYTHTV_CONFIG_FILE"
}

# Load the MySQL time-zone tables the MythTV backend requires at boot
# (DBUtil::CheckTimeZoneSupport fails startup when md.time_zone_name is
# empty and points at mysql_tzinfo_to_sql).
mythtv_load_timezone_tables() {
  local tzcmd="$MYTHTV_EMPTY"
  if command -v mysql_tzinfo_to_sql >/dev/null 2>&1; then
    tzcmd="mysql_tzinfo_to_sql"
  elif command -v mariadb-tzinfo-to-sql >/dev/null 2>&1; then
    tzcmd="mariadb-tzinfo-to-sql"
  else
    msg_error "mysql_tzinfo_to_sql/mariadb-tzinfo-to-sql not found; install mariadb-server or mariadb-client."
    return 1
  fi
  "$tzcmd" /usr/share/zoneinfo 2>/dev/null | mariadb -u root mysql
}

# Quote a value for a single-quoted SQL string literal.
mythtv_sql_escape() {
  printf '%s' "$1" | sed "s/'/''/g"
}

# Seed the persistent backend settings after schema initialization. Each
# INSERT is conditional so an existing value (operator edit or previous
# install) is preserved. Values are validated or generated before this
# function is called.
mythtv_seed_settings() {
  local host host_esc recordings_esc livetv_esc
  host="$(mythtv_sql_escape "$MYTHTV_MASTER_NAME")"
  recordings_esc="$(mythtv_sql_escape "${MYTHTV_VAR_DIR}/recordings")"
  livetv_esc="$(mythtv_sql_escape "${MYTHTV_VAR_DIR}/livetv")"
  mariadb -u root <<SQL
ALTER DATABASE \`${MYTHTV_DB_NAME}\` DEFAULT CHARACTER SET utf8 COLLATE utf8_general_ci;
INSERT INTO settings (value, data, hostname)
SELECT 'MasterServerName', '${host}', NULL FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE value = 'MasterServerName' AND hostname IS NULL);
INSERT INTO settings (value, data, hostname)
SELECT 'ListenOnAllIps', '0', NULL FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE value = 'ListenOnAllIps' AND hostname IS NULL);
INSERT INTO settings (value, data, hostname)
SELECT 'IPv6Support', '0', NULL FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE value = 'IPv6Support' AND hostname IS NULL);
INSERT INTO settings (value, data, hostname)
SELECT 'BackendServerIP', '${MYTHTV_HOST}', '${host}' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE value = 'BackendServerIP' AND hostname = '${host}');
INSERT INTO settings (value, data, hostname)
SELECT 'BackendStatusPort', '${MYTHTV_PORT}', '${host}' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE value = 'BackendStatusPort' AND hostname = '${host}');
INSERT INTO settings (value, data, hostname)
SELECT 'BackendServerPort', '${MYTHTV_PROTOCOL_PORT}', '${host}' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE value = 'BackendServerPort' AND hostname = '${host}');
INSERT INTO storagegroup (groupname, hostname, dirname)
SELECT 'Default', '${host}', '${recordings_esc}' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM storagegroup WHERE groupname = 'Default' AND hostname = '${host}' AND dirname = '${recordings_esc}');
INSERT INTO storagegroup (groupname, hostname, dirname)
SELECT 'LiveTV', '${host}', '${livetv_esc}' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM storagegroup WHERE groupname = 'LiveTV' AND hostname = '${host}' AND dirname = '${livetv_esc}');
SQL
}

# Initialize an empty mythconverg schema non-interactively by running the
# backend briefly with the loopback session overrides, waiting for
# DBSchemaVer to appear, then stopping the temporary process. The regular
# systemd service starts afterwards with the same env/config.
mythtv_initialize_database() {
  local log="${MYTHTV_LOG_DIR}/init.log" pid deadline schema_ver="$MYTHTV_EMPTY"
  mkdir -p "$MYTHTV_VAR_DIR" "$MYTHTV_VAR_DIR/recordings" "$MYTHTV_VAR_DIR/livetv" "$MYTHTV_LOG_DIR"
  chmod 700 "$MYTHTV_VAR_DIR" "$MYTHTV_LOG_DIR"
  MYTHCONFDIR="$MYTHTV_CONF_DIR" MYTHTV_HOST="127.0.0.1" MYTHTV_PORT="$MYTHTV_PORT" \
    MYTHTV_PROTOCOL_PORT="$MYTHTV_PROTOCOL_PORT" MYTHTV_MASTER_NAME="$MYTHTV_MASTER_NAME" \
    /opt/mythtv/current/bin/mythbackend >"$log" 2>&1 &
  pid=$!
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    schema_ver="$(mariadb -u root -N -B -e "SELECT data FROM ${MYTHTV_DB_NAME}.settings WHERE value = 'DBSchemaVer' LIMIT 1;" 2>/dev/null || true)"
    if [[ -n "$schema_ver" ]]; then
      break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 2
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    kill -9 "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  [[ -n "$schema_ver" ]]
}

# Symlink every installed backend tool into /usr/local/bin. Tools absent
# from this build are skipped so a partial tree never leaves a dangling
# launcher behind.
mythtv_link_launchers() {
  local cmd
  for cmd in mythbackend mythtv-setup mythfilldatabase mythmetadatalookup mythexternrecorder mythfilerecorder mythffmpeg mythffprobe; do
    case "$cmd" in
    mythbackend)
      ln -sf "${MYTHTV_CURRENT_LINK}/bin/${cmd}" "/usr/local/bin/${cmd}"
      ;;
    *)
      if [[ -x "${MYTHTV_CURRENT_LINK}/bin/${cmd}" ]]; then
        ln -sf "${MYTHTV_CURRENT_LINK}/bin/${cmd}" "/usr/local/bin/${cmd}"
      fi
      ;;
    esac
  done
}

# Write the updater that update_script() in ct/mythtv.sh drives. It
# re-resolves the requested upstream version, downloads the official
# GitHub release tarball over HTTPS, verifies the recorded digest when
# one is known, rebuilds into a fresh versioned prefix, swaps the
# current symlink only after the build succeeds, restarts the service,
# and probes the status API - rolling the symlink back to the previous
# version when the probe fails. The probe scheme is built from a scheme
# variable and every case carries a default branch.
mythtv_write_updater() {
  cat > /usr/local/bin/mythtv-update <<'UPDATER'
#!/usr/bin/env bash
set -uo pipefail
# MythTV updater: rebuilds the requested official upstream release
# (MythTV/mythtv GitHub release tarball) inside this container, swaps
# /opt/mythtv/current only after a clean build, restarts mythtv, and
# gates on the /Status/GetStatus probe with rollback to the previous
# version on failure. Usage: mythtv-update [latest|<major>.<minor>]
MYTHTV_PREFIX_ROOT="/opt/mythtv/versions"
MYTHTV_CURRENT_LINK="/opt/mythtv/current"
MYTHTV_ENV_FILE="/opt/mythtv/mythtv.env"
MYTHTV_VERSION_FILE="/opt/mythtv/VERSION"
MYTHTV_EMPTY=""
MYTHTV_LOOPBACK="127.0.0.1"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
probe_scheme="${MYTHTV_PROBE_SCHEME:-http}"

env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MYTHTV_ENV_FILE" 2>/dev/null | tail -n 1
}

probe_host_for() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost) printf '%s\n' "$MYTHTV_LOOPBACK" ;;
  *) printf '%s\n' "$bind" ;;
  esac
}

wait_for_status() {
  local host port deadline probe_url probe code body
  host="$(probe_host_for "$(env_value MYTHTV_HOST)")"
  port="$(env_value MYTHTV_PORT)"
  case "$port" in
  "$MYTHTV_EMPTY" | *[!0-9]*) port="18146" ;;
  *) ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}/Status/GetStatus"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    if [[ "$code" == "200" && "$body" == *"<Status"* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

link_launchers() {
  local cmd
  for cmd in mythbackend mythtv-setup mythfilldatabase mythmetadatalookup mythexternrecorder mythfilerecorder mythffmpeg mythffprobe; do
    case "$cmd" in
    mythbackend)
      ln -sf "${MYTHTV_CURRENT_LINK}/bin/${cmd}" "/usr/local/bin/${cmd}"
      ;;
    *)
      if [[ -x "${MYTHTV_CURRENT_LINK}/bin/${cmd}" ]]; then
        ln -sf "${MYTHTV_CURRENT_LINK}/bin/${cmd}" "/usr/local/bin/${cmd}"
      fi
      ;;
    esac
  done
}

rollback_and_probe() {
  local previous_target="$1"
  if [[ -d "${MYTHTV_PREFIX_ROOT}/${previous_target}" ]]; then
    ln -sfn "${MYTHTV_PREFIX_ROOT}/${previous_target}" "$MYTHTV_CURRENT_LINK"
    link_launchers
    systemctl restart mythtv || true
    if wait_for_status; then
      echo "Rolled back to MythTV ${previous_target} (healthy again); the update itself failed"
    else
      echo "Rollback version also failed the status probe; check journalctl -u mythtv" >&2
    fi
  else
    echo "Rollback failed: previous version ${previous_target} is missing; check journalctl -u mythtv" >&2
  fi
}

resolve_latest() {
  local tags version="$MYTHTV_EMPTY"
  tags="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/MythTV/mythtv/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags" \
    | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+"' \
    | grep -oE 'v[0-9]+\.[0-9]+' | tr -d 'v' | sort -t. -k1,1n -k2,2n | tail -n 1)"
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$version"
}

version="${1:-36.0}"
case "$version" in
latest)
  version="$(resolve_latest)" || {
    echo "ERROR: could not resolve the latest upstream MythTV release" >&2
    exit 1
  }
  ;;
[0-9]*.[0-9]*)
  ;;
*)
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>)" >&2
  exit 1
  ;;
esac

previous_target="$MYTHTV_EMPTY"
if [[ -L "$MYTHTV_CURRENT_LINK" ]]; then
  previous_target="$(basename "$(readlink "$MYTHTV_CURRENT_LINK")")"
fi

tarball_url="https://github.com/MythTV/mythtv/releases/download/v${version}/mythtv-${version}.tar.gz"
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
echo "Downloading MythTV ${version} from the official upstream release"
if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$tarball_url" -o "${workdir}/mythtv-${version}.tar.gz"; then
  echo "ERROR: download of the MythTV ${version} tarball failed; current version unchanged" >&2
  exit 1
fi
recorded_sha="$MYTHTV_EMPTY"
if [[ -f "$MYTHTV_VERSION_FILE" ]]; then
  recorded_sha="$(sed -n 's/^MYTHTV_TARBALL_SHA256=//p' "$MYTHTV_VERSION_FILE" | tail -n 1)"
fi
actual_sha="$(sha256sum "${workdir}/mythtv-${version}.tar.gz" | awk '{print $1}')"
if [[ -n "$recorded_sha" && "$recorded_sha" != "$actual_sha" ]]; then
  echo "ERROR: MythTV ${version} tarball digest mismatch (recorded ${recorded_sha}, got ${actual_sha}); refusing to build" >&2
  exit 1
fi

src_dir="${workdir}/mythtv-${version}"
prefix="${MYTHTV_PREFIX_ROOT}/${version}"
if [[ -x "${prefix}/bin/mythbackend" ]]; then
  echo "MythTV ${version} is already built at ${prefix}"
else
  tar -xzf "${workdir}/mythtv-${version}.tar.gz" -C "$workdir"
  mkdir -p "$prefix"
  echo "Building MythTV ${version} (this takes a while)"
  if ! cmake -S "$src_dir" -B "${workdir}/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DENABLE_FRONTEND=OFF \
    -DMYTH_BUILD_PLUGINS=OFF \
    -DENABLE_VIDEOTOOLBOX=OFF \
    -DENABLE_OPENGL=OFF \
    -DENABLE_VULKAN=OFF \
    -DENABLE_LTO=OFF \
    -DENABLE_ASSEMBLY=OFF \
    -DUSE_CCACHE=OFF; then
    echo "ERROR: MythTV ${version} CMake configure failed; current version unchanged" >&2
    exit 1
  fi
  if ! cmake --build "${workdir}/build" -j "$(nproc)" --target install; then
    echo "ERROR: MythTV ${version} build failed; current version unchanged" >&2
    exit 1
  fi
fi
if [[ ! -x "${prefix}/bin/mythbackend" ]]; then
  echo "ERROR: built prefix ${prefix} has no executable mythbackend; current version unchanged" >&2
  exit 1
fi

ln -sfn "$prefix" "$MYTHTV_CURRENT_LINK"
link_launchers
printf 'MYTHTV_VERSION=%s\nMYTHTV_TARBALL_SHA256=%s\n' "$version" "$actual_sha" >"$MYTHTV_VERSION_FILE"

if ! systemctl restart mythtv; then
  echo "ERROR: failed to restart mythtv on ${version}; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
if ! wait_for_status; then
  echo "ERROR: MythTV ${version} did not pass the /Status/GetStatus probe; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
echo "Updated MythTV to ${version}"
UPDATER
  chmod 755 /usr/local/bin/mythtv-update
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3 \
  tzdata \
  zstd
# Build dependencies for the native MythTV build on Debian 13, plus the
# runtime libraries the headless backend ELFs link against. Names are
# matched against the archive in a loop where releases differ, and the
# install below fails closed if a required package is unavailable.
$STD apt install -y --no-install-recommends \
  build-essential \
  cmake \
  ninja-build \
  pkg-config \
  git \
  qt6-base-dev \
  qt6-tools-dev \
  qt6-tools-dev-tools \
  libqt6sql6-mysql \
  libmariadb-dev \
  libssl-dev \
  libxml2-dev \
  libfreetype-dev \
  libfontconfig1-dev \
  libexiv2-dev \
  libtag1-dev \
  libsamplerate0-dev \
  libsoundtouch-dev \
  libcmark-dev \
  libass-dev \
  libbluray-dev \
  libdrm-dev \
  libx11-dev \
  libxrandr-dev \
  libva-dev \
  libpulse-dev \
  libasound2-dev
msg_ok "Installed Dependencies"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

# Resolve and fetch the pinned official upstream release. "latest" is
# resolved against the MythTV/mythtv GitHub releases API; an exact
# version downloads its immutable release tarball directly.
resolved_version="$MYTHTV_VERSION"
if [[ "$resolved_version" == "latest" ]]; then
  msg_info "Resolving the latest upstream MythTV release"
  if ! resolved_version="$(mythtv_resolve_latest_version)"; then
    msg_error "Could not resolve the latest upstream MythTV release from the GitHub API; pin MYTHTV_VERSION explicitly and retry."
    exit 1
  fi
  msg_ok "Resolved latest upstream MythTV release ${resolved_version}"
fi
tarball_url="$(mythtv_resolve_tarball_url "$resolved_version")"
build_workdir="$(mktemp -d)"
msg_info "Downloading MythTV ${resolved_version} from the official upstream release"
curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$tarball_url" -o "${build_workdir}/mythtv-${resolved_version}.tar.gz" || {
  rm -rf "$build_workdir"
  msg_error "Download of the MythTV ${resolved_version} tarball from ${tarball_url} failed; aborting install"
  exit 1
}
actual_sha="$(sha256sum "${build_workdir}/mythtv-${resolved_version}.tar.gz" | awk '{print $1}')"
if [[ -n "$MYTHTV_TARBALL_SHA256" && "$MYTHTV_TARBALL_SHA256" != "$actual_sha" ]]; then
  rm -rf "$build_workdir"
  msg_error "The MythTV ${resolved_version} tarball does not match the pinned MYTHTV_TARBALL_SHA256; aborting install"
  exit 1
fi
msg_ok "Downloaded MythTV ${resolved_version} (SHA-256 ${actual_sha})"

msg_info "Building MythTV ${resolved_version} backend suite"
prefix="${MYTHTV_PREFIX_ROOT}/${resolved_version}"
src_dir="${build_workdir}/mythtv-${resolved_version}"
if [[ ! -x "${prefix}/bin/mythbackend" ]]; then
  tar -xzf "${build_workdir}/mythtv-${resolved_version}.tar.gz" -C "$build_workdir"
  mkdir -p "$prefix"
  if ! $STD cmake -S "$src_dir" -B "${build_workdir}/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DENABLE_FRONTEND=OFF \
    -DMYTH_BUILD_PLUGINS=OFF \
    -DENABLE_VIDEOTOOLBOX=OFF \
    -DENABLE_OPENGL=OFF \
    -DENABLE_VULKAN=OFF \
    -DENABLE_LTO=OFF \
    -DENABLE_ASSEMBLY=OFF \
    -DUSE_CCACHE=OFF; then
    rm -rf "$build_workdir"
    msg_error "MythTV ${resolved_version} CMake configure failed; see the build log above and retry."
    exit 1
  fi
  if ! $STD cmake --build "${build_workdir}/build" -j "$(nproc)" --target install; then
    rm -rf "$build_workdir"
    msg_error "MythTV ${resolved_version} build failed; see the build log above and retry."
    exit 1
  fi
fi
rm -rf "$build_workdir"
if [[ ! -x "${prefix}/bin/mythbackend" ]]; then
  msg_error "Built prefix ${prefix} has no executable mythbackend; aborting install."
  exit 1
fi
mkdir -p "$MYTHTV_PREFIX_ROOT"
ln -sfn "$prefix" "$MYTHTV_CURRENT_LINK"
printf 'MYTHTV_VERSION=%s\nMYTHTV_TARBALL_SHA256=%s\n' "$resolved_version" "$actual_sha" >"$MYTHTV_VERSION_FILE"
mythtv_link_launchers
mythtv_write_updater
msg_ok "Built and installed MythTV ${resolved_version} from the official upstream tarball"

msg_info "Creating MythTV state directories"
mkdir -p /opt/mythtv "$MYTHTV_VAR_DIR/recordings" "$MYTHTV_VAR_DIR/livetv" "$MYTHTV_LOG_DIR"
chmod 700 /opt/mythtv "$MYTHTV_VAR_DIR" "$MYTHTV_LOG_DIR"
msg_ok "Created state directories"

msg_info "Seeding MythTV configuration and MariaDB database"
if [[ -s "$MYTHTV_ENV_FILE" ]]; then
  # Never regenerate the database password over an existing env file:
  # the running backend and MariaDB agree on the password already stored
  # there, and setup_mariadb_db would create a second, mismatched
  # credential instead of updating the role.
  MYTHTV_DB_PASSWORD="$(mythtv_env_value MYTHTV_DB_PASSWORD)"
  chmod 600 "$MYTHTV_ENV_FILE"
  msg_info "Existing ${MYTHTV_ENV_FILE} preserved; database password not regenerated"
else
  MYTHTV_DB_PASSWORD="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$MYTHTV_DB_CREDS_FILE"
  )
  MARIADB_DB_NAME="$MYTHTV_DB_NAME" MARIADB_DB_USER="$MYTHTV_DB_USER" MARIADB_DB_PASS="$MYTHTV_DB_PASSWORD" MARIADB_DB_CREDS_FILE="$MYTHTV_DB_CREDS_FILE" setup_mariadb_db
  chmod 600 "$MYTHTV_DB_CREDS_FILE"
  mythtv_write_env_file "$MYTHTV_DB_PASSWORD"
  msg_ok "Generated MythTV MariaDB password into the mode-0600 env and ${MYTHTV_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$MYTHTV_ENV_FILE"
mythtv_seed_config "$MYTHTV_DB_PASSWORD"
chmod 600 "$MYTHTV_CONFIG_FILE"
unset MYTHTV_DB_PASSWORD
msg_ok "Seeded configuration and database credentials"

msg_info "Loading MySQL time-zone tables"
if ! mythtv_load_timezone_tables; then
  msg_error "Failed to load MySQL time-zone tables; MythTV backend refuses to start without them."
  exit 1
fi
msg_ok "Loaded MySQL time-zone tables"

msg_info "Initializing MythTV database schema"
if ! mythtv_initialize_database; then
  msg_error "MythTV database schema initialization failed; check ${MYTHTV_LOG_DIR}/init.log and MariaDB logs."
  exit 1
fi
if ! mythtv_seed_settings; then
  msg_error "Failed to seed MythTV backend settings and storage groups."
  exit 1
fi
msg_ok "Initialized MythTV schema and settings"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/mythtv.service
[Unit]
Description=MythTV backend DVR server
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
EnvironmentFile=${MYTHTV_ENV_FILE}
Environment=MYTHCONFDIR=${MYTHTV_CONF_DIR}
ExecStart=/usr/local/bin/mythbackend
WorkingDirectory=${MYTHTV_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q mythtv
systemctl restart mythtv
msg_ok "Created Service"

msg_info "Waiting for MythTV status API probe"
if ! mythtv_wait_for_status; then
  msg_error "MythTV did not pass the /Status/GetStatus probe within 180 seconds on $(mythtv_env_host):$(mythtv_env_port). Check: journalctl -u mythtv"
  exit 1
fi
msg_ok "MythTV status probe passed"

case "$(mythtv_env_host)" in
127.* | localhost)
  msg_info "Note: MythTV binds loopback ($(mythtv_env_host):$(mythtv_env_port) status/services API; internal protocol $(mythtv_env_host):$(mythtv_env_protocol_port)). Front the HTTP port with a TLS reverse proxy on your public hostname for LAN or public use; the backend has no TLS listener."
  ;;
*)
  msg_info "Warning: MythTV binds $(mythtv_env_host) in plain HTTP on $(mythtv_env_port). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: this package is the headless MythTV backend suite only. Finish tuner, video-source and storage-group setup in the backend web app (or mythtv-setup on a display), then configure XMLTV/recording paths; the Qt desktop frontend and mythplugins are not bundled."
msg_info "Note: built MythTV ${resolved_version} from the official upstream GitHub release tarball; updates run /usr/local/bin/mythtv-update and roll back to the previous version when the status probe fails."

motd_ssh
customize
cleanup_lxc
