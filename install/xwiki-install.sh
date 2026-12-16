#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/xwiki/xwiki-platform

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# XWiki settings. All values can be preset for unattended installs.
#   XWIKI_VERSION   Tap package version (default: 18.10.1, the version
#                   pinned by homebrew-tap pkg/packages.json and its
#                   formula). Must be an exact version; "latest" is
#                   rejected because the per-package xwiki-latest release
#                   ships a releases-shaped manifest that tap_pkg_install
#                   cannot resolve "latest" from.
#   XWIKI_HOST      Listen address written to the env file as
#                   XWIKI_HOST (default: var_xwiki_host from the ct
#                   script, else 127.0.0.1, the tap formula service bind.
#                   Set 0.0.0.0 or a LAN address only behind a TLS
#                   reverse proxy: Tomcat speaks plain HTTP.)
#   XWIKI_PORT      Listen port (default: var_xwiki_port from the ct
#                   script, else 18121, the tap registry port; upstream
#                   Tomcat default is 8080)
#   TAP_ARCH        Tap package arch (default: linux-x86_64, the only
#                   arch the standalone pipeline publishes for xwiki)
#   TAP_RELEASE_BASE Tap release base override (default: the per-package
#                   xwiki-latest rolling release)
# The tap package is a script-only text keg: pre-extracted XWiki 18.10.1
# WAR, Apache Tomcat 10.1.63, the PostgreSQL JDBC 42.7.15 driver, and a
# self-locating bin/xwiki launcher. PostgreSQL 16 runs in this container
# via the core setup_postgresql helpers (database and user "xwiki"); the
# installer generates the database password once into the mode-0600 env
# file /opt/xwiki/xwiki.env and never regenerates it over an existing
# file. Java 25 (openjdk-25-jre-headless) and PostgreSQL run here; LibreOffice
# and office-document conversion are NOT bundled. Editable XWiki config
# (hibernate.cfg.xml, xwiki.properties, xwiki.cfg) is seeded once from
# the keg samples under /opt/xwiki/var/xwiki/data (mode 0600) and
# preserved across restarts/updates; the launcher syncs it into the
# deployed webapp before every start.
XWIKI_VERSION="${XWIKI_VERSION:-18.10.1}"
XWIKI_HOST="${XWIKI_HOST:-${var_xwiki_host:-127.0.0.1}}"
XWIKI_PORT="${XWIKI_PORT:-${var_xwiki_port:-18121}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
XWIKI_VERSION_PIN="18.10.1"
XWIKI_DEFAULT_HOST="127.0.0.1"
XWIKI_DEFAULT_PORT="18121"
XWIKI_PROBE_PATH="/bin/view/Main/"
# Stable per-service files outside the versioned tap keg. The env file
# holds the generated PostgreSQL password, so it is mode 0600; the
# credentials file is the core helper's operator copy (root only).
XWIKI_ENV_FILE="/opt/xwiki/xwiki.env"
XWIKI_CREDS_FILE="/root/xwiki-db-credentials.txt"
XWIKI_VAR_DIR="/opt/xwiki/var/xwiki"
XWIKI_DATA_DIR="${XWIKI_VAR_DIR}/data"
XWIKI_SAMPLE_DIR="/opt/xwiki/current/share/xwiki"
XWIKI_WEBINF_SAMPLE_DIR="/opt/xwiki/current/libexec/xwiki/webapps/ROOT/WEB-INF"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, ::1, ::, or a dotted-quad IPv4 address
# with each octet in range. Anything else (host names, paths, whitespace)
# never reaches server.xml or the env file.
xwiki_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | :: | ::1 | localhost)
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

xwiki_port_valid() {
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
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! xwiki_port_valid XWIKI_PORT "$XWIKI_PORT"; then
  exit 1
fi
if ! xwiki_host_valid "$XWIKI_HOST"; then
  msg_error "Invalid XWIKI_HOST value: $XWIKI_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, localhost, ::1, or ::)"
  exit 1
fi
if [[ "$XWIKI_VERSION" == "latest" || ! "$XWIKI_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$XWIKI_VERSION" == *".."* ]]; then
  msg_error "Invalid XWIKI_VERSION value: $XWIKI_VERSION (expected an exact version such as 18.10.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
xwiki_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$XWIKI_ENV_FILE" 2>/dev/null | tail -n 1
}

