#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/philippe44/AirConnect

APP="AirConnect"
var_tags="${var_tags:-media;airplay;upnp;chromecast;audio}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# AirConnect has no web UI and no fixed management HTTP port (dynamic audio HTTP ports are part of the streaming range): tap port 18108 is reserved
# in the tap registry only and nothing binds it. Optional upstream
# network overrides: var_airconnect_bind selects the interface name or
# IPv4 address for upstream -b (empty lets AirConnect pick), and
# var_airconnect_upnp_port selects the UPnP discovery port above
# upstream's 49152 default (requires var_airconnect_bind).
export var_airconnect_bind="${var_airconnect_bind:-}"
export var_airconnect_upnp_port="${var_airconnect_upnp_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/airconnect-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="airconnect"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable configs outside the versioned tap keg (mirrors the
# formula etc/airconnect layout, but survives current swaps).
AIRCONNECT_CONFIG_DIR="/opt/airconnect"
AIRCONNECT_AIRUPNP_CONFIG="${AIRCONNECT_CONFIG_DIR}/airupnp.xml"
AIRCONNECT_AIRCAST_CONFIG="${AIRCONNECT_CONFIG_DIR}/aircast.xml"

# Return the MainPID of a bridge unit only when the unit is active and
# the process command line still names the expected upstream binary.
# AirConnect binds no fixed HTTP/DNS/TCP management port, so the probe below
# checks both supervised daemons instead of faking a network endpoint.
airconnect_service_pid() {
  local unit="$1" match="$2" pid=""
  systemctl is-active --quiet "$unit" 2>/dev/null || return 1
  pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
  case "$pid" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit PID passes through; the range check below applies.
    ;;
  esac
  ((pid > 0)) || return 1
  [[ -r "/proc/${pid}/cmdline" ]] || return 1
  grep -aq "$match" "/proc/${pid}/cmdline" || return 1
  printf '%s\n' "$pid"
}

# Bounded process probe: both airupnp and aircast units must be active
# with the expected upstream binary on their command line and a stable
# MainPID across two polls, or the deadline expires. AirConnect is a LAN
# multicast daemon with no web UI or fixed management HTTP listener (reserved tap port =
# 18108 binds nothing), so there is no management HTTP endpoint to probe.
airconnect_wait_for_running() {
  local deadline upnp_pid cast_pid seen_upnp="" seen_cast=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    upnp_pid="$(airconnect_service_pid airupnp airupnp || true)"
    cast_pid="$(airconnect_service_pid aircast aircast || true)"
    if [[ -n "$upnp_pid" && -n "$cast_pid" ]]; then
      if [[ "$upnp_pid" == "$seen_upnp" && "$cast_pid" == "$seen_cast" ]]; then
        return 0
      fi
      seen_upnp="$upnp_pid"
      seen_cast="$cast_pid"
    else
      seen_upnp=""
      seen_cast=""
    fi
    sleep 3
  done
  return 1
}

# Roll back the tap package, restore both launcher symlinks, restart the
# services and probe the previous version. Used only after this update
# actually changed current/ or failed to restart/probe the new package.
airconnect_rollback_and_probe() {
  if tap_pkg_rollback airconnect; then
    ln -sf /opt/airconnect/current/bin/airupnp /usr/local/bin/airupnp
    ln -sf /opt/airconnect/current/bin/aircast /usr/local/bin/aircast
    systemctl restart airupnp aircast || true
    if airconnect_wait_for_running; then
      msg_error "Rolled back to the previous ${APP} version (running again); the update itself failed"
    else
      msg_error "Rollback version also failed the process probe; check journalctl -u airupnp -u aircast"
    fi
  else
    msg_error "Rollback failed; check journalctl -u airupnp -u aircast"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/airconnect/current && ! -x /opt/airconnect/current/bin/airupnp ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /opt/airconnect/current/bin/aircast ]]; then
    msg_error "${APP} installation is incomplete (missing /opt/airconnect/current/bin/aircast); reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$AIRCONNECT_AIRUPNP_CONFIG" || ! -s "$AIRCONNECT_AIRCAST_CONFIG" ]]; then
    msg_error "AirConnect config files are missing under ${AIRCONNECT_CONFIG_DIR}; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (airconnect-latest / airconnect-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/airconnect-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.12.7":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.12.7"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/airconnect/current 2>/dev/null || true)
  if ! tap_pkg_update airconnect "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/airconnect/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      airconnect_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/airconnect/current/bin/airupnp /usr/local/bin/airupnp
  ln -sf /opt/airconnect/current/bin/aircast /usr/local/bin/aircast
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Services"
  if ! systemctl restart airupnp aircast; then
    msg_error "Failed to restart airupnp/aircast on the updated package; rolling back"
    airconnect_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Services"

  # A swapped-in package can pass checksum verification yet fail to start
  # (for example a missing host loader library or an unreadable XML
  # config). AirConnect has no management HTTP endpoint, so gate on the bounded
  # process probe for both units; on failure roll back, restart the
  # previous version, and probe that too.
  if airconnect_wait_for_running; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe on the updated package; rolling back"
  airconnect_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s AirConnect has no web UI and no fixed management HTTP port (dynamic audio HTTP ports are allocated in the streaming range): tap port 18108 is reserved in the registry only and nothing binds it. UPnP/Sonos players (airupnp) and Chromecast players (aircast) appear in the AirPlay picker with a trailing plus sign. Edit /opt/airconnect/airupnp.xml and /opt/airconnect/aircast.xml to enable or rename individual players, then restart the matching service.%s\n%s%s The container must be on the same LAN segment as the players and AirPlay clients: discovery uses mDNS UDP 5353, the UPnP discovery socket at or above UDP 49152, and dynamic RTSP/HTTP/RTP ports per player (including a per-stream audio HTTP server on a dynamic port). NAT, client isolation, or a multicast-filtering switch hides players; no web/TLS management endpoint exists.%s\n%s%s Services: systemctl restart airupnp (or aircast). Logs: journalctl -fu airupnp (or -fu aircast). Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback airconnect && systemctl restart airupnp aircast%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
