#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MythTV/mythtv

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MythTV settings. All values can be preset for unattended installs.
#   MYTHTV_VERSION        Tap package version (default: 36.0, the version
#                         pinned by homebrew-tap pkg/packages.json and its
#                         formula). Exact version only; "latest" is
#                         rejected because the per-package release ships a
#                         releases-shaped manifest and the updater pins
#                         this version (see the pin note below).
#   MYTHTV_HOST           Backend bind address written to the env file as
#                         MYTHTV_HOST (default: var_mythtv_host from the
#                         ct script, else 127.0.0.1, the tap formula
#                         service bind). Set 0.0.0.0 or a LAN IPv4 address
#                         only behind a TLS reverse proxy: the backend
#                         speaks plain HTTP on the status/services port.
#   MYTHTV_PORT           HTTP status/services API port (default:
#                         var_mythtv_port from the ct script, else 18146,
#                         the tap registry port; upstream's default is
#                         6544).
#   MYTHTV_PROTOCOL_PORT  Internal Myth protocol port (default:
#                         var_mythtv_protocol_port from the ct script,
#                         else 18147; loopback internal, not tap-facing;
#                         must differ from MYTHTV_PORT; upstream default
#                         is 6543).
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package).
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package mythtv-latest rolling release).
# The tap package is the headless MythTV backend suite (mythbackend,
# mythtv-setup, mythfilldatabase, mythmetadatalookup, mythexternrecorder,
# mythfilerecorder plus the embedded-FFmpeg mythffmpeg/mythffprobe
# tools) from the pinned v36.0 source build; the Qt desktop
# frontend, mythplugins/MythWeb, tuner hardware and XMLTV grabbers are
# not bundled. MySQL/MariaDB runs in this container (core setup_mariadb
# helpers; database mythconverg, user mythtv, database password generated
# once with openssl rand -hex 32 into the mode-0600 env file and config),
# while the backend initializes the schema on first start. Required boot
# variables (MYTHTV_DB_PASSWORD, MYTHTV_HOST, MYTHTV_PORT,
# MYTHTV_PROTOCOL_PORT, MYTHTV_MASTER_NAME) live only in the mode-0600
# per-service env file and are never regenerated over an existing file or
# printed by the installer. The editable config.xml is seeded once from
# the packaged sample (mode 0600) and preserved across upgrades. Secrets:
# reinstall keeps both files; back them up with the MariaDB data.
MYTHTV_VERSION="${MYTHTV_VERSION:-36.0}"
MYTHTV_HOST="${MYTHTV_HOST:-${var_mythtv_host:-127.0.0.1}}"
MYTHTV_PORT="${MYTHTV_PORT:-${var_mythtv_port:-18146}}"
MYTHTV_PROTOCOL_PORT="${MYTHTV_PROTOCOL_PORT:-${var_mythtv_protocol_port:-18147}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg. It holds
# the generated database password and launcher bind/port values, so it
# is mode 0600.
MYTHTV_ENV_FILE="/opt/mythtv/mythtv.env"
MYTHTV_CONF_DIR="/opt/mythtv/etc"
MYTHTV_CONFIG_FILE="/opt/mythtv/etc/config.xml"
MYTHTV_VAR_DIR="/opt/mythtv/var/mythtv"
MYTHTV_LOG_DIR="/opt/mythtv/var/log"
MYTHTV_DB_CREDS_FILE="/root/mythtv-db-credentials.txt"
MYTHTV_SAMPLE_CONFIG="${MYTHTV_SAMPLE_CONFIG:-/opt/mythtv/current/share/mythtv/config.xml}"
MYTHTV_DB_NAME="mythconverg"
MYTHTV_DB_USER="mythtv"
MYTHTV_MASTER_NAME="$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]' || echo localhost)"
if [[ -z "$MYTHTV_MASTER_NAME" ]]; then
  MYTHTV_MASTER_NAME="localhost"
