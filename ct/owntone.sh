#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/owntone/owntone-server

APP="OwnTone"
var_tags="${var_tags:-media;music;audio}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides (empty keeps the tap formula loopback default
# 127.0.0.1:18104 in plain HTTP); preset only behind your own TLS proxy.
export var_owntone_host="${var_owntone_host:-}"
export var_owntone_port="${var_owntone_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/owntone-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="owntone"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned tap keg; it holds the
# generated admin password, so it is mode 0600 (owned by the owntone
# service user). The env file holds the runtime paths and an operator
# copy of the same generated password for the launcher/systemd.
OWNTONE_CONFIG_FILE="/opt/owntone/var/owntone/owntone.conf"
OWNTONE_ENV_FILE="/opt/owntone/owntone.env"

owntone_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" \
    "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1
}

owntone_config_bind() {
  local bind=""
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    bind="$(owntone_config_value bind_address)"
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

owntone_config_port() {
  local port=""
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18104"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18104"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
owntone_probe_host() {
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

# One bounded probe of OwnTone's JSON API config endpoint. GET /api/config
# answers HTTP 200 with a JSON body containing "version" once the HTTPd
# server is up (loopback is trusted by trusted_networks default "lan").
owntone_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* ]]
}

owntone_wait_for_health() {
  local bind port host deadline probe_url
  bind="$(owntone_config_bind)"
  port="$(owntone_config_port)"
  host="$(owntone_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/config"
    ;;
  "[::1]")
    probe_url="http://[::1]:${port}/api/config"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to plain
    # HTTP, matching the server's own listener).
    probe_url="${host}:${port}/api/config"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if owntone_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the swap.
owntone_rollback_and_probe() {
  if tap_pkg_rollback owntone; then
    ln -sf /opt/owntone/current/bin/owntone /usr/local/bin/owntone
    systemctl restart owntone || true
    if owntone_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/config probe; check journalctl -u owntone"
    fi
  else
    msg_error "Rollback failed; check journalctl -u owntone"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/owntone/current && ! -x /opt/owntone/current/bin/owntone ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$OWNTONE_ENV_FILE" || ! -s "$OWNTONE_CONFIG_FILE" ]]; then
    msg_error "OwnTone env/config files are missing (${OWNTONE_ENV_FILE}, ${OWNTONE_CONFIG_FILE}); reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (owntone-latest / owntone-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/owntone-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"29.4":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="29.4"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before="" current_after=""
  current_before="$(readlink /opt/owntone/current 2>/dev/null || true)"
  if ! tap_pkg_update owntone "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after="$(readlink /opt/owntone/current 2>/dev/null || true)"
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      owntone_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/owntone/current/bin/owntone /usr/local/bin/owntone
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart owntone; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    owntone_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (bad library/dependency or config incompatibility). Probe the
  # JSON API before reporting success; on failure roll back, restart the
  # previous version, and probe that too. The SQLite schema may have been
  # upgraded by the new binary, so the rollback is best-effort.
  if owntone_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/config probe on the updated package; rolling back"
  owntone_rollback_and_probe
  exit 1
}

start
build_container
description

# The dashboard address is printed scheme-less; the preceding line says
# the listener is plain HTTP with no TLS configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OwnTone dashboard and JSON API (plain HTTP on the container address; no TLS listener is configured):%s\n%s%s%s%s:18104%s\n%s%s Editable config: %s (mode 0600, owned by owntone); runtime paths and generated admin password copy: %s (mode 0600).%s\n%s%s The service binds loopback 127.0.0.1:18104 by default (upstream defaults to all interfaces on port 3689); websocket_port 3688 and MPD 6600 are also loopback-only unless set to 0 in the config. Front the port with a TLS reverse proxy for LAN or public use.%s\n%s%s State (songs3.db, cache/), logs and the indexed music library live under /opt/owntone/var/owntone (music in var/owntone/music). Updates are pinned to 29.4 (tap per-package releases are releases-shaped; latest resolution fails closed).%s\n%s%s Licence: GPL-2.0-or-later. Spotify playback requires a Premium account and interactive login in the web UI.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback owntone && systemctl restart owntone%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$OWNTONE_CONFIG_FILE" "$OWNTONE_ENV_FILE" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
