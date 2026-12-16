#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Notifuse/notifuse

APP="Notifuse"
var_tags="${var_tags:-email;newsletter;marketing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18061 (plain HTTP).
export var_notifuse_host="${var_notifuse_host:-}"
export var_notifuse_port="${var_notifuse_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/notifuse-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="notifuse"
var_install="${NSAPP}-install"
color
catch_errors

# SERVER_HOST/SERVER_PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback 127.0.0.1:18061
# when unset or malformed.
NOTIFUSE_ENV_FILE="/opt/notifuse/notifuse.env"

notifuse_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$NOTIFUSE_ENV_FILE" 2>/dev/null | tail -n 1
}

notifuse_config_host() {
  local host=""
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    host="$(notifuse_env_value SERVER_HOST)"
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

notifuse_config_port() {
  local port=""
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    port="$(notifuse_env_value SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18061"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18061"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and localhost binds are
# probed over loopback; a specific address is probed at that address.
notifuse_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream health route. Notifuse answers
# GET /healthz with HTTP 200 while the server is serving.
notifuse_health_once() {
  local probe_url="$1" probe code
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  [[ "$code" == "200" ]]
}

notifuse_wait_for_health() {
  local probe_host port deadline probe_url
  port="$(notifuse_config_port)"
  probe_host="$(notifuse_probe_host "$(notifuse_config_host)")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/healthz"
    ;;
  *)
    probe_url="${probe_host}:${port}/healthz"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if notifuse_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (restart or probe failure).
notifuse_rollback_and_probe() {
  if tap_pkg_rollback notifuse; then
    ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse
    systemctl restart notifuse || true
    if notifuse_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /healthz probe; check journalctl -u notifuse"
    fi
  else
    msg_error "Rollback failed; check journalctl -u notifuse"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/notifuse/current && ! -x /opt/notifuse/current/bin/notifuse ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$NOTIFUSE_ENV_FILE" ]]; then
    msg_error "Notifuse env file ${NOTIFUSE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (notifuse-latest / notifuse-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/notifuse-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"45.1":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="45.1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/notifuse/current 2>/dev/null || true)
  if ! tap_pkg_update notifuse "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/notifuse/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      notifuse_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart notifuse; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    notifuse_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # Embedded schema migrations run automatically at server start, so
  # the restart is the whole upgrade. Probe /healthz before reporting
  # success; on failure roll back, restart the previous version, and
  # probe that too.
  if notifuse_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /healthz probe on the updated package; rolling back"
  notifuse_rollback_and_probe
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
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Notifuse dashboard (plain HTTP on the container address; the Notifuse server has no TLS listener configured):%s\n%s%s%s%s:18061%s\n%s%s Finish the setup wizard on first run to create the root account, API endpoint, and sender/provider settings; there are no default credentials.%s\n%s%s Service secrets and settings: /opt/notifuse/notifuse.env (mode 0600); operator copy with the generated credentials: /root/notifuse-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 17 runs in this container (database and user notifuse_system/notifuse, role with CREATEDB); the generated password and SECRET_KEY live only in the files above. Embedded migrations run automatically at server start.%s\n%s%s The service binds loopback 127.0.0.1:18061 by default (the tap formula service bind; SERVER_HOST/SERVER_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Optional features: the inbound SMTP bridge is off by default (do not set SMTP_BRIDGE_ENABLED unless intended; firewall SMTP_BRIDGE_PORT if enabled). Override GEOIP_DB_PATH in the env file for a fresher GeoLite2-City database.%s\n%s%s Licence: v45.1 is BUSL-1.1 for the main work (eight Licensed Features need a paid NOTIFUSE_LICENSE_KEY; everything else is granted, converting to AGPL-3.0-or-later four years after publication) and AGPL-3.0-or-later for web_analytics_sdk/ only.%s\n%s%s Updates pin the exact tap version 45.1 (the per-package notifuse-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed); bump the pin in ct/notifuse.sh when homebrew-tap publishes a newer build.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback notifuse && systemctl restart notifuse%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
