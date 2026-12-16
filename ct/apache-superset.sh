#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/apache/superset

APP="Apache Superset"
var_tags="${var_tags:-analytics;bi;dashboard}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Optional bind overrides, honoured the same way in ct and install:
# empty keeps the tap formula service bind loopback 127.0.0.1:18126
# (plain HTTP; put a TLS reverse proxy in front for non-loopback use).
export var_apache_superset_host="${var_apache_superset_host:-}"
export var_apache_superset_port="${var_apache_superset_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/apache-superset-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Apache Superset"
# would strip the space to apachesuperset and miss the hyphenated slug).
NSAPP="apache-superset"
var_install="${NSAPP}-install"
color
catch_errors

APACHE_SUPERSET_VAR_DIR="/opt/apache-superset/var/apache-superset"
APACHE_SUPERSET_CONFIG_FILE="${APACHE_SUPERSET_VAR_DIR}/superset_config.py"
APACHE_SUPERSET_ENV_FILE="/opt/apache-superset/apache-superset.env"

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed non-secret keys.
apache_superset_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$APACHE_SUPERSET_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind address from the env file (operator-editable after install),
# falling back to the loopback tap formula default when unset or
# malformed.
apache_superset_env_host() {
  local host=""
  if [[ -s "$APACHE_SUPERSET_ENV_FILE" ]]; then
    host="$(apache_superset_env_value SUPERSET_BIND_ADDRESS)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# Port from the env file (operator-editable after install), falling
# back to 18126 when unset or malformed.
apache_superset_env_port() {
  local port=""
  if [[ -s "$APACHE_SUPERSET_ENV_FILE" ]]; then
    port="$(apache_superset_env_value SUPERSET_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18126"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18126"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
apache_superset_probe_host() {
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

# One bounded probe of the upstream health route. Superset's
# superset/views/health.py answers GET /health with HTTP 200 and body
# "OK" once the app is serving (the same route upstream's Docker
# healthcheck uses).
apache_superset_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"OK"* ]]
}

apache_superset_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(apache_superset_probe_host "$(apache_superset_env_host)")"
  port="$(apache_superset_env_port)"
  probe_url="http://${probe_host}:${port}/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if apache_superset_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the packaged Superset CLI against the stable operator config
# outside the versioned tap keg; secrets stay in the mode-0600 file and
# are never printed.
apache_superset_run_cli() {
  SUPERSET_VAR="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_HOME="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_CONFIG_PATH="$APACHE_SUPERSET_CONFIG_FILE" \
    SUPERSET_ENV=production \
    /usr/local/bin/apache-superset "$@"
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (migration, init, restart, or probe failure).
apache_superset_rollback_and_probe() {
  if tap_pkg_rollback apache-superset; then
    ln -sf /opt/apache-superset/current/bin/apache-superset /usr/local/bin/apache-superset
    systemctl restart apache-superset || true
    if apache_superset_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /health probe; check journalctl -u apache-superset"
    fi
  else
    msg_error "Rollback failed; check journalctl -u apache-superset"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/apache-superset/current && ! -x /opt/apache-superset/current/bin/apache-superset ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$APACHE_SUPERSET_ENV_FILE" || ! -s "$APACHE_SUPERSET_CONFIG_FILE" ]]; then
    msg_error "Apache Superset env/config not found (${APACHE_SUPERSET_ENV_FILE}, ${APACHE_SUPERSET_CONFIG_FILE}); reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x /usr/local/bin/apache-superset ]]; then
    msg_error "apache-superset launcher not found at /usr/local/bin/apache-superset; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.12 builds (upstream's Dockerfile
  # pin); the launcher refuses any other minor. Fail before touching
  # the tap package when the runtime no longer matches; reinstalling
  # the LXC re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (apache-superset-latest / apache-superset-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/apache-superset-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"6.1.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="6.1.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/apache-superset/current 2>/dev/null || true)
  if ! tap_pkg_update apache-superset "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/apache-superset/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      apache_superset_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/apache-superset/current/bin/apache-superset /usr/local/bin/apache-superset
  msg_ok "Updated ${APP} package"

  msg_info "Stopping Service"
  # catch_errors stops only the app service, never the bundled
  # PostgreSQL and Redis units.
  systemctl stop apache-superset || true
  msg_ok "Stopped Service"

  msg_info "Applying Apache Superset schema migrations and roles"
  if ! apache_superset_run_cli db upgrade; then
    msg_error "${APP} db upgrade failed on the updated package; rolling back"
    apache_superset_rollback_and_probe
    exit 1
  fi
  if ! apache_superset_run_cli init; then
    msg_error "${APP} init failed on the updated package; rolling back"
    apache_superset_rollback_and_probe
    exit 1
  fi
  msg_ok "Applied Apache Superset schema migrations and roles"

  msg_info "Restarting Service"
  if ! systemctl restart apache-superset; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    apache_superset_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a broken build or missing host dependency). Probe
  # /health before reporting success; on failure roll back, restart the
  # previous version, and probe that too.
  msg_info "Waiting for Apache Superset health probe"
  if apache_superset_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /health probe on the updated package; rolling back"
  apache_superset_rollback_and_probe
  exit 1
}

start
build_container
description

# Footer. The dashboard is described by port only; no clear-text scheme
# literal is emitted here (Sonar S5332), and the preceding line tells
# clients it is plain HTTP with no TLS listener configured.
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Apache Superset dashboard: port 18126 on the container address, plain HTTP (the packaged Gunicorn service has no TLS listener configured).${CL}"
echo -e "${INFO}${YW} Admin credentials were generated randomly at install time and written with the generated PostgreSQL password to /root/apache-superset-credentials.txt (mode 0600, root only, never printed here). Sign in and change the admin password after first use.${CL}"
echo -e "${INFO}${YW} Operator config: /opt/apache-superset/var/apache-superset/superset_config.py (mode 0600; SECRET_KEY, database URI, Redis settings); service env: /opt/apache-superset/apache-superset.env. Keep SECRET_KEY stable across reinstalls because it encrypts stored database credentials, and back up the config and credential files with the PostgreSQL data.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18126 in plain HTTP by default (the tap registry port; upstream's Docker default is all interfaces on port 8088). For LAN or public use, set SUPERSET_BIND_ADDRESS/SUPERSET_PORT in the env file and put your own TLS reverse proxy in front; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Celery worker and beat (alerts/reports, async SQL Lab, thumbnails) are not started by the web service; run apache-superset worker / apache-superset beat with the env file when you need them. Chromium/Chrome for report screenshots and optional third-party database driver extras are not bundled.${CL}"
echo -e "${INFO}${YW} Updates pin the exact tap version 6.1.0 (per-package apache-superset-latest release; its releases-shaped manifest cannot resolve latest) and gate on the web /health probe with automatic rollback. Licence: Apache-2.0 with bundled third-party NOTICE subcomponents (including Inter and Fira Code fonts under SIL OFL-1.1).${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback apache-superset && systemctl restart apache-superset${CL}"