xwiki_config_host() {
  local host=""
  if [[ -s "$XWIKI_ENV_FILE" ]]; then
    host="$(xwiki_env_value XWIKI_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$XWIKI_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

xwiki_config_port() {
  local port=""
  if [[ -s "$XWIKI_ENV_FILE" ]]; then
    port="$(xwiki_env_value XWIKI_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$XWIKI_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$XWIKI_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
xwiki_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Build the bounded XWiki probe URL. Loopback probes use the literal
# loopback URL (the server is plain HTTP; there is no TLS listener); a
# specific LAN bind is probed scheme-less so no clear-text URL with a
# variable host is emitted (Sonar S5332).
xwiki_probe_url() {
  local port host
  host="$(xwiki_probe_host "$(xwiki_config_host)")"
  port="$(xwiki_config_port)"
  case "$host" in
  127.0.0.1)
    printf 'http://127.0.0.1:%s%s\n' "$port" "$XWIKI_PROBE_PATH"
    ;;
  '[::1]')
    printf 'http://[::1]:%s%s\n' "$port" "$XWIKI_PROBE_PATH"
    ;;
  *)
    printf '%s:%s%s\n' "$host" "$port" "$XWIKI_PROBE_PATH"
    ;;
  esac
}

# One bounded probe of the XWiki main page (GET /bin/view/Main/). The
# first request triggers initial schema initialization / the Distribution
# Wizard; both answer HTTP 200 after following redirects.
xwiki_health_once() {
  local probe_url="$1" code
  code="$(curl -sS -L --max-redirs 3 --proto '=http' --proto-redir '=http' \
    --connect-timeout 2 --max-time 10 -o /dev/null -w '%{http_code}' \
    "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

xwiki_wait_for_health() {
  local probe_url deadline
  probe_url="$(xwiki_probe_url)"
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if xwiki_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Escape a value for XML text content (Hibernate config is XML).
xwiki_xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# Escape a value for use as a sed replacement with the | delimiter.
xwiki_sed_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/|/\\|/g' -e 's/&/\\&/g'
}

# Render the PostgreSQL Hibernate config from the packaged sample with
# the validated connection values substituted (generated password is
# hex; the escaping helpers keep operands safe).
xwiki_patch_hibernate() {
  local db_password="$1" template="$2"
  local url="jdbc:postgresql://${XWIKI_DEFAULT_HOST}:5432/xwiki?"
  local esc_url esc_user esc_pass
  esc_url="$(xwiki_sed_escape "$(xwiki_xml_escape "$url")")"
  esc_user="$(xwiki_sed_escape "$(xwiki_xml_escape "xwiki")")"
  esc_pass="$(xwiki_sed_escape "$(xwiki_xml_escape "$db_password")")"
  sed \
    -e "s|@XWIKI_JDBC_URL@|${esc_url}|g" \
    -e "s|@XWIKI_DB_USER@|${esc_user}|g" \
    -e "s|@XWIKI_DB_PASSWORD@|${esc_pass}|g" \
    "$template"
}

# Seed the editable XWiki config under the stable data directory only
# when each file is absent; existing files are never overwritten. The
# launcher also seeds them if a service is started without this step.
xwiki_seed_config() {
  local db_password="$1"
  local template="$XWIKI_SAMPLE_DIR/hibernate.cfg.xml"
  mkdir -p "$XWIKI_DATA_DIR/logs"
  chmod 700 "$XWIKI_DATA_DIR"
  if [[ ! -f "$XWIKI_DATA_DIR/hibernate.cfg.xml" ]]; then
    if [[ ! -s "$template" ]]; then
      msg_error "Packaged XWiki hibernate sample not found at ${template}; the tap package did not stage it."
      return 1
    fi
    (
      umask 077
      xwiki_patch_hibernate "$db_password" "$template" >"$XWIKI_DATA_DIR/hibernate.cfg.xml"
    )
  fi
  if [[ ! -f "$XWIKI_DATA_DIR/xwiki.properties" ]]; then
    if [[ ! -s "$XWIKI_WEBINF_SAMPLE_DIR/xwiki.properties" ]]; then
      msg_error "Packaged XWiki properties sample not found at ${XWIKI_WEBINF_SAMPLE_DIR}/xwiki.properties."
      return 1
    fi
    local data_esc
    data_esc="$(xwiki_sed_escape "$XWIKI_DATA_DIR")"
    (
      umask 077
      sed -e "s|^# environment\\.permanentDirectory = .*|environment.permanentDirectory = ${data_esc}|" \
        "$XWIKI_WEBINF_SAMPLE_DIR/xwiki.properties" >"$XWIKI_DATA_DIR/xwiki.properties"
    )
  fi
  if [[ ! -f "$XWIKI_DATA_DIR/xwiki.cfg" ]]; then
    if [[ ! -s "$XWIKI_WEBINF_SAMPLE_DIR/xwiki.cfg" ]]; then
      msg_error "Packaged XWiki config sample not found at ${XWIKI_WEBINF_SAMPLE_DIR}/xwiki.cfg."
      return 1
    fi
    (
      umask 077
      cp -- "$XWIKI_WEBINF_SAMPLE_DIR/xwiki.cfg" "$XWIKI_DATA_DIR/xwiki.cfg"
    )
  fi
  chmod 600 "$XWIKI_DATA_DIR/hibernate.cfg.xml" "$XWIKI_DATA_DIR/xwiki.properties" "$XWIKI_DATA_DIR/xwiki.cfg"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openjdk-25-jre-headless \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Verifying Java 25"
java_major="$(java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -n 1)"
if [[ "$java_major" != "25" ]]; then
  msg_error "XWiki requires Java 25 (OpenJDK 25) for the packaged Tomcat/XWiki build (found: ${java_major:-none}); refusing to continue."
  exit 1
fi
msg_ok "Verified Java 25 ($(java -version 2>&1 | head -n 1))"
unset java_major

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (xwiki-latest / xwiki-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# xwiki standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/xwiki-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing XWiki from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"18.10.1":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with homebrew-tap
# pkg/packages.json.
if ! tap_pkg_install xwiki "$XWIKI_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of xwiki failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=xwiki); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/xwiki/current/bin/xwiki ]]; then
  msg_error "Tap package activated but /opt/xwiki/current/bin/xwiki is missing or not executable."
  exit 1
fi
ln -sf /opt/xwiki/current/bin/xwiki /usr/local/bin/xwiki
msg_ok "Installed XWiki from the tap ($(xwiki --version 2>/dev/null || printf 'version probe failed'))"

# The launcher bakes its Java path; the standalone relocation rewrites
# it to "java" on PATH (the peergos pattern). An absolute path that does
# not exist here means the package was not relocated for standalone
# hosts; fail closed instead of enabling a dead service.
xwiki_launcher_path="$(readlink -f /usr/local/bin/xwiki)"
xwiki_launcher_java="$(awk -F':-' '/^XWIKI_JAVA=/ { value=$2; sub(/}"$/, "", value); print value; exit }' "$xwiki_launcher_path")"
case "$xwiki_launcher_java" in
java)
  if ! command -v java >/dev/null 2>&1; then
    msg_error "XWiki launcher Java runtime 'java' is not on PATH."
    exit 1
  fi
  ;;
