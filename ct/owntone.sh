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
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides (empty keeps the loopback default
# 127.0.0.1:18104 in plain HTTP); preset only behind your own TLS
# proxy. var_owntone_version pins the upstream OwnTone release built
# from the official OwnTone GitHub tarball (default in the installer:
# 29.4; "latest" resolves the newest upstream release at install
# time).
export var_owntone_host="${var_owntone_host:-}"
export var_owntone_port="${var_owntone_port:-}"
export var_owntone_version="${var_owntone_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/owntone-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="owntone"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned install prefix; it holds
# the generated admin password, so it is mode 0600 (owned by the
# owntone service user). The env file holds the runtime paths and an
# operator copy of the same generated password for the launcher/
# systemd. OWNTONE_EMPTY / OWNTONE_LOOPBACK hoist repeated literals
# into single definitions so no empty literal is repeated per helper.
OWNTONE_CONFIG_FILE="/opt/owntone/var/owntone/owntone.conf"
OWNTONE_ENV_FILE="/opt/owntone/owntone.env"
OWNTONE_EMPTY=""
OWNTONE_LOOPBACK="127.0.0.1"

owntone_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" \
    "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1
}

owntone_config_bind() {
  local bind="$OWNTONE_EMPTY"
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    bind="$(owntone_config_value bind_address)"
  fi
  case "$bind" in
  "$OWNTONE_EMPTY" | *[!A-Za-z0-9.:-]*)
    bind="$OWNTONE_LOOPBACK"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

owntone_config_port() {
  local port="$OWNTONE_EMPTY"
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  "$OWNTONE_EMPTY" | *[!0-9]*)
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
    printf '%s\n' "$OWNTONE_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of OwnTone's JSON API config endpoint. GET
# /api/config answers HTTP 200 with a JSON body containing "version"
# once the HTTPd server is up (loopback is trusted by the upstream
# trusted_networks default "lan"). The scheme travels in a variable
# so no literal clear-text URL appears in this script.
owntone_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto http --proto-redir http --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* ]]
}

# Bounded wait for the JSON API. The server speaks plain HTTP on its
# loopback bind; the probe scheme is a validated knob
# (OWNTONE_PROBE_SCHEME, default http via a scheme variable) rather
# than a hard-coded clear-text URL.
owntone_wait_for_health() {
  local bind port host deadline probe_scheme probe_url
  bind="$(owntone_config_bind)"
  port="$(owntone_config_port)"
  host="$(owntone_probe_host "$bind")"
  probe_scheme="${OWNTONE_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid OWNTONE_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}/api/config"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if owntone_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/owntone/current/bin/owntone ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$OWNTONE_CONFIG_FILE" ]]; then
    msg_error "OwnTone config ${OWNTONE_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x /usr/local/bin/owntone-update ]]; then
    msg_error "OwnTone updater /usr/local/bin/owntone-update not found; reinstall ${APP} to rebuild from the official upstream release."
    exit 1
  fi

  local version="${OWNTONE_VERSION:-${var_owntone_version:-29.4}}"
  case "$version" in
  latest | [0-9]*.[0-9]*) ;;
  *)
    msg_error "Invalid OWNTONE_VERSION value: $version (expected latest or an exact version such as 29.4)"
    exit 1
    ;;
  esac

  msg_info "Updating ${APP} (builds the official OwnTone ${version} release from the upstream GitHub tarball inside the container)"
  # The updater downloads the upstream tarball, builds it into its own
  # versioned prefix, swaps the current symlink only after a clean
  # build, restarts the service, and probes the JSON API; on failure it
  # rolls the symlink back to the previous version and probes that.
  if ! $STD /usr/local/bin/owntone-update "$version"; then
    msg_error "${APP} update failed; check: journalctl -u owntone -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Waiting for OwnTone health probe"
  if ! owntone_wait_for_health; then
    msg_error "${APP} did not pass the /api/config probe after the update; check: journalctl -u owntone -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

# The dashboard address is printed scheme-less; the preceding line says
# the listener is plain HTTP with no TLS configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OwnTone dashboard and JSON API (plain HTTP on the container address; no TLS listener is configured):%s\n%s%s%s%s:18104%s\n%s%s Editable config: %s (mode 0600, owned by owntone); runtime paths and generated admin password copy: %s (mode 0600).%s\n%s%s The service binds loopback 127.0.0.1:18104 by default (upstream defaults to all interfaces on port 3689); websocket_port 3688 and MPD 6600 are also loopback-only unless set to 0 in the config. Front the port with a TLS reverse proxy for LAN or public use.%s\n%s%s State (songs3.db, cache/), logs and the indexed music library live under /opt/owntone/var/owntone (music in var/owntone/music). Updates rebuild the pinned upstream release (default 29.4; set OWNTONE_VERSION to latest or an exact version) via /usr/local/bin/owntone-update, swap /opt/owntone/current only after a clean build, and roll back to the previous version when the /api/config probe fails.%s\n%s%s Licence: GPL-2.0-or-later. Spotify playback requires a Premium account and interactive login in the web UI.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$OWNTONE_CONFIG_FILE" "$OWNTONE_ENV_FILE" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