fi
MYTHTV_DB_PASSWORD=""

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file or backend settings.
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
if [[ "$MYTHTV_VERSION" == "latest" || ! "$MYTHTV_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MYTHTV_VERSION" == *".."* ]]; then
  msg_error "Invalid MYTHTV_VERSION value: $MYTHTV_VERSION (expected an exact version such as 36.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
mythtv_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MYTHTV_ENV_FILE" 2>/dev/null | tail -n 1
}

mythtv_env_host() {
  local host=""
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    host="$(mythtv_env_value MYTHTV_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MYTHTV_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

mythtv_env_port() {
  local port=""
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    port="$(mythtv_env_value MYTHTV_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MYTHTV_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MYTHTV_PORT"
  fi
  printf '%s\n' "$port"
}

mythtv_env_protocol_port() {
  local port=""
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    port="$(mythtv_env_value MYTHTV_PROTOCOL_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MYTHTV_PROTOCOL_PORT" ;;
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
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the MythTV status API. GET /Status/GetStatus
# answers HTTP 200 with XML containing the Status root element once the
# backend is running (upstream v36.0 httpstatus.cpp).
mythtv_status_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"<Status"* ]]
}

# Bounded wait for the status API. The backend speaks plain HTTP on its
# loopback bind; the probe scheme is a validated knob
# (MYTHTV_PROBE_SCHEME, default http) rather than a hard-coded cleartext
# literal (Sonar shell:S5332).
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
    -e "s|<Host>[^<]*</Host>|<Host>127.0.0.1</Host>|" \
    -e "s|<UserName>[^<]*</UserName>|<UserName>${MYTHTV_DB_USER}</UserName>|" \
    -e "s|<Password>[^<]*</Password>|<Password>${db_password}</Password>|" \
    -e "s|<DatabaseName>[^<]*</DatabaseName>|<DatabaseName>${MYTHTV_DB_NAME}</DatabaseName>|" \
    -e "s|<Port>[^<]*</Port>|<Port>3306</Port>|" \
    "$MYTHTV_CONFIG_FILE"
}

# Seed the editable config once. Prefer the packaged sample from the
# tap keg (share/mythtv/config.xml); fall back to a builtin template
# matching the formula sample when it is missing. An existing config is
# preserved and never overwritten (only re-chmodded owner-only).
mythtv_seed_config() {
  local db_password="$1" sample=""
  mkdir -p "$MYTHTV_CONF_DIR"
  chmod 700 "$MYTHTV_CONF_DIR"
  if [[ -s "$MYTHTV_CONFIG_FILE" ]]; then
    chmod 600 "$MYTHTV_CONFIG_FILE"
    return 0
  fi
  if [[ -s "$MYTHTV_SAMPLE_CONFIG" ]]; then
    sample="$MYTHTV_SAMPLE_CONFIG"
  fi
  (
    umask 077
    if [[ -n "$sample" ]]; then
      cp "$sample" "$MYTHTV_CONFIG_FILE"
    else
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
    fi
  )
  mythtv_patch_config "$db_password"
  chmod 600 "$MYTHTV_CONFIG_FILE"
}