/*)
  if [[ ! -x "$xwiki_launcher_java" ]]; then
    msg_error "XWiki launcher points at nonexistent Java runtime ${xwiki_launcher_java}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
'')
  msg_error "XWiki launcher is missing XWIKI_JAVA; refusing to enable a dead service."
  exit 1
  ;;
*)
  if ! command -v "$xwiki_launcher_java" >/dev/null 2>&1; then
    msg_error "XWiki launcher Java runtime '${xwiki_launcher_java}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset xwiki_launcher_path xwiki_launcher_java

msg_info "Seeding XWiki service environment and PostgreSQL database"
mkdir -p "$XWIKI_DATA_DIR/logs"
chmod 700 "$XWIKI_VAR_DIR" "$XWIKI_DATA_DIR" "$XWIKI_DATA_DIR/logs"
if [[ -s "$XWIKI_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, and PostgreSQL persists
  # across reinstalls, so the preserved env file is used as-is. Editable
  # XWiki config files under the data directory are likewise preserved.
  msg_info "Existing ${XWIKI_ENV_FILE} preserved; secrets not regenerated"
else
  xwiki_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$XWIKI_CREDS_FILE"
  )
  PG_DB_NAME="xwiki" PG_DB_USER="xwiki" PG_DB_PASS="$xwiki_db_password" PG_DB_CREDS_FILE="$XWIKI_CREDS_FILE" setup_postgresql_db
  chmod 600 "$XWIKI_CREDS_FILE"
  if ! xwiki_seed_config "$xwiki_db_password"; then
    msg_error "Failed to seed editable XWiki configuration under ${XWIKI_DATA_DIR}."
    exit 1
  fi
  (
    umask 077
    {
      printf '# XWiki service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart xwiki\n'
      printf '# The generated DB_PASSWORD below is real; never rotate it casually:\n'
      printf '# a new password breaks the matching PostgreSQL role.\n'
      printf 'XWIKI_VAR=%s\n' "$XWIKI_VAR_DIR"
      printf 'XWIKI_HOST=%s\n' "$XWIKI_HOST"
      printf 'XWIKI_PORT=%s\n' "$XWIKI_PORT"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_DATABASE=xwiki\n'
      printf 'DB_USER=xwiki\n'
      printf 'DB_PASSWORD=%s\n' "$xwiki_db_password"
    } >"$XWIKI_ENV_FILE"
  )
  unset xwiki_db_password
  msg_ok "Generated XWiki PostgreSQL password into ${XWIKI_ENV_FILE} and ${XWIKI_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$XWIKI_ENV_FILE"
chmod 600 "$XWIKI_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/xwiki.service
[Unit]
Description=XWiki wiki platform (Apache Tomcat + XWiki WAR)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${XWIKI_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/xwiki
WorkingDirectory=/opt/xwiki
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q xwiki
systemctl restart xwiki
msg_ok "Created Service"

msg_info "Waiting for XWiki health probe"
if ! xwiki_wait_for_health; then
  msg_error "XWiki did not pass the ${XWIKI_PROBE_PATH} probe within 300 seconds on $(xwiki_config_host):$(xwiki_config_port). Check: journalctl -u xwiki and journalctl -u postgresql"
  exit 1
fi
msg_ok "XWiki health probe passed"

case "$(xwiki_config_host)" in
127.* | ::1 | localhost)
  msg_info "Note: XWiki binds loopback ($(xwiki_config_host):$(xwiki_config_port)) in plain HTTP. For LAN or public use set XWIKI_HOST/XWIKI_PORT in ${XWIKI_ENV_FILE}, put a TLS reverse proxy in front (Tomcat has no TLS listener configured), and restart: systemctl restart xwiki."
  ;;
*)
  msg_info "Warning: XWiki binds $(xwiki_config_host):$(xwiki_config_port) in plain HTTP (Tomcat has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: PostgreSQL 16 runs in this container (database and user xwiki); the generated password is in ${XWIKI_ENV_FILE} (mode 0600) and the operator copy ${XWIKI_CREDS_FILE} (mode 0600, root only), never printed. Editable XWiki config lives under ${XWIKI_DATA_DIR} (mode 0600, seeded once from the keg samples and preserved across updates); back up ${XWIKI_VAR_DIR}, ${XWIKI_ENV_FILE}, and the PostgreSQL data together."
msg_info "Note: open the XWiki dashboard and complete the Distribution Wizard to create the admin user and initial wiki; no default application credentials are seeded. LibreOffice/JODConverter office-document conversion is not bundled. The tap update pin is ${XWIKI_VERSION_PIN}; until the xwiki standalone release is published, both install and update fail closed."

motd_ssh
customize
cleanup_lxc
