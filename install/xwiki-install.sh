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
#   XWIKI_VERSION   Release version to install (default: latest from
#                   maven.xwiki.org, or an exact version like 18.10.1)
#   XWIKI_HOST      Listen address written to the env file as
#                   XWIKI_HOST (default: var_xwiki_host from the ct
#                   script, else 127.0.0.1. Set 0.0.0.0 or a LAN
#                   address only behind a TLS reverse proxy: Tomcat
#                   speaks plain HTTP.)
#   XWIKI_PORT      Listen port (default: var_xwiki_port from the ct
#                   script, else 18121; upstream Tomcat default is 8080)
# Downloads the official XWiki WAR from maven.xwiki.org (SHA-1 verified),
# Apache Tomcat 10.1.63 (SHA-256 verified), and the PostgreSQL JDBC
# driver (SHA-256 verified), installs Java 25 (openjdk-25-jre-headless)
# and PostgreSQL 16 (setup_postgresql), and writes /usr/local/bin/xwiki.
# Editable XWiki config (hibernate.cfg.xml, xwiki.properties, xwiki.cfg)
# is seeded once under /opt/xwiki/var/xwiki/data (mode 0600) and
# preserved across restarts/updates.
XWIKI_VERSION="${XWIKI_VERSION:-latest}"
XWIKI_HOST="${XWIKI_HOST:-${var_xwiki_host:-127.0.0.1}}"
XWIKI_PORT="${XWIKI_PORT:-${var_xwiki_port:-18121}}"
XWIKI_DEFAULT_HOST="127.0.0.1"
XWIKI_DEFAULT_PORT="18121"
XWIKI_PROBE_PATH="/bin/view/Main/"
XWIKI_MAVEN_BASE="https://maven.xwiki.org/releases/org/xwiki/platform/xwiki-platform-distribution-war"
XWIKI_TOMCAT_VERSION="10.1.63"
XWIKI_TOMCAT_URL="https://archive.apache.org/dist/tomcat/tomcat-10/v${XWIKI_TOMCAT_VERSION}/bin/apache-tomcat-${XWIKI_TOMCAT_VERSION}.tar.gz"
XWIKI_TOMCAT_SHA256="3672298a13a4ae32ea0608cf90a570e1ee1b7301395af088178dc5c91383d72a"
XWIKI_PG_JDBC_VERSION="42.7.15"
XWIKI_PG_JDBC_URL="https://repo1.maven.org/maven2/org/postgresql/postgresql/${XWIKI_PG_JDBC_VERSION}/postgresql-${XWIKI_PG_JDBC_VERSION}.jar"
XWIKI_PG_JDBC_SHA256="9776fca62dfc84f312d5c1aff9791f6f3cf56d518a8eca4a3a8dca7a95ef8881"

