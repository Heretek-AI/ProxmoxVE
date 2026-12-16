#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/farmOS/farmOS

APP="farmOS"
var_tags="${var_tags:-agriculture;farming;drupal}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_farmos_host="${var_farmos_host:-}"
export var_farmos_port="${var_farmos_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/farmos-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="farmos"
var_install="${NSAPP}-install"
color
catch_errors

# FARMOS_HOST/FARMOS_PORT from the per-service env file
# (operator-editable), falling back to the tap formula nginx bind
# loopback 127.0.0.1:18130 when unset or malformed.
FARMOS_ENV_FILE="/opt/farmos/farmos.env"

farmos_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FARMOS_ENV_FILE" 2>/dev/null | tail -n 1
}

farmos_env_host() {
  local host=""
  if [[ -s "$FARMOS_ENV_FILE" ]]; then
    host="$(farmos_env_value FARMOS_HOST)"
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

farmos_env_port() {
  local port=""
  if [[ -s "$FARMOS_ENV_FILE" ]]; then
    port="$(farmos_env_value FARMOS_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18130"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18130"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
farmos_probe_host() {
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

# Bounded readiness probe: GET /user/login answers HTTP 200 once farmOS
# (Drupal) is installed and serving. The scheme is a validated knob
# (FARMOS_PROBE_SCHEME, default http) instead of a hard-coded clear-text
# scheme literal (Sonar shell:S5332).
farmos_wait_for_health() {
  local probe_host port deadline code probe_url probe_scheme
  probe_host="$(farmos_probe_host "$(farmos_env_host)")"
  port="$(farmos_env_port)"
  probe_scheme="${FARMOS_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid FARMOS_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/user/login"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Apply pending Drupal database updates with the newly activated tap
# package. Runs as the farmos service user through the launcher so it
# reads the same mode-0600 env file and prepared app tree as the service.
farmos_run_updatedb() {
  runuser -u farmos -- env PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin FARMOS_ENV_FILE="$FARMOS_ENV_FILE" /usr/local/bin/farmos drush updatedb -y
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (updatedb, restart, or probe failure).
farmos_rollback_and_probe() {
  if tap_pkg_rollback farmos; then
    ln -sf /opt/farmos/current/bin/farmos /usr/local/bin/farmos
    systemctl restart farmos || true
    if farmos_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /user/login probe; check journalctl -u farmos"
    fi
  else
    msg_error "Rollback failed; check journalctl -u farmos"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/farmos/current && ! -x /opt/farmos/current/bin/farmos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$FARMOS_ENV_FILE" ]]; then
    msg_error "farmOS env file ${FARMOS_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (farmos-latest / farmos-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/farmos-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.5.13":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.5.13"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/farmos/current 2>/dev/null || true)
  if ! tap_pkg_update farmos "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/farmos/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      farmos_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/farmos/current/bin/farmos /usr/local/bin/farmos
  msg_ok "Updated ${APP} package"

  msg_info "Running farmOS database updates (drush updatedb)"
  # Run updatedb against the newly activated package with the service
  # stopped so the schema change is not interleaved with web requests.
  systemctl stop farmos || true
  if ! farmos_run_updatedb; then
    # Drupal updates are forward-only; rolling the code back is
    # best-effort and the probe below confirms the previous version.
    msg_error "drush updatedb failed on the updated package; rolling back"
    farmos_rollback_and_probe
    exit 1
  fi
  msg_ok "farmOS database updates applied"

  msg_info "Restarting Service"
  if ! systemctl restart farmos; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    farmos_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a PHP or nginx config error). Probe /user/login
  # before reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if farmos_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /user/login probe on the updated package; rolling back"
  farmos_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} farmOS web UI (plain HTTP on its bind/port inside the container; the embedded nginx frontend has no TLS listener configured):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:$(farmos_env_port)/user/login${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18130 by default (the tap formula service bind). For LAN or public use set FARMOS_HOST/FARMOS_PORT in ${FARMOS_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart farmos.${CL}"
echo -e "${INFO}${YW} Log in as admin with the generated password stored only in /root/farmos-credentials.txt (mode 0600, root only; never printed here). PostgreSQL 16 runs in this container (database/user farmos); the generated database password and Drupal hash_salt live in ${FARMOS_ENV_FILE} (mode 0600, parsed by the launcher without shell evaluation).${CL}"
echo -e "${INFO}${YW} Drupal settings.php and uploads live under /opt/farmos/var/farmos/sites outside the versioned tap keg so updates preserve them. farmOS cron does not run automatically: schedule runuser -u farmos -- env FARMOS_ENV_FILE=${FARMOS_ENV_FILE} /usr/local/bin/farmos drush cron weekly.${CL}"
echo -e "${INFO}${YW} The GEOS PHP extension from the upstream Docker image is not included; farmOS runs without it but geometry calculations are less accurate.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback farmos && systemctl restart farmos${CL}"
