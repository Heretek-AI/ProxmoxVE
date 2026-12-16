#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gerbera/gerbera

APP="Gerbera"
var_tags="${var_tags:-media;upnp;dlna}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18107 (plain HTTP). Gerbera cannot bind 0.0.0.0; set a
# specific LAN interface address when LAN UPnP clients need discovery.
export var_gerbera_host="${var_gerbera_host:-}"
export var_gerbera_port="${var_gerbera_port:-}"

header_info "$APP"
variables
# Pin the slug so it matches install/gerbera-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="gerbera"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned tap keg (mirrors the
# formula var/gerbera/config.xml path, but survives current swaps). It
# holds the generated admin password, so it is mode 0600.
GERBERA_CONFIG_FILE="/opt/gerbera/config.xml"

# Read one XML element value from the editable config without printing
# secrets to the terminal. Callers pass only the fixed ip/port tags.
gerbera_config_value() {
  local tag="$1"
  sed -n "s|.*<${tag}>\([^<]*\)</${tag}>.*|\1|p" "$GERBERA_CONFIG_FILE" 2>/dev/null | head -n 1
}

gerbera_config_host() {
  local host=""
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    host="$(gerbera_config_value ip)"
  fi
  case "$host" in
  '' | *[!0-9.]*)
    host="127.0.0.1"
    ;;
  *)
    # All-digits-and-dots passes through; invalid/out-of-range values
    # fall back below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    if ((10#$o1 > 255 || 10#$o2 > 255 || 10#$o3 > 255 || 10#$o4 > 255)) || [[ "$host" == "0.0.0.0" ]]; then
      host="127.0.0.1"
    fi
  else
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

gerbera_config_port() {
  local port=""
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    port="$(gerbera_config_value port)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18107"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18107"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: loopback/lan IPv4 is probed as-is.
gerbera_probe_host() {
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

# Bounded health probe: Gerbera serves the web UI index (HTTP 200) on
# the configured loopback/LAN bind once UPnP and the web server start.
gerbera_wait_for_health() {
  local host port deadline code probe_url
  host="$(gerbera_probe_host "$(gerbera_config_host)")"
  port="$(gerbera_config_port)"
  probe_url="http://${host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
gerbera_rollback_and_probe() {
  if tap_pkg_rollback gerbera; then
    ln -sf /opt/gerbera/current/bin/gerbera /usr/local/bin/gerbera
    systemctl restart gerbera || true
    if gerbera_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u gerbera"
    fi
  else
    msg_error "Rollback failed; check journalctl -u gerbera"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/gerbera/current && ! -x /opt/gerbera/current/bin/gerbera ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$GERBERA_CONFIG_FILE" ]]; then
    msg_error "Gerbera config ${GERBERA_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (gerbera-latest / gerbera-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/gerbera-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.3.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.3.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/gerbera/current 2>/dev/null || true)
  if ! tap_pkg_update gerbera "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/gerbera/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      gerbera_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/gerbera/current/bin/gerbera /usr/local/bin/gerbera
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart gerbera; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    gerbera_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host library or an invalid config).
  # Probe the web UI index before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if gerbera_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web UI health probe on the updated package; rolling back"
  gerbera_rollback_and_probe
  exit 1
}

start
build_container
description

# Footer as one printf -v string (colour vars as %s args, reset hoisted
# into CL_RESET) printed with one echo, so repeated literals are avoided
# (Sonar shell:S1192). The URL is printed over plain HTTP with an explicit
# scheme; the line above tells clients there is no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Gerbera UPnP/DLNA media server web UI (plain HTTP on the container address; the packaged server has no TLS listener configured):%s\n%s%s%shttp://%s:18107%s\n%s%s Admin account: admin, with the generated password stored in /opt/gerbera/config.xml (mode 0600; root-only operator copy /root/gerbera-credentials.txt). Read the password with: grep account user= /opt/gerbera/config.xml%s\n%s%s The service binds loopback 127.0.0.1:18107 by default (set <ip> to a specific LAN interface address in the config for LAN UPnP clients; Gerbera cannot bind 0.0.0.0). SSDP discovery uses UDP 1900. Front the UI with a TLS reverse proxy and do not expose the plain-HTTP bind raw to the internet.%s\n%s%s SQLite storage only (database under /opt/gerbera/data); MySQL/PostgreSQL storage, libexiv2, ffmpeg/avcodec, wavpack, ZIP download and systemd notification are not compiled in this tap build. The config and data survive updates.%s\n%s%s Updates pin version 3.3.0 via the per-package gerbera-latest release; until the standalone artifact is published the install and update steps fail closed.%s\n%s%s Licence: GPL-2.0-only.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback gerbera && systemctl restart gerbera%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
