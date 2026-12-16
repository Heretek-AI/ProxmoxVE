#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tldraw/tldraw

APP="tldraw"
var_tags="${var_tags:-canvas;whiteboard;collaboration}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_tldraw_host / var_tldraw_port before creating the container
# to change the bind; empty keeps the tap formula defaults (loopback
# 127.0.0.1:18113, plain HTTP, no authentication).
export var_tldraw_host="${var_tldraw_host:-}"
export var_tldraw_port="${var_tldraw_port:-}"

header_info "$APP"
variables
# Pin the slug so variables() derives the same NSAPP/var_install as
# install/tldraw-install.sh regardless of APP casing.
NSAPP="tldraw"
var_install="${NSAPP}-install"
color
catch_errors

# TLDRAW_HOST/TLDRAW_PORT from the per-service env file
# (operator-editable), falling back to the tap formula loopback bind
# 127.0.0.1:18113 when unset or malformed.
readonly TLDRAW_DEFAULT_HOST="127.0.0.1"
readonly TLDRAW_DEFAULT_PORT="18113"
TLDRAW_ENV_FILE="/opt/tldraw/tldraw.env"

tldraw_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$TLDRAW_ENV_FILE" 2>/dev/null | tail -n 1
}

tldraw_config_host() {
  local host=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    host="$(tldraw_env_value TLDRAW_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$TLDRAW_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

tldraw_config_port() {
  local port=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    port="$(tldraw_env_value TLDRAW_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$TLDRAW_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$TLDRAW_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
tldraw_probe_host() {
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

# One bounded probe of the server root. The bundled client index.html
# contains the root mount element and title, so HTTP 200 with the
# mount marker is a liveness check for both the Fastify server and the
# served static build.
tldraw_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'id="root"'* ]]
}

tldraw_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(tldraw_probe_host "$(tldraw_config_host)")"
  port="$(tldraw_config_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if tldraw_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
tldraw_rollback_and_probe() {
  if tap_pkg_rollback tldraw; then
    ln -sf /opt/tldraw/current/bin/tldraw /usr/local/bin/tldraw
    systemctl restart tldraw || true
    if tldraw_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the GET / probe; check journalctl -u tldraw"
    fi
  else
    msg_error "Rollback failed; check journalctl -u tldraw"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/tldraw/current && ! -x /opt/tldraw/current/bin/tldraw ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$TLDRAW_ENV_FILE" ]]; then
    msg_error "tldraw env file ${TLDRAW_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged runtime and launcher target Node 24 (the tap node@24
  # dependency); fail before touching the tap package when PATH has a
  # different major.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (tldraw-latest / tldraw-<version>, both with --latest=false),
  # so point tap-pkg at the per-package tag unless the operator preset
  # TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/tldraw-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"5.7.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="5.7.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/tldraw/current 2>/dev/null || true)
  if ! tap_pkg_update tldraw "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/tldraw/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tldraw_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/tldraw/current/bin/tldraw /usr/local/bin/tldraw
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart tldraw; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    tldraw_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe GET / before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if tldraw_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the GET / probe on the updated package; rolling back"
  tldraw_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s tldraw whiteboard (plain HTTP on the container address; the packaged Node server has no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Service settings and bind: /opt/tldraw/tldraw.env (mode 0600).%s\n%s%s Data: /opt/tldraw/var/tldraw/rooms (SQLite room databases) and /opt/tldraw/var/tldraw/assets (uploads), mode 0700. Back up that directory as a unit.%s\n%s%s The upstream example server has no account system or authentication and hardcodes one shared room id (test-room); anyone who can reach the port can edit the board and upload files. The default bind is loopback 127.0.0.1:18113. For LAN or public access, put your own authenticating TLS reverse proxy in front of the port; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s The /unfurl endpoint fetches user-supplied URLs server-side (SSRF surface); rate limiting and input validation are minimal in the upstream example. Keep the service on a trusted network behind the proxy.%s\n%s%s Licence: the template is MIT, but the bundled client uses the tldraw SDK under the non-SPDX tldraw license (development use is free; production use requires a purchased licence key and the SDK enforcement stays enabled). Review upstream LICENSE.md before production or commercial use.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 5.7.0 (the per-package tldraw-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; keep the pin in step with homebrew-tap pkg/packages.json), restart, and gate on the bounded GET / probe, rolling back on failure. Until the standalone tldraw artifact is published to Heretek-AI/homebrew-tap, install fails closed with no version activated.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback tldraw && systemctl restart tldraw%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${TLDRAW_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
