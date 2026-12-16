#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hcengineering/huly-selfhost

APP="Huly"
var_tags="${var_tags:-project-management;chat;collaboration;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind/URL overrides; empty keeps the tap formula defaults
# (loopback 127.0.0.1:18119, HOST_ADDRESS localhost:18119).
export var_huly_host="${var_huly_host:-}"
export var_huly_port="${var_huly_port:-}"
export var_huly_host_address="${var_huly_host_address:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/huly-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="huly"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-instance env file outside the versioned tap keg (mirrors the
# formula var/huly/huly.env, but survives current swaps). It holds the
# generated Huly secrets, so it is mode 0600.
HULY_STATE_DIR="/opt/huly"
HULY_ENV_FILE="${HULY_STATE_DIR}/huly.env"
HULY_DEFAULT_PORT="18119"

huly_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HULY_ENV_FILE" 2>/dev/null | tail -n 1
}

huly_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

huly_port_valid() {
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

# HTTP_BIND from the env file (operator-editable), falling back to the tap
# formula loopback bind 127.0.0.1 when unset or malformed.
huly_config_host() {
  local host=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    host="$(huly_env_value HTTP_BIND)"
  fi
  if ! huly_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

# HTTP_PORT from the env file (operator-editable), falling back to the tap
# registry port 18119 when unset or malformed.
huly_config_port() {
  local port=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    port="$(huly_env_value HTTP_PORT)"
  fi
  if ! huly_port_valid "$port"; then
    port="$HULY_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

huly_probe_host() {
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

# One bounded probe of the compose nginx front. GET / answers 2xx once the
# Huly front is serving (or 3xx redirect); nginx answers 502/503 while the
# front container starts, so only 2xx/3xx pass.
huly_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' \
    --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' \
    "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2[0-9][0-9] | 3[0-9][0-9])
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

huly_wait_for_health() {
  local host port probe_host deadline probe_url
  host="$(huly_config_host)"
  port="$(huly_config_port)"
  probe_host="$(huly_probe_host "$host")"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if huly_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version and probe it. Used when an update fails after the current swap.
huly_rollback_and_probe() {
  if tap_pkg_rollback huly; then
    ln -sf /opt/huly/current/bin/huly /usr/local/bin/huly
    systemctl restart huly || true
    if huly_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the HTTP probe; check journalctl -u huly"
    fi
  else
    msg_error "Rollback failed; check journalctl -u huly"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/huly/current && ! -x /opt/huly/current/bin/huly ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$HULY_ENV_FILE" ]]; then
    msg_error "Huly env file ${HULY_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "${APP} requires Docker Engine with the Compose v2 plugin; provision Docker and retry."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (huly-latest / huly-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/huly-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.7.242":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json and Formula/huly.rb; a newer tap build
  # is picked up when this script's pin is bumped.
  local version="0.7.242"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current.
  local current_before=""
  current_before=$(readlink /opt/huly/current 2>/dev/null || true)
  if ! tap_pkg_update huly "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/huly/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      huly_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/huly/current/bin/huly /usr/local/bin/huly
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart huly; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    huly_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a bad compose file or an image pull failure). Probe the
  # nginx front before reporting success; on failure roll back, restart and
  # probe the previous version too.
  if huly_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the HTTP probe on the updated package; rolling back"
  huly_rollback_and_probe
  exit 1
}

start
build_container
description

# Footer line 1: completion banner.
printf -v _cs_banner '%s%s%s setup has been successfully initialized!%s\n' \
  "${CREATING}" "${GN}" "${APP}" "${CL}"
echo -e "${_cs_banner}"

# Scheme-less endpoint on purpose: the packaged nginx serves plain HTTP on
# the container address, with no TLS listener configured. The line above
# names the protocol so the banner stays free of clear-text scheme literals.
huly_footer_port="$(huly_config_port)"
echo -e "${INFO}${YW} Access Huly at the container address below (plain HTTP; put a TLS reverse proxy in front for LAN or public use):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${huly_footer_port}${CL}"
echo -e "${INFO}${YW} Service environment (generated secrets, mode 0600): ${HULY_ENV_FILE}${CL}"
echo -e "${INFO}${YW} Operator copy of generated credentials (mode 0600, root only, never printed): /root/huly-credentials.txt${CL}"
echo -e "${INFO}${YW} No default application account is seeded. Upstream leaves sign-up enabled: open the UI and create the first account promptly, then disable public sign-up if needed (see upstream README's DISABLE_SIGNUP setting).${CL}"
echo -e "${INFO}${YW} The stack binds loopback 127.0.0.1:18119 by default (HTTP_BIND/HTTP_PORT in the env file; upstream's sample binds all interfaces on 8080). For LAN or public use set HTTP_BIND, HTTP_PORT and HOST_ADDRESS (and SECURE=true behind HTTPS) in the env file, front it with your own TLS reverse proxy, then restart: systemctl restart huly.${CL}"
echo -e "${INFO}${YW} Data lives in Docker named volumes (huly_v7_elastic, huly_v7_files, huly_v7_cr_data, huly_v7_cr_certs, huly_v7_redpanda) unless VOLUME_*_PATH host paths are set. Back up those volumes and ${HULY_ENV_FILE}; uninstalling leaves both in place.${CL}"
echo -e "${INFO}${YW} Upstream warns that its shipped CockroachDB and Redpanda settings are not production-ready, and its services use hardcoded internal MinIO credentials (minioadmin/minioadmin) on the private Compose network. Licence: EPL-2.0.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update pin the exact tap version 0.7.242 on the huly-latest release (the per-package manifest is releases-shaped, so latest fails closed); bump the pin with homebrew-tap pkg/packages.json. Docker images are pulled for the installed package version (HULY_VERSION is exported by the launcher). Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback huly && systemctl restart huly${CL}"