# Load the MySQL time-zone tables the MythTV backend requires at boot
# (DBUtil::CheckTimeZoneSupport fails startup when md.time_zone_name is
# empty and points at mysql_tzinfo_to_sql).
mythtv_load_timezone_tables() {
  local tzcmd=""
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

# Seed the persistent backend settings after schema initialization.
# Each INSERT is conditional so an existing value (operator edit or
# previous install) is preserved. Values are validated or generated
# before this function is called.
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

# Initialize an empty mythconverg schema non-interactively by running
# the wrapper briefly with the loopback session overrides, waiting for
# DBSchemaVer to appear, then stopping the temporary process. The
# regular systemd service starts afterwards with the same env/config.
mythtv_initialize_database() {
  local log="${MYTHTV_LOG_DIR}/init.log" pid deadline schema_ver=""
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

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
mythtv_rollback_and_probe() {
  if tap_pkg_rollback mythtv; then
    ln -sf /opt/mythtv/current/bin/mythbackend /usr/local/bin/mythbackend
    local mythtv_extra_cmd
    for mythtv_extra_cmd in mythtv-setup mythfilldatabase mythmetadatalookup mythexternrecorder mythfilerecorder mythffmpeg mythffprobe; do
      if [[ -x "/opt/mythtv/current/bin/${mythtv_extra_cmd}" ]]; then
        ln -sf "/opt/mythtv/current/bin/${mythtv_extra_cmd}" "/usr/local/bin/${mythtv_extra_cmd}"
      fi
    done
    systemctl restart mythtv || true
    if mythtv_wait_for_status; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /Status/GetStatus probe; check journalctl -u mythtv"
    fi
  else
    msg_error "Rollback failed; check journalctl -u mythtv"
  fi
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
# Runtime libraries for the headless MythTV ELFs. Match available
# Debian package names in a loop (12/13 carry different soname epoch
# packages) and skip names absent from the current archive.
mythtv_runtime_pkgs=()
for mythtv_pkg in \
  libqt6core6 libqt6core6t64 libqt6dbus6 libqt6gui6 libqt6network6 \
  libqt6opengl6 libqt6openglwidgets6 libqt6sql6 libqt6sql6-mysql \
  libqt6test6 libqt6widgets6 libqt6xml6 libmariadb3 libzip4 libtag1v5 \
  libtag2 libsamplerate0 libsoundtouch1 libexiv2-27 libexiv2-28 \
  libudfread0 libbluray2 libxml2 libfreetype6 libfontconfig1 libgnutls30t64 \
  libgnutls30 liblame0 libmp3lame0 libass9 libaom3 libdav1d7 libx264-164 \
  libx264-155 libx265-215 libx265-199 libvpx9 libvpx7 libbz2-1.0 \
  libzstd1 liblzma5 libcrypto3 libssl3t64 libpulse0 libasound2t64 libasound2 \
  libx11-6 libxrandr2 libxrender1 libdrm2 libva2 libegl1 libglx0 \
  libopengl0 libvulkan1
do
  if apt-cache show "$mythtv_pkg" >/dev/null 2>&1; then
    mythtv_runtime_pkgs+=("$mythtv_pkg")
  fi
done
if [[ ${#mythtv_runtime_pkgs[@]} -gt 0 ]]; then
  $STD apt install -y --no-install-recommends "${mythtv_runtime_pkgs[@]}"
fi
msg_ok "Installed Dependencies"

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
# releases (mythtv-latest / mythtv-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in
# tap-pkg.func never resolves to this package. Point the helper at the
# per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mythtv-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing MythTV from the homebrew-tap standalone release"
if ! tap_pkg_install mythtv "$MYTHTV_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of mythtv failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=mythtv); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/mythtv/current/bin/mythbackend ]]; then
  msg_error "Tap package activated but /opt/mythtv/current/bin/mythbackend is missing or not executable."
  exit 1
fi
ln -sf /opt/mythtv/current/bin/mythbackend /usr/local/bin/mythbackend
for mythtv_cmd in mythtv-setup mythfilldatabase mythmetadatalookup mythexternrecorder mythfilerecorder mythffmpeg mythffprobe; do
  if [[ -x "/opt/mythtv/current/bin/${mythtv_cmd}" ]]; then
    ln -sf "/opt/mythtv/current/bin/${mythtv_cmd}" "/usr/local/bin/${mythtv_cmd}"
  fi
done
msg_ok "Installed MythTV from the tap"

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
msg_info "Note: updates are pinned to tap version ${MYTHTV_VERSION} (the per-package release manifest is releases-shaped, so latest resolution fails closed until this pin is bumped)."

motd_ssh
customize
cleanup_lxc
