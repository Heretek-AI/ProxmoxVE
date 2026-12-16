#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ocsinventory-ng.org/

APP="OCS Inventory NG"
var_tags="${var_tags:-inventory;assets;monitoring}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts; empty keeps the tap formula service bind loopback
# 127.0.0.1:18120 (plain HTTP, no TLS listener configured).
export var_ocs_inventory_ng_host="${var_ocs_inventory_ng_host:-}"
export var_ocs_inventory_ng_port="${var_ocs_inventory_ng_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ocs-inventory-ng-install.sh regardless
# of how variables() derives NSAPP/var_install from the spaced APP name.
NSAPP="ocs-inventory-ng"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's etc/ocs-inventory-ng env file). It
# holds the PostgreSQL password, Django secret and Fernet encryption key,
# so it is mode 0600.
OCS_INVENTORY_NG_ENV_FILE="/opt/ocs-inventory-ng/ocs-inventory-ng.env"

# Read one KEY from the editable env file without printing secrets to the
# terminal. Callers pass only the fixed non-secret bind keys below.
ocs_inventory_ng_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OCS_INVENTORY_NG_ENV_FILE" 2>/dev/null | tail -n 1
}

ocs_inventory_ng_config_host() {
  local host=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    host="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_HOST)"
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

ocs_inventory_ng_config_port() {
  local port=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    port="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18120"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18120"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
ocs_inventory_ng_probe_host() {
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

# One bounded probe of the upstream health route. In OCS Inventory 3.1.0
# the Django backend exposes GET /api-check/ without authentication and
# answers HTTP 200 JSON {"message":"API is online!"} once the WSGI app is
# serving (ApiCheckViewSet in ocsinventory_backend/ocs_framework/viewsets.py).
# Database readiness is gated separately by running manage.py migrate
# before the service starts and by the nginx proxy reaching gunicorn.
ocs_inventory_ng_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"API is online!"* ]]
}

ocs_inventory_ng_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(ocs_inventory_ng_probe_host "$(ocs_inventory_ng_config_host)")"
  port="$(ocs_inventory_ng_config_port)"
  probe_url="http://${probe_host}:${port}/api-check/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if ocs_inventory_ng_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run the keg-local Django migrations through the relocated launcher. The
# launcher loads the mode-0600 env file itself (POSTGRES host/port and
# DB_* credentials) and never prints them. The var/env overrides pin the
# stable /opt/ocs-inventory-ng paths outside the versioned tap keg.
ocs_inventory_ng_run_migrate() {
  if [[ ! -x /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng ]]; then
    msg_error "OCS Inventory NG launcher not found under /opt/ocs-inventory-ng/current; the tap package was not activated."
    return 1
  fi
  if [[ ! -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    msg_error "OCS Inventory NG env file ${OCS_INVENTORY_NG_ENV_FILE} not found; reinstall the container."
    return 1
  fi
  OCS_INVENTORY_NG_VAR=/opt/ocs-inventory-ng/var \
    OCS_INVENTORY_NG_ENV_FILE="$OCS_INVENTORY_NG_ENV_FILE" \
    /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng migrate
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (migrate, restart, or probe failure).
ocs_inventory_ng_rollback_and_probe() {
  if tap_pkg_rollback ocs-inventory-ng; then
    ln -sf /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng /usr/local/bin/ocs-inventory-ng
    systemctl restart ocs-inventory-ng || true
    if ocs_inventory_ng_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api-check/ probe; check journalctl -u ocs-inventory-ng"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ocs-inventory-ng"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/ocs-inventory-ng/current && ! -x /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    msg_error "OCS Inventory NG env file ${OCS_INVENTORY_NG_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone package ships cp313 Python extension modules and runs
  # nginx from PATH; fail before touching the tap package when the host
  # runtimes are missing.
  if ! command -v python3.13 >/dev/null 2>&1; then
    msg_error "${APP} requires CPython 3.13 on PATH (python3.13); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    msg_error "${APP} requires nginx on PATH; reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (ocs-inventory-ng-latest / ocs-inventory-ng-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ocs-inventory-ng-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.1.0":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.1.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/ocs-inventory-ng/current 2>/dev/null || true)
  if ! tap_pkg_update ocs-inventory-ng "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/ocs-inventory-ng/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      ocs_inventory_ng_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng /usr/local/bin/ocs-inventory-ng
  msg_ok "Updated ${APP} package"

  msg_info "Running OCS Inventory NG database migrations"
  systemctl stop ocs-inventory-ng || true
  if ! ocs_inventory_ng_run_migrate; then
    # Django migrations are forward-only: a failed migrate may have
    # applied some migrations. Rolling the code back is best-effort; the
    # probe below confirms the previous version still serves.
    msg_error "Django migration failed on the updated package; rolling back"
    ocs_inventory_ng_rollback_and_probe
    exit 1
  fi
  msg_ok "OCS Inventory NG database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart ocs-inventory-ng; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    ocs_inventory_ng_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example missing host libldap2 or a broken nginx config). Probe the
  # backend health route before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if ocs_inventory_ng_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api-check/ probe on the updated package; rolling back"
  ocs_inventory_ng_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no empty
# string literal is repeated per line (Sonar shell:S1192). The console URL
# is printed with its loopback http scheme; the packaged server has no TLS
# listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OCS Inventory NG console (plain HTTP on the container address; the packaged nginx/gunicorn stack has no TLS listener configured):%s\n%s%s%shttp://127.0.0.1:18120/ocsreports/%s\n%s%s Service env file: /opt/ocs-inventory-ng/ocs-inventory-ng.env (mode 0600); operator credential copy: /root/ocs-inventory-ng-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 15 runs in this container (database ocsdb, user ocsuser); the generated password lives only in the files above and is preserved across reinstalls.%s\n%s%s The Django migrations were applied and the default migration admin/admin password was replaced with the generated password recorded in the credential copy (login user admin).%s\n%s%s The service binds loopback 127.0.0.1:18120 by default (the tap formula service bind; OCS_INVENTORY_NG_HOST/OCS_INVENTORY_NG_PORT in the env file are operator-editable). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s FRONTEND_REDIRECT is seeded to the loopback origin; set it to your public origin (no trailing slash) in the env file for SSO logins and restart the service.%s\n%s%s Automation jobs (IpDiscover scans, compliance/EOL refresh, deployments) run separately every minute: the installed ocs-inventory-ng-automation.timer calls ocs-inventory-ng automation; check its status with systemctl status ocs-inventory-ng-automation.timer.%s\n%s%s Licence: GPL-3.0-only (upstream 3.x backend and frontend); review upstream terms before use.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback ocs-inventory-ng && systemctl restart ocs-inventory-ng%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
