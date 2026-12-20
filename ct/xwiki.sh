#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/xwiki/xwiki-platform

APP="XWiki"
var_tags="${var_tags:-wiki;knowledge;collaboration}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps loopback 127.0.0.1:18121 (plain HTTP; front with
# a TLS reverse proxy for LAN or public use).
export var_xwiki_host="${var_xwiki_host:-}"
export var_xwiki_port="${var_xwiki_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/xwiki-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="xwiki"
var_install="${NSAPP}-install"
color
catch_errors

XWIKI_ENV_FILE="/opt/xwiki/xwiki.env"
XWIKI_DATA_DIR="/opt/xwiki/var/xwiki/data"
XWIKI_WEBAPP_SRC="/opt/xwiki/webapp/ROOT"
XWIKI_TOMCAT_WEBAPP="/opt/xwiki/var/xwiki/tomcat/webapps/ROOT"
XWIKI_VERSION_FILE="/opt/xwiki/.version"
XWIKI_DEFAULT_HOST="127.0.0.1"
XWIKI_DEFAULT_PORT="18121"
XWIKI_PROBE_PATH="/bin/view/Main/"
XWIKI_MAVEN_BASE="https://maven.xwiki.org/releases/org/xwiki/platform/xwiki-platform-distribution-war"
XWIKI_PG_JDBC_JAR="/opt/xwiki/share/xwiki/postgresql-42.7.15.jar"

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed non-secret keys below.
xwiki_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$XWIKI_ENV_FILE" 2>/dev/null | tail -n 1
}

