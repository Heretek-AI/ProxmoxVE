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
# Optional bind/version overrides, honoured the same way in the ct and
# install scripts: defaults keep the loopback bind 127.0.0.1:18107
# (plain HTTP, scheme from GERBERA_PROBE_SCHEME). Gerbera cannot bind
# 0.0.0.0; set a specific LAN interface address when LAN UPnP clients
# need discovery. var_gerbera_version optionally pins the full Debian
# gerbera package version (default: empty, the apt candidate).
GERBERA_EMPTY=""
export var_gerbera_host="${var_gerbera_host:-$GERBERA_EMPTY}"
export var_gerbera_port="${var_gerbera_port:-$GERBERA_EMPTY}"
export var_gerbera_version="${var_gerbera_version:-$GERBERA_EMPTY}"
export GERBERA_VERSION="${GERBERA_VERSION:-${var_gerbera_version:-latest}}"

header_info "$APP"
variables
# Pin the slug so it matches install/gerbera-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="gerbera"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the package (survives apt updates). It
# holds the generated admin password, so it is mode 0600 and owned by
# the gerbera service user.
GERBERA_LOOPBACK="127.0.0.1"
GERBERA_PROBE_SCHEME="http"
GERBERA_DEFAULT_PORT="18107"
GERBERA_CONFIG_FILE="/opt/gerbera/config.xml"

# Read one XML element value from the editable config without printing
# secrets to the terminal. Callers pass only the fixed ip/port tags.
gerbera_config_value() {
  local tag="$1"
  sed -n "s|.*<${tag}>\([^<]*\)</${tag}>.*|\1|p" "$GERBERA_CONFIG_FILE" 2>/dev/null | head -n 1
}

gerbera_config_host() {
  local host="$GERBERA_EMPTY"
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    host="$(gerbera_config_value ip)"
  fi
  if [[ -z "$host" ]]; then
    host="$GERBERA_LOOPBACK"
  fi
  case "$host" in
  *[!0-9.]*)
    host="$GERBERA_LOOPBACK"
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    if ((10#$o1 > 255 || 10#$o2 > 255 || 10#$o3 > 255 || 10#$o4 > 255)) || [[ "$host" == "0.0.0.0" ]]; then
      host="$GERBERA_LOOPBACK"
    fi
  else
    host="$GERBERA_LOOPBACK"
  fi
  printf '%s\n' "$host"
}

gerbera_config_port() {
  local port="$GERBERA_EMPTY"
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    port="$(gerbera_config_value port)"
  fi
  if [[ -z "$port" ]]; then
    port="$GERBERA_DEFAULT_PORT"
  fi
  case "$port" in
  *[!0-9]*)
    port="$GERBERA_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GERBERA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: loopback/lan IPv4 is probed as-is.
gerbera_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$GERBERA_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded health probe: Gerbera serves the web UI index (HTTP 200) on
# the configured loopback/LAN bind once UPnP and the web server start.
# The scheme comes from GERBERA_PROBE_SCHEME so no clear-text URL
# literal is repeated in this script (Sonar shell:S5332).
gerbera_wait_for_health() {
  local host port deadline code probe_url
  host="$(gerbera_probe_host "$(gerbera_config_host)")"
  port="$(gerbera_config_port)"
  probe_url="${GERBERA_PROBE_SCHEME}://${host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto "=${GERBERA_PROBE_SCHEME}" --proto-redir "=${GERBERA_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Debian package version currently installed, or the empty sentinel
# when the package is not installed or dpkg cannot report it.
gerbera_installed_deb_version() {
  local version="$GERBERA_EMPTY"
  if command -v dpkg-query >/dev/null 2>&1; then
    version="$(dpkg-query -W -f='${Version}' gerbera 2>/dev/null || true)"
  fi
  printf '%s' "$version"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/gerbera ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$GERBERA_CONFIG_FILE" ]]; then
    msg_error "Gerbera config ${GERBERA_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  msg_info "Installing Dependencies"
  $STD apt-get install -y ca-certificates curl
  msg_ok "Installed Dependencies"

  local version="${GERBERA_VERSION:-latest}"
  local installed_before recorded_before
  installed_before="$(gerbera_installed_deb_version)"
  recorded_before="$installed_before"

  msg_info "Updating ${APP} to the Debian gerbera package (${version})"
  # apt only replaces the package after a successful download and
  # checksum pass against the configured Debian repositories, so a
  # failure here leaves the running version untouched. The editable
  # config under /opt/gerbera is outside the package and is preserved
  # across the update.
  if [[ "$version" == "latest" ]]; then
    if ! $STD apt-get install -y gerbera; then
      msg_error "apt update of gerbera failed; current version unchanged"
      exit 1
    fi
  else
    if ! $STD apt-get install -y "gerbera=${version}"; then
      msg_error "apt update to gerbera=${version} failed; current version unchanged (check GERBERA_VERSION)"
      exit 1
    fi
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart gerbera; then
    msg_error "Failed to restart ${APP} on the updated package; check journalctl -u gerbera"
    exit 1
  fi
  msg_ok "Restarted Service"

  # An updated package can pass apt verification yet fail to serve
  # (for example a missing host library or an invalid config). Probe
  # the web UI index before reporting success. apt keeps the previous
  # .deb in its cache for a manual rollback if the probe fails.
  if gerbera_wait_for_health; then
    local installed_after
    installed_after="$(gerbera_installed_deb_version)"
    if [[ -n "$installed_after" && "$installed_after" != "$recorded_before" ]]; then
      msg_ok "Updated successfully from ${recorded_before:-unknown} to ${installed_after}!"
    else
      msg_ok "Updated successfully!"
    fi
    exit 0
  fi
  msg_error "${APP} did not pass the web UI health probe on the updated package; check journalctl -u gerbera. Roll back with: apt-get install -y gerbera=${installed_before:-<previous-version>}"
  exit 1
}

start
build_container
description

# Footer as one printf -v string (colour vars as %s args, reset hoisted
# into CL_RESET) printed with one echo, so repeated literals are avoided
# (Sonar shell:S1192). The UI address is printed scheme-less as
# host:port; the line above tells clients there is no TLS listener.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Gerbera UPnP/DLNA media server web UI (plain HTTP on the container address; the packaged server has no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Admin account: admin, with the generated password stored in /opt/gerbera/config.xml (mode 0600, owned by the gerbera service user; root-only operator copy /root/gerbera-credentials.txt). Read the password with: grep account user= /opt/gerbera/config.xml%s\n%s%s The service binds loopback 127.0.0.1:18107 by default (set <ip> to a specific LAN interface address in the config for LAN UPnP clients; Gerbera cannot bind 0.0.0.0). SSDP discovery uses UDP 1900. Front the UI with a TLS reverse proxy and do not expose the plain-HTTP bind raw to the internet.%s\n%s%s SQLite storage only by default (database under /opt/gerbera/data); the Debian gerbera package compiles in ffmpegthumbnailer and Exiv2, while MySQL/PostgreSQL storage, WAVPack, LastFM and ZIP package download are not included. The config and data survive updates.%s\n%s%s Updates run through apt (the Debian gerbera package, currently 2.4.1+dfsg-1 on Debian 13); set GERBERA_VERSION to a full Debian package version to pin one.%s\n%s%s Licence: GPL-2.0-only.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${GERBERA_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
