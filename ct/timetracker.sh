#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DRYTRIX/TimeTracker

APP="TimeTracker"
var_tags="${var_tags:-productivity;time-tracking;invoicing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# The packaged launcher patches upstream's gunicorn bind to loopback
# 127.0.0.1, so the host override is validated as loopback-only
# (127.0.0.1 or localhost); front non-loopback access with a TLS reverse
# proxy. The port override changes the service PORT (default 18060, the
# tap registry port; upstream Docker default is 8080).
export var_timetracker_host="${var_timetracker_host:-}"
export var_timetracker_port="${var_timetracker_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/timetracker-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="timetracker"
var_install="${NSAPP}-install"
color
catch_errors

readonly TIMETRACKER_DEFAULT_PORT="18060"
# Stable per-service env file outside the versioned tap keg (mirrors the
# formula's brew-services timetracker.env, but survives 'current' swaps).
# It holds the generated SECRET_KEY, so it is mode 0600.
TIMETRACKER_ENV_FILE="/opt/timetracker/timetracker.env"

timetracker_env_value() {
  local key="$1"
  if [[ -s "$TIMETRACKER_ENV_FILE" ]]; then
    sed -n "s/^${key}=//p" "$TIMETRACKER_ENV_FILE" 2>/dev/null | tail -n 1
  fi
}

timetracker_host_valid() {
  local host="$1"
  case "$host" in
  127.0.0.1 | localhost)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

timetracker_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

# Loopback host from the per-service env file (operator-editable),
# falling back to the tap formula service bind 127.0.0.1 when unset or
# malformed. The packaged launcher binds 127.0.0.1 only.
timetracker_config_host() {
  local host=""
  host="$(timetracker_env_value TIMETRACKER_HOST)"
  if ! timetracker_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

timetracker_config_port() {
  local port=""
  port="$(timetracker_env_value PORT)"
  if ! timetracker_port_valid "$port"; then
    port="${TIMETRACKER_DEFAULT_PORT:-18060}"
  fi
  printf '%s\n' "$port"
}

# Probe host for the validated loopback bind: localhost resolves to
# 127.0.0.1 just like the launcher's literal loopback bind.
timetracker_probe_host() {
  local host="$1"
  case "$host" in
  localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream readiness route. The tap README
# documents GET /_ready on the launcher port as the readiness endpoint;
# it answers HTTP 200 once the app, migrations and seeded admin/settings
# are serving.
timetracker_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

timetracker_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(timetracker_probe_host "$(timetracker_config_host)")"
  port="$(timetracker_config_port)"
  probe_url="http://${probe_host}:${port}/_ready"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if timetracker_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after activation
# (restart or probe failure).
timetracker_rollback_and_probe() {
  if tap_pkg_rollback timetracker; then
    ln -sf /opt/timetracker/current/bin/timetracker /usr/local/bin/timetracker
    systemctl restart timetracker || true
    if timetracker_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /_ready probe; check journalctl -u timetracker"
    fi
  else
    msg_error "Rollback failed; check journalctl -u timetracker"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/timetracker/current && ! -x /opt/timetracker/current/bin/timetracker ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$TIMETRACKER_ENV_FILE" ]]; then
    msg_error "TimeTracker env file ${TIMETRACKER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (timetracker-latest / timetracker-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/timetracker-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"5.24.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap Formula/timetracker.rb (v5.24.0) and pkg/packages.json
  # once a standalone package entry exists; a newer tap build is picked
  # up when this script's pin is bumped.
  local version="5.24.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/timetracker/current 2>/dev/null || true)
  if ! tap_pkg_update timetracker "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/timetracker/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      timetracker_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/timetracker/current/bin/timetracker /usr/local/bin/timetracker
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart timetracker; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    timetracker_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example an unrelocated venv python or missing host library).
  # Probe the readiness route before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if timetracker_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /_ready probe on the updated package; rolling back"
  timetracker_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo so no
# repeated empty literal is emitted per line (Sonar shell:S1192). The
# dashboard address is printed scheme-less; the preceding line tells
# clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
TIMETRACKER_PORT="$(timetracker_config_port)"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s TimeTracker dashboard (plain HTTP on the container loopback bind; the packaged launcher has no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Service secrets and settings: /opt/timetracker/timetracker.env (mode 0600); the generated SECRET_KEY is never printed here.%s\n%s%s SECRET_KEY is required and was generated once at install time; it is preserved across reinstall/update and never regenerated over an existing env file. Back it up with /opt/timetracker/var/timetracker and any external database.%s\n%s%s The service binds loopback 127.0.0.1:%s by default (the tap formula service bind; the packaged launcher patches gunicorn to 127.0.0.1). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Database: SQLite at /opt/timetracker/var/timetracker/timetracker.db by default (upstream local-test path). For production PostgreSQL, set DATABASE_URL in the env file before first start; switching later starts a fresh empty database.%s\n%s%s Updates via /usr/bin/update use tap_pkg_update with the exact pinned version 5.24.0 (the per-package timetracker-latest release ships a releases-shaped manifest, so latest resolution fails closed), then restart and probe /_ready with rollback. Until the standalone timetracker artifact is published to Heretek-AI/homebrew-tap, both install and update fail closed with no version activated.%s\n%s%s Upstream limits: the app alone is packaged (Peppol bridge, Ollama and Redis are not bundled; optional Redis is external). Invoice PDFs use WeasyPrint (pango/cairo/gdk-pixbuf), receipt OCR uses tesseract; GPL-3.0-only licence.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback timetracker && systemctl restart timetracker%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${TIMETRACKER_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${TIMETRACKER_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
