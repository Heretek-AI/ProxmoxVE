#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/diskoverdata/diskover-community

APP="Diskover CE"
var_tags="${var_tags:-files;search;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_diskover_ce_host / var_diskover_ce_port before creating the
# container to change the web UI bind; empty keeps the tap formula
# service defaults (loopback 127.0.0.1:18140, plain HTTP).
export var_diskover_ce_host="${var_diskover_ce_host:-}"
export var_diskover_ce_port="${var_diskover_ce_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/diskover-ce-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Diskover CE"
# would otherwise derive diskoverce and miss the hyphenated slug).
NSAPP="diskover-ce"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service environment file outside the versioned tap keg
# (operator-editable, mode 0600). It holds bind/state/ES settings, not
# generated secrets: upstream seeds the fixed web login diskover/darkdata
# in the SQLite database under DISKOVER_CE_VAR and that password must be
# changed immediately after first login.
DISKOVER_CE_ENV_FILE="/opt/diskover-ce/diskover-ce.env"
DISKOVER_CE_DEFAULT_HOST="127.0.0.1"
DISKOVER_CE_DEFAULT_PORT="18140"
DISKOVER_CE_DEFAULT_VERSION="2.3.5"

diskover_ce_env_value() {
  local key="$1" line value=""
  if [[ ! -r "$DISKOVER_CE_ENV_FILE" ]]; then
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=(.*)$ ]]; then
      value="${BASH_REMATCH[1]}"
    fi
  done <"$DISKOVER_CE_ENV_FILE"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  case "$value" in
  \"*\")
    value="${value#\"}"
    value="${value%\"}"
    ;;
  \'*\')
    value="${value#\'}"
    value="${value%\'}"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$value"
}

diskover_port_normalize() {
  local port="$1"
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    return 1
  fi
  # Force base 10 so leading zeroes are not parsed as octal.
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  printf '%s\n' "$port"
}

diskover_ce_config_host() {
  local host=""
  if [[ -s "$DISKOVER_CE_ENV_FILE" ]]; then
    host="$(diskover_ce_env_value DISKOVER_CE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9._-]*)
    host="$DISKOVER_CE_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

diskover_ce_config_port() {
  local port=""
  if [[ -s "$DISKOVER_CE_ENV_FILE" ]]; then
    port="$(diskover_ce_env_value DISKOVER_CE_PORT)"
  fi
  if ! port="$(diskover_port_normalize "$port")"; then
    port="$DISKOVER_CE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
diskover_ce_probe_host() {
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

# One bounded probe of the login page: diskover-web answers GET
# /login.php with HTTP 200 and a page containing "diskover ce" once the
# PHP built-in server is up (the page does not require Elasticsearch).
diskover_ce_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"diskover ce"* ]]
}

diskover_ce_wait_for_site() {
  local host port probe_host deadline probe_url
  host="$(diskover_ce_config_host)"
  port="$(diskover_ce_config_port)"
  probe_host="$(diskover_ce_probe_host "$host")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/login.php"
    ;;
  *)
    probe_url="${probe_host}:${port}/login.php"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if diskover_ce_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (relink, restart, or probe failure).
diskover_ce_rollback_and_probe() {
  if tap_pkg_rollback diskover-ce; then
    ln -sf /opt/diskover-ce/current/bin/diskover-ce /usr/local/bin/diskover-ce
    systemctl restart diskover-ce || true
    if diskover_ce_wait_for_site; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /login.php probe; check journalctl -u diskover-ce"
    fi
  else
    msg_error "Rollback failed; check journalctl -u diskover-ce"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/diskover-ce/current && ! -x /opt/diskover-ce/current/bin/diskover-ce ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$DISKOVER_CE_ENV_FILE" ]]; then
    msg_error "Diskover CE env file ${DISKOVER_CE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (diskover-ce-latest / diskover-ce-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/diskover-ce-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,
  # "latest":...,"releases":{"2.3.5":{"linux-x86_64":{...}}}}), so
  # resolving "latest" finds no entry and fails closed. Keep the pin in
  # step with homebrew-tap pkg/packages.json; a newer tap build is
  # picked up when this script's pin is bumped.
  local version="$DISKOVER_CE_DEFAULT_VERSION"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before="" current_after="" update_activated=0
  current_before=$(readlink /opt/diskover-ce/current 2>/dev/null || true)
  if ! tap_pkg_update diskover-ce "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/diskover-ce/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      diskover_ce_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  current_after=$(readlink /opt/diskover-ce/current 2>/dev/null || true)
  if [[ "$current_after" != "$current_before" ]]; then
    update_activated=1
  fi
  ln -sf /opt/diskover-ce/current/bin/diskover-ce /usr/local/bin/diskover-ce
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart diskover-ce; then
    if [[ "$update_activated" == "1" ]]; then
      msg_error "Failed to restart ${APP} on the updated package; rolling back"
      diskover_ce_rollback_and_probe
    else
      msg_error "Failed to restart ${APP}; current version unchanged, not rolling back"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing PHP sqlite3/curl extension). Probe the
  # login page before reporting success; on failure roll back only if
  # this attempt actually activated a different version, restart the
  # previous version, and probe that too.
  if diskover_ce_wait_for_site; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  if [[ "$update_activated" == "1" ]]; then
    msg_error "${APP} did not pass the /login.php probe on the updated package; rolling back"
    diskover_ce_rollback_and_probe
  else
    msg_error "${APP} did not pass the /login.php probe; current version unchanged, not rolling back"
  fi
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
readonly DISKOVER_CE_ENDPOINT="${IP}:${DISKOVER_CE_DEFAULT_PORT}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Diskover CE web UI (plain HTTP on the container address; the packaged PHP built-in server has no TLS listener configured):%s\n%s%s%s%s%s\n%s%s Config and bind settings: %s (mode 0600); web login database: /opt/diskover-ce/var/diskover-ce/db/diskoverdb.sqlite3 (mode 0600).%s\n%s%s Upstream seeds the fixed default login diskover/darkdata on first request; change it immediately in Settings -> Profile -> Change Password. No generated application secret is required.%s\n%s%s Elasticsearch 8.x runs in this container bound to loopback 127.0.0.1:9200 with security disabled for local single-node use (upstream configuration); see /etc/elasticsearch/elasticsearch.yml. For an external or shared cluster set ES_HOST/ES_PORT/ES_USER/ES_PASS/ES_HTTPS/ES_SSLVERIFICATION in the env file or the web UI Settings and enable Elasticsearch TLS/authentication there.%s\n%s%s Web UI binds loopback 127.0.0.1:18140 by default (DISKOVER_CE_HOST/DISKOVER_CE_PORT in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Scans are one-shot CLI jobs, not a daemon: schedule diskover-ce scan (imported from the tap package) with cron or a systemd timer, for example diskover-ce scan -i diskover-test /path/to/crawl.%s\n%s%s Updates use /usr/bin/update with tap_pkg_update pinned to the exact version %s (the per-package diskover-ce-latest release ships a releases-shaped manifest, so latest resolution fails closed); the env file and SQLite state survive updates outside the versioned keg.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback diskover-ce && systemctl restart diskover-ce%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${DISKOVER_CE_ENDPOINT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${DISKOVER_CE_ENV_FILE}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${DISKOVER_CE_DEFAULT_VERSION}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