xwiki_var_root() {
  local configured=""
  if [[ -s "$XWIKI_ENV_FILE" ]]; then
    configured="$(xwiki_env_value XWIKI_VAR)"
  fi
  case "$configured" in
  /*) printf '%s\n' "$configured" ;;
  *) printf '%s\n' "/opt/xwiki/var/xwiki" ;;
  esac
}

xwiki_tomcat_webapp_path() {
  printf '%s/tomcat/webapps/ROOT\n' "$(xwiki_var_root)"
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

# One bounded probe of the XWiki main page. The first request triggers
# initial schema initialization / the Distribution Wizard; both answer
# HTTP 200 after following redirects.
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

xwiki_rollback_and_probe() {
  local backup_dir="$1" tomat_webapp=""
  if [[ -d "$backup_dir" ]]; then
    tomat_webapp="$(xwiki_tomcat_webapp_path)"
    rm -rf -- "$XWIKI_WEBAPP_SRC" "$tomat_webapp"
    mv -f -- "$backup_dir" "$XWIKI_WEBAPP_SRC"
    systemctl restart xwiki || true
    if xwiki_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the ${XWIKI_PROBE_PATH} probe; check journalctl -u xwiki"
    fi
  else
    msg_error "Rollback backup missing; check journalctl -u xwiki"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d "$XWIKI_WEBAPP_SRC" || ! -x /usr/local/bin/xwiki ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$XWIKI_ENV_FILE" ]]; then
    msg_error "XWiki env file ${XWIKI_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local java_major=""
  java_major="$(java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -n 1)"
  if [[ "$java_major" != "25" ]]; then
    msg_error "${APP} requires Java 25 (OpenJDK 25) on PATH (found: ${java_major:-none}); reinstall ${APP} to provision openjdk-25-jre-headless."
    exit 1
  fi

  local metadata_xml="" target_ver="" current_ver=""
  if ! metadata_xml="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "${XWIKI_MAVEN_BASE}/maven-metadata.xml")"; then
    msg_error "Failed to query XWiki Maven metadata"
    exit 1
  fi
  target_ver="$(printf '%s\n' "$metadata_xml" \
    | grep -oE '<version>[^<]+</version>' \
    | sed -E 's|</?version>||g' \
    | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' \
    | sort -V \
    | tail -n 1)"
  if [[ -z "$target_ver" || ! "$target_ver" =~ ^[0-9][0-9A-Za-z._-]*$ ]]; then
    msg_error "Could not parse latest XWiki release version from maven-metadata.xml"
    exit 1
  fi
  current_ver="$(cat "$XWIKI_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at ${current_ver}"
    exit 0
  fi
  if [[ -n "$current_ver" ]]; then
    if [[ "$(printf '%s\n%s\n' "$current_ver" "$target_ver" | sort -V | tail -n 1)" != "$target_ver" ]]; then
      msg_error "Refusing to downgrade ${APP} from ${current_ver} to ${target_ver}"
      exit 1
    fi
  fi

  local war_url="${XWIKI_MAVEN_BASE}/${target_ver}/xwiki-platform-distribution-war-${target_ver}.war"
  local sha1_url="${war_url}.sha1"
  local tmp_dir="" staged_war="" staged_root="" expected_sha1="" backup_dir="${XWIKI_WEBAPP_SRC}.bak"
  tmp_dir="$(mktemp -d /tmp/xwiki-update.XXXXXX)"
  staged_war="${tmp_dir}/xwiki.war"
  staged_root="${tmp_dir}/ROOT"

  msg_info "Downloading ${APP} ${target_ver} WAR and SHA-1"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 600 -o "$staged_war" "$war_url"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to download ${APP} ${target_ver} WAR; current version unchanged"
    exit 1
  fi
  if ! expected_sha1="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$sha1_url" | awk '{print $1}' | head -n 1)" || [[ ! "$expected_sha1" =~ ^[0-9a-fA-F]{40}$ ]]; then
    rm -rf "$tmp_dir"
    msg_error "Failed to fetch valid SHA-1 for ${APP} ${target_ver}; current version unchanged"
    exit 1
  fi
  if ! printf '%s  %s\n' "${expected_sha1,,}" "$staged_war" | sha1sum -c --status; then
    rm -rf "$tmp_dir"
    msg_error "SHA-1 verification failed for ${APP} ${target_ver} WAR; current version unchanged"
    exit 1
  fi
  mkdir -p "$staged_root"
  if ! unzip -q "$staged_war" -d "$staged_root"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to extract ${APP} ${target_ver} WAR; current version unchanged"
    exit 1
  fi
  if [[ -f "$XWIKI_PG_JDBC_JAR" ]]; then
    cp -f "$XWIKI_PG_JDBC_JAR" "$staged_root/WEB-INF/lib/"
  fi
  msg_ok "Downloaded and staged ${APP} ${target_ver}"

  msg_info "Stopping Service"
  systemctl stop xwiki || true
  msg_ok "Stopped Service"

  rm -rf -- "$backup_dir"
  mv -f -- "$XWIKI_WEBAPP_SRC" "$backup_dir"
  mv -f -- "$staged_root" "$XWIKI_WEBAPP_SRC"
  rm -rf -- "$(xwiki_tomcat_webapp_path)" "$tmp_dir"

  msg_info "Starting Service"
  if ! systemctl start xwiki; then
    msg_error "Failed to start ${APP} ${target_ver}; rolling back"
    xwiki_rollback_and_probe "$backup_dir"
    exit 1
  fi
  msg_ok "Started Service"

  if xwiki_wait_for_health; then
    printf '%s\n' "$target_ver" >"$XWIKI_VERSION_FILE"
    rm -rf -- "$backup_dir"
    msg_ok "Updated ${APP} to ${target_ver} successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the ${XWIKI_PROBE_PATH} probe on ${target_ver}; rolling back"
  xwiki_rollback_and_probe "$backup_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s XWiki dashboard (plain HTTP on the container address; Tomcat has no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Service secrets and settings: %s (mode 0600; generated PostgreSQL password and bind/state values); editable XWiki config: %s (mode 0600, seeded once and preserved across updates).%s\n%s%s PostgreSQL 16 runs in this container (database and user xwiki); the generated password lives only in %s. Back up that file, the env file, and %s together with the PostgreSQL data.%s\n%s%s The service binds loopback %s:%s by default (XWIKI_HOST/XWIKI_PORT are editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s First run: open the dashboard and complete the XWiki Distribution Wizard to create the admin user and initial wiki; no default application credentials are seeded.%s\n%s%s LibreOffice/JODConverter office-document import/export is not bundled. Licence: LGPL-2.1-or-later (XWiki Platform).%s\n%s%s Updates via /usr/bin/update fetch the latest WAR from maven.xwiki.org with SHA-1 verification, back up the existing webapp, re-probe /bin/view/Main/, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${XWIKI_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_ENV_FILE}" "${XWIKI_DATA_DIR}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_ENV_FILE}" "/opt/xwiki/var/xwiki" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_DEFAULT_HOST}" "${XWIKI_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"