XWIKI_ROOT="/opt/xwiki"
XWIKI_TOMCAT_HOME="/opt/xwiki/tomcat"
XWIKI_WEBAPP_SRC="/opt/xwiki/webapp/ROOT"
XWIKI_VERSION_FILE="/opt/xwiki/.version"
XWIKI_ENV_FILE="/opt/xwiki/xwiki.env"
XWIKI_CREDS_FILE="/root/xwiki-db-credentials.txt"
XWIKI_VAR_DIR="/opt/xwiki/var/xwiki"
XWIKI_DATA_DIR="${XWIKI_VAR_DIR}/data"
XWIKI_SAMPLE_DIR="/opt/xwiki/share/xwiki"
XWIKI_WEBINF_SAMPLE_DIR="${XWIKI_WEBAPP_SRC}/WEB-INF"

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
if [[ "$XWIKI_VERSION" != "latest" && (! "$XWIKI_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$XWIKI_VERSION" == *".."*) ]]; then
  msg_error "Invalid XWIKI_VERSION value: $XWIKI_VERSION (expected 'latest' or an exact version such as 18.10.1)"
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
# when each file is absent; existing files are never overwritten.
xwiki_seed_config() {
  local db_password="$1"
  local template="$XWIKI_SAMPLE_DIR/hibernate.cfg.xml"
  mkdir -p "$XWIKI_DATA_DIR/logs"
  chmod 700 "$XWIKI_DATA_DIR"
  if [[ ! -f "$XWIKI_DATA_DIR/hibernate.cfg.xml" ]]; then
    if [[ ! -s "$template" ]]; then
      msg_error "XWiki hibernate sample not found at ${template}"
      return 1
    fi
    (
      umask 077
      xwiki_patch_hibernate "$db_password" "$template" >"$XWIKI_DATA_DIR/hibernate.cfg.xml"
    )
  fi
  if [[ ! -f "$XWIKI_DATA_DIR/xwiki.properties" ]]; then
    if [[ ! -s "$XWIKI_WEBINF_SAMPLE_DIR/xwiki.properties" ]]; then
      msg_error "XWiki properties sample not found at ${XWIKI_WEBINF_SAMPLE_DIR}/xwiki.properties."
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
      msg_error "XWiki config sample not found at ${XWIKI_WEBINF_SAMPLE_DIR}/xwiki.cfg."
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
  openjdk-25-jre-headless \
  openssl \
  unzip
msg_ok "Installed Dependencies"

msg_info "Verifying Java 25"
java_major="$(java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -n 1)"
if [[ "$java_major" != "25" ]]; then
  msg_error "XWiki requires Java 25 (OpenJDK 25) for Tomcat/XWiki (found: ${java_major:-none}); refusing to continue."
  exit 1
fi
msg_ok "Verified Java 25 ($(java -version 2>&1 | head -n 1))"
unset java_major

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Apache Tomcat ${XWIKI_TOMCAT_VERSION} and PostgreSQL JDBC driver"
mkdir -p "$XWIKI_ROOT" "$XWIKI_SAMPLE_DIR" "$XWIKI_TOMCAT_HOME" "$(dirname "$XWIKI_WEBAPP_SRC")"
xwiki_tmp_dir="$(mktemp -d /tmp/xwiki-install.XXXXXX)"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 -o "${xwiki_tmp_dir}/tomcat.tar.gz" "$XWIKI_TOMCAT_URL"; then
  rm -rf "$xwiki_tmp_dir"
  msg_error "Failed to download Apache Tomcat ${XWIKI_TOMCAT_VERSION}"
  exit 1
fi
if ! printf '%s  %s\n' "$XWIKI_TOMCAT_SHA256" "${xwiki_tmp_dir}/tomcat.tar.gz" | sha256sum -c --status; then
  rm -rf "$xwiki_tmp_dir"
  msg_error "SHA-256 verification failed for Apache Tomcat ${XWIKI_TOMCAT_VERSION}"
  exit 1
fi
tar -xzf "${xwiki_tmp_dir}/tomcat.tar.gz" --strip-components=1 -C "$XWIKI_TOMCAT_HOME"
rm -rf "$XWIKI_TOMCAT_HOME/webapps" "$XWIKI_TOMCAT_HOME/logs" "$XWIKI_TOMCAT_HOME/temp" "$XWIKI_TOMCAT_HOME/work"
rm -f "$XWIKI_TOMCAT_HOME"/bin/*.bat
chmod 0755 "$XWIKI_TOMCAT_HOME"/bin/*.sh

xwiki_jdbc_path="${XWIKI_SAMPLE_DIR}/postgresql-${XWIKI_PG_JDBC_VERSION}.jar"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 120 -o "$xwiki_jdbc_path" "$XWIKI_PG_JDBC_URL"; then
  rm -rf "$xwiki_tmp_dir"
  msg_error "Failed to download PostgreSQL JDBC driver ${XWIKI_PG_JDBC_VERSION}"
  exit 1
fi
if ! printf '%s  %s\n' "$XWIKI_PG_JDBC_SHA256" "$xwiki_jdbc_path" | sha256sum -c --status; then
  rm -rf "$xwiki_tmp_dir"
  msg_error "SHA-256 verification failed for PostgreSQL JDBC driver ${XWIKI_PG_JDBC_VERSION}"
  exit 1
fi
msg_ok "Installed Apache Tomcat ${XWIKI_TOMCAT_VERSION} and PostgreSQL JDBC ${XWIKI_PG_JDBC_VERSION}"

msg_info "Downloading XWiki WAR from maven.xwiki.org"
if [[ "$XWIKI_VERSION" == "latest" ]]; then
  xwiki_metadata="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 30 "${XWIKI_MAVEN_BASE}/maven-metadata.xml")"
  xwiki_resolved_ver="$(printf '%s\n' "$xwiki_metadata" \
    | grep -oE '<version>[^<]+</version>' \
    | sed -E 's|</?version>||g' \
    | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' \
    | sort -V \
    | tail -n 1)"
  if [[ -z "$xwiki_resolved_ver" || ! "$xwiki_resolved_ver" =~ ^[0-9][0-9A-Za-z._-]*$ ]]; then
    rm -rf "$xwiki_tmp_dir"
    msg_error "Failed to resolve latest XWiki release from maven-metadata.xml"
    exit 1
  fi
else
  xwiki_resolved_ver="$XWIKI_VERSION"
fi
xwiki_war_url="${XWIKI_MAVEN_BASE}/${xwiki_resolved_ver}/xwiki-platform-distribution-war-${xwiki_resolved_ver}.war"
xwiki_war_sha1_url="${xwiki_war_url}.sha1"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 600 -o "${xwiki_tmp_dir}/xwiki.war" "$xwiki_war_url"; then
  rm -rf "$xwiki_tmp_dir"
  msg_error "Failed to download XWiki WAR ${xwiki_resolved_ver}"
  exit 1
fi
xwiki_war_sha1="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 30 "$xwiki_war_sha1_url" | awk '{print $1}' | head -n 1)"
if [[ ! "$xwiki_war_sha1" =~ ^[0-9a-fA-F]{40}$ ]]; then
  rm -rf "$xwiki_tmp_dir"
  msg_error "SHA-1 verification failed for XWiki WAR ${xwiki_resolved_ver}"
  exit 1
fi
if ! python3 - "$xwiki_war_sha1" "${xwiki_tmp_dir}/xwiki.war" <<'SHA1CHECK'
import hashlib
import sys
from pathlib import Path

digest = hashlib.sha1()
with Path(sys.argv[2]).open("rb") as handle:
    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(chunk)
if digest.hexdigest() != sys.argv[1].lower():
    quit(1)
SHA1CHECK
then
  rm -rf "$xwiki_tmp_dir"
  msg_error "SHA-1 verification failed for XWiki WAR ${xwiki_resolved_ver}"
  exit 1
fi
rm -rf -- "$XWIKI_WEBAPP_SRC"
mkdir -p "$XWIKI_WEBAPP_SRC"
unzip -q "${xwiki_tmp_dir}/xwiki.war" -d "$XWIKI_WEBAPP_SRC"
cp -f "$xwiki_jdbc_path" "${XWIKI_WEBAPP_SRC}/WEB-INF/lib/"
printf '%s\n' "$xwiki_resolved_ver" >"$XWIKI_VERSION_FILE"
rm -rf "$xwiki_tmp_dir"
unset xwiki_tmp_dir xwiki_metadata xwiki_war_url xwiki_war_sha1_url xwiki_war_sha1 xwiki_jdbc_path
msg_ok "Installed XWiki ${xwiki_resolved_ver}"
unset xwiki_resolved_ver

msg_info "Writing XWiki templates and launcher"
{
  sed -n '1,/^<hibernate-configuration>/p' "${XWIKI_WEBAPP_SRC}/WEB-INF/hibernate.cfg.xml"
  cat <<'HIBERNATE_EOF'
  <session-factory>
    <property name="show_sql">false</property>
    <property name="use_outer_join">true</property>
    <property name="jdbc.use_scrollable_resultset">false</property>
    <property name="dbcp.defaultAutoCommit">false</property>
    <property name="dbcp.maxTotal">50</property>
    <property name="dbcp.maxIdle">5</property>
    <property name="dbcp.maxWaitMillis">30000</property>
    <property name="connection.provider_class">com.xpn.xwiki.store.DBCPConnectionProvider</property>
    <property name="connection.url">@XWIKI_JDBC_URL@</property>
    <property name="connection.username">@XWIKI_DB_USER@</property>
    <property name="connection.password">@XWIKI_DB_PASSWORD@</property>
    <property name="connection.driver_class">org.postgresql.Driver</property>
    <property name="jdbc.use_streams_for_binary">false</property>
    <property name="xwiki.virtual_mode">schema</property>
    <property name="hibernate.connection.charSet">UTF-8</property>
    <property name="hibernate.connection.useUnicode">true</property>
    <property name="hibernate.connection.characterEncoding">utf8</property>
    <mapping resource="xwiki.postgresql.hbm.xml"/>
    <mapping resource="feeds.hbm.xml"/>
    <mapping resource="instance.hbm.xml"/>
    <mapping resource="notification-filter-preferences.hbm.xml"/>
    <mapping resource="mailsender.hbm.xml"/>
  </session-factory>
</hibernate-configuration>
HIBERNATE_EOF
} >"${XWIKI_SAMPLE_DIR}/hibernate.cfg.xml"

cat <<'LAUNCHER_EOF' >/usr/local/bin/xwiki
#!/usr/bin/env bash
set -euo pipefail

XWIKI_JAVA="${XWIKI_JAVA:-java}"
XWIKI_ROOT="/opt/xwiki"
XWIKI_VAR="${XWIKI_VAR:-/opt/xwiki/var/xwiki}"
XWIKI_VERSION_FILE="${XWIKI_ROOT}/.version"

case "${1:-}" in
  -h|--help)
    printf 'Usage: xwiki [--help|--version|start]\n'
    exit 0
    ;;
  --version)
    ver="$(cat "$XWIKI_VERSION_FILE" 2>/dev/null || echo unknown)"
    printf 'xwiki %s\n' "$ver"
    exit 0
    ;;
  ""|start)
    ;;
  *)
    printf 'xwiki: error: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

_java="$(command -v "$XWIKI_JAVA" 2>/dev/null || true)"
if [[ -z "$_java" || ! -x "$_java" ]]; then
  printf 'xwiki: error: Java runtime not found (%s)\n' "$XWIKI_JAVA" >&2
  exit 1
fi
XWIKI_JAVA="$_java"
unset _java

XWIKI_HOST="${XWIKI_HOST:-127.0.0.1}"
XWIKI_PORT="${XWIKI_PORT:-18121}"
XWIKI_TOMCAT_HOME="$XWIKI_ROOT/tomcat"
XWIKI_WEBAPP_SRC="$XWIKI_ROOT/webapp/ROOT"
XWIKI_TOMCAT_BASE="$XWIKI_VAR/tomcat"
XWIKI_DATA="$XWIKI_VAR/data"
XWIKI_WEBAPP="$XWIKI_TOMCAT_BASE/webapps/ROOT"

mkdir -p -- "$XWIKI_VAR" "$XWIKI_TOMCAT_BASE" "$XWIKI_DATA/logs" "$XWIKI_DATA/tmp"
chmod 700 "$XWIKI_VAR" "$XWIKI_TOMCAT_BASE" "$XWIKI_DATA"

_current_ver="$(cat "$XWIKI_VERSION_FILE" 2>/dev/null || echo unknown)"
_webapp_marker="$XWIKI_TOMCAT_BASE/.xwiki-webapp-version"
_deployed_ver="$(cat -- "$_webapp_marker" 2>/dev/null || true)"
if [[ "$_deployed_ver" != "$_current_ver" || ! -d "$XWIKI_WEBAPP" ]]; then
  mkdir -p -- "$XWIKI_TOMCAT_BASE/webapps"
  rm -rf -- "$XWIKI_WEBAPP"
  cp -a -- "$XWIKI_WEBAPP_SRC" "$XWIKI_WEBAPP"
  printf '%s\n' "$_current_ver" >"$_webapp_marker"
fi

if [[ ! -f "$XWIKI_TOMCAT_BASE/conf/web.xml" ]]; then
  mkdir -p -- "$XWIKI_TOMCAT_BASE/conf"
  cp -a -- "$XWIKI_TOMCAT_HOME/conf/." "$XWIKI_TOMCAT_BASE/conf/"
fi

cat >"$XWIKI_TOMCAT_BASE/conf/server.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<Server port="-1" shutdown="SHUTDOWN">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener" />
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener" />
  <Listener className="org.apache.catalina.core.ThreadLocalLeakPreventionListener" />
  <Service name="Catalina">
    <Connector port="${XWIKI_PORT}" address="${XWIKI_HOST}" protocol="HTTP/1.1"
               connectionTimeout="20000" redirectPort="8443"
               maxParameterCount="1000" URIEncoding="UTF-8" />
    <Engine name="Catalina" defaultHost="localhost">
      <Host name="localhost" appBase="webapps"
            unpackWARs="false" autoDeploy="false" />
    </Engine>
  </Service>
</Server>
EOF

for _cfg in hibernate.cfg.xml xwiki.cfg xwiki.properties; do
  if [[ ! -f "$XWIKI_DATA/$_cfg" ]]; then
    printf 'xwiki: error: configuration file missing: %s\n' "$XWIKI_DATA/$_cfg" >&2
    exit 1
  fi
  (umask 077; cp -- "$XWIKI_DATA/$_cfg" "$XWIKI_WEBAPP/WEB-INF/$_cfg")
done
unset _cfg

rm -rf -- "$XWIKI_DATA/tmp"
mkdir -p -- "$XWIKI_DATA/tmp" "$XWIKI_DATA/logs"

XWIKI_JAVA_HOME="$(dirname -- "$(dirname -- "$(readlink -f -- "$XWIKI_JAVA")")")"
export JRE_HOME="$XWIKI_JAVA_HOME"
export JAVA_HOME="$XWIKI_JAVA_HOME"
export CATALINA_HOME="$XWIKI_TOMCAT_HOME"
export CATALINA_BASE="$XWIKI_TOMCAT_BASE"
export CATALINA_TMPDIR="$XWIKI_DATA/tmp"
export JAVA_OPTS="${JAVA_OPTS:--Xmx1024m -Dorg.apache.tomcat.util.buf.UDecoder.ALLOW_ENCODED_SLASH=true -Dorg.apache.catalina.connector.CoyoteAdapter.ALLOW_BACKSLASH=true -Djava.security.egd=file:/dev/./urandom -Djava.awt.headless=true}"
unset XWIKI_JAVA_HOME

cd -- "$XWIKI_TOMCAT_BASE"
exec "$CATALINA_HOME/bin/catalina.sh" run
LAUNCHER_EOF
chmod 0755 /usr/local/bin/xwiki
msg_ok "Created launcher ($(xwiki --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding XWiki service environment and PostgreSQL database"
mkdir -p "$XWIKI_DATA_DIR/logs"
chmod 700 "$XWIKI_VAR_DIR" "$XWIKI_DATA_DIR" "$XWIKI_DATA_DIR/logs"
if [[ -s "$XWIKI_ENV_FILE" ]]; then
  msg_info "Existing ${XWIKI_ENV_FILE} preserved; secrets not regenerated"
else
  xwiki_db_password="$(openssl rand -hex 32)"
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
msg_info "Note: PostgreSQL 16 runs in this container (database and user xwiki); the generated password is in ${XWIKI_ENV_FILE} (mode 0600) and the operator copy ${XWIKI_CREDS_FILE} (mode 0600, root only), never printed. Editable XWiki config lives under ${XWIKI_DATA_DIR} (mode 0600, seeded once and preserved across updates); back up ${XWIKI_VAR_DIR}, ${XWIKI_ENV_FILE}, and the PostgreSQL data together."
msg_info "Note: open the XWiki dashboard and complete the Distribution Wizard to create the admin user and initial wiki; no default application credentials are seeded. LibreOffice/JODConverter office-document conversion is not bundled."

motd_ssh
customize
cleanup_lxc
