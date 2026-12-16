#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://icecast.org/

APP="Icecast"
var_tags="${var_tags:-media;streaming;audio}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18034 (plain HTTP; upstream defaults to all interfaces on
# 8000).
export var_icecast_host="${var_icecast_host:-}"
export var_icecast_port="${var_icecast_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/icecast-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="icecast"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned tap keg (mirrors the
# formula's editable var/icecast/icecast.xml but survives 'current'
# swaps). It holds the source/relay/admin passwords, so it is mode
# 0600 (owned by the unprivileged icecast service user).
ICECAST_CONFIG_FILE="/opt/icecast/etc/icecast.xml"

# bind/port from the editable config (operator-editable after
# install), falling back to the tap formula service bind
# 127.0.0.1:18034 when unset or malformed.
icecast_config_bind() {
  local bind=""
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    bind="$(sed -n 's|.*<bind-address>\([^<]*\)</bind-address>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

icecast_config_port() {
  local port=""
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    port="$(sed -n 's|.*<port>\([0-9][0-9]*\)</port>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18034"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18034"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
icecast_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of Icecast's status endpoint. Icecast answers
# GET /status-json.xsl with HTTP 200 and JSON containing "icestats"
# once it is serving (plain HTTP on its loopback bind).
icecast_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"icestats"* ]]
}

icecast_wait_for_health() {
  local bind port host deadline probe_url
  bind="$(icecast_config_bind)"
  port="$(icecast_config_port)"
  host="$(icecast_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/status-json.xsl"
    ;;
  *)
    probe_url="${host}:${port}/status-json.xsl"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if icecast_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
icecast_rollback_and_probe() {
  if tap_pkg_rollback icecast; then
    ln -sf /opt/icecast/current/bin/icecast /usr/local/bin/icecast
    systemctl restart icecast || true
    if icecast_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the status-json.xsl probe; check journalctl -u icecast"
    fi
  else
    msg_error "Rollback failed; check journalctl -u icecast"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/icecast/current && ! -x /opt/icecast/current/bin/icecast ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$ICECAST_CONFIG_FILE" ]]; then
    msg_error "Icecast config ${ICECAST_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (icecast-latest / icecast-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/icecast-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"2.5.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="2.5.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/icecast/current 2>/dev/null || true)
  if ! tap_pkg_update icecast "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/icecast/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      icecast_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/icecast/current/bin/icecast /usr/local/bin/icecast
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart icecast; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    icecast_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host libxml2/libxslt/libcurl closure).
  # Probe the status endpoint before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if icecast_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /status-json.xsl probe on the updated package; rolling back"
  icecast_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Icecast streaming server (plain HTTP; Icecast itself has no TLS listener):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18034/status-json.xsl${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18034 by default (the tap formula service bind; upstream defaults to all interfaces on 8000). For LAN or public streaming edit <bind-address>/<port> in /opt/icecast/etc/icecast.xml (mode 0600), front it with your own TLS reverse proxy, and restart: systemctl restart icecast. Listener and source credentials travel in plain HTTP without TLS.${CL}"
echo -e "${INFO}${YW} Generated source, relay and admin passwords live only in /opt/icecast/etc/icecast.xml (mode 0600, owned by the unprivileged icecast service user). Read them there before connecting a source encoder (user 'source'); the admin UI (/admin/) uses user 'admin'.${CL}"
echo -e "${INFO}${YW} The launcher refuses to start while any placeholder password remains. Public streaming requires an operator bind/port change plus your own TLS reverse proxy or host port-forward.${CL}"
echo -e "${INFO}${YW} Updates are pinned to tap package version 2.5.0 (the per-package icecast-latest release ships a releases-shaped manifest, so resolving 'latest' fails closed; bump the pin with homebrew-tap pkg/packages.json). Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback icecast && systemctl restart icecast${CL}"
