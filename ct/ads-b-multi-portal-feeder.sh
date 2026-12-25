#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Thom-x/docker-fr24feed-piaware-dump1090

APP="ADS-B Multi Portal Feeder"
var_tags="${var_tags:-adsb;radio;sdr;feeder}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the service bind 0.0.0.0:8080 (plain HTTP, no
# auth -- trusted LAN / reverse proxy only).
export var_adsb_multi_portal_host="${var_adsb_multi_portal_host:-}"
export var_adsb_multi_portal_port="${var_adsb_multi_portal_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ads-b-multi-portal-feeder-install.sh
# regardless of how variables() derives NSAPP/var_install from APP.
NSAPP="ads-b-multi-portal-feeder"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file (mode 0600).
ADSB_MULTI_PORTAL_DIR="/opt/ads-b-multi-portal-feeder"
ADSB_MULTI_PORTAL_ENV_FILE="${ADSB_MULTI_PORTAL_DIR}/ads-b-multi-portal-feeder.env"
ADSB_MULTI_PORTAL_LAUNCHER="/usr/local/bin/ads-b-multi-portal-feeder"

adsb_multi_portal_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ADSB_MULTI_PORTAL_ENV_FILE" 2>/dev/null | tail -n 1
}

adsb_multi_portal_env_host() {
  local host=""
  if [[ -s "$ADSB_MULTI_PORTAL_ENV_FILE" ]]; then
    host="$(adsb_multi_portal_env_value ADSB_MULTI_PORTAL_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="0.0.0.0" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

adsb_multi_portal_env_port() {
  local port=""
  if [[ -s "$ADSB_MULTI_PORTAL_ENV_FILE" ]]; then
    port="$(adsb_multi_portal_env_value ADSB_MULTI_PORTAL_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="8080" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="8080"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
adsb_multi_portal_probe_host() {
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

# One bounded probe of the launcher health route. GET /healthz answers
# HTTP 200 with plain body "ok" once the HTTP server is serving, even
# when no SDR dongle is attached.
adsb_multi_portal_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  if [[ "$code" == "200" && "$body" == "ok" ]]; then
    return 0
  fi
  return 1
}

adsb_multi_portal_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(adsb_multi_portal_probe_host "$(adsb_multi_portal_env_host)")"
  port="$(adsb_multi_portal_env_port)"
  probe_url="http://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if adsb_multi_portal_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$ADSB_MULTI_PORTAL_LAUNCHER" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ADSB_MULTI_PORTAL_ENV_FILE" ]]; then
    msg_error "${APP} env file ${ADSB_MULTI_PORTAL_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v readsb >/dev/null 2>&1; then
    msg_error "${APP} decoder (Debian readsb package) missing; reinstall ${APP}."
    exit 1
  fi
  if ! "$ADSB_MULTI_PORTAL_LAUNCHER" --check >/dev/null 2>&1; then
    msg_error "${APP} runtime check failed; reinstall ${APP}."
    exit 1
  fi

  # The decoder and launcher are distro-native (Debian readsb package +
  # this script's own launcher), so there is no upstream binary release
  # to track here: an update is an OS package refresh plus a service
  # restart, gated on the same bounded /healthz probe as install. The
  # retry-on-failure/exit semantics mirror the reference updaters: on
  # any failure the service is restarted with the existing installation
  # and this function exits non-zero instead of leaving it stopped.
  local service_stopped=0
  restart_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restarting ${APP} service with the existing installation!"
      systemctl start ads-b-multi-portal-feeder 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restart_on_failure EXIT

  msg_info "Updating ${APP} packages"
  $STD apt-get update || exit 1
  $STD apt-get install -y --only-upgrade readsb rtl-sdr || exit 1
  msg_ok "Updated ${APP} packages"

  msg_info "Restarting Service"
  service_stopped=1
  systemctl restart ads-b-multi-portal-feeder || exit 1
  msg_ok "Restarted Service"

  if ! adsb_multi_portal_wait_for_health; then
    msg_error "${APP} did not pass the /healthz probe after update; check journalctl -u ads-b-multi-portal-feeder"
    trap - EXIT
    systemctl start ads-b-multi-portal-feeder 2>/dev/null || true
    exit 1
  fi
  trap - EXIT
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s ADS-B Multi Portal Feeder web UI (plain HTTP, no authentication; trusted LAN / TLS reverse proxy only):%s\n%s%s%s%s:8080%s\n%s%s Decoder JSON (inside the container): /data/aircraft.json on the UI port; service status: /status.json.%s\n%s%s Decoder network outputs once an RTL-SDR dongle is passed through: raw TCP 30002, SBS/BaseStation TCP 30003, Beast input TCP 30004, Beast output TCP 30005.%s\n%s%s Configuration (inside the container): /opt/ads-b-multi-portal-feeder/ads-b-multi-portal-feeder.env (mode 0600). Enable aggregator relays (ADS-B Exchange, adsb.fi, ADSBHub) and optional operator-supplied FlightRadar24/FlightAware/Radarbox feeder binaries there, then restart: systemctl restart ads-b-multi-portal-feeder.%s\n%s%s Access it using the following URL:%s\n%s%s%s%s:8080%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_footer}"
