#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/get-iplayer/get_iplayer

APP="Get_iPlayer"
var_tags="${var_tags:-media;downloads;bbc}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18051 (plain HTTP, no authentication). Set
# var_get_iplayer_base_url to the full public proxy URL (for example
# https://get-iplayer.example.com/) when fronted by an HTTPS reverse
# proxy so generated streaming links use https instead of loopback.
export var_get_iplayer_host="${var_get_iplayer_host:-}"
export var_get_iplayer_port="${var_get_iplayer_port:-}"
export var_get_iplayer_base_url="${var_get_iplayer_base_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/get-iplayer-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="get-iplayer"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable service env outside the versioned tap keg (mirrors the
# formula brew-services get-iplayer.env) so it survives 'current' swaps.
GETIPLAYER_ENV_FILE="/opt/get-iplayer/get-iplayer.env"
GETIPLAYER_VAR_DIR="/opt/get-iplayer/var/get-iplayer"
GETIPLAYER_DEFAULT_HOST="127.0.0.1"
GETIPLAYER_DEFAULT_PORT="18051"
GETIPLAYER_PERL_VERSION="5.44.0"
GETIPLAYER_PERL_ARCH="x86_64-linux-thread-multi"
GETIPLAYER_PERL_PREFIX="/opt/get-iplayer/runtime/perl-${GETIPLAYER_PERL_VERSION}"
GETIPLAYER_PERL_BIN="${GETIPLAYER_PERL_PREFIX}/bin"

# GETIPLAYER_HOST/GETIPLAYER_PORT from the per-service env file
# (operator-editable), falling back to the tap formula service bind
# loopback 127.0.0.1:18051 when unset or malformed.
get_iplayer_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GETIPLAYER_ENV_FILE" 2>/dev/null | tail -n 1
}

get_iplayer_env_host() {
  local host=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    host="$(get_iplayer_env_value GETIPLAYER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$GETIPLAYER_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

get_iplayer_env_port() {
  local port=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    port="$(get_iplayer_env_value GETIPLAYER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$GETIPLAYER_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
    port="$GETIPLAYER_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Bounded probe URL for the Web PVR Manager root route. Wildcard and
# loopback binds are probed over the literal loopback URL (the server
# speaks plain HTTP; there is no TLS listener); a specific LAN bind is
# probed scheme-less so the URL carries no clear-text scheme literal.
get_iplayer_probe_url() {
  local host port
  host="$(get_iplayer_env_host)"
  port="$(get_iplayer_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf 'http://127.0.0.1:%s/\n' "$port"
    ;;
  *)
    printf '%s:%s/\n' "$host" "$port"
    ;;
  esac
}

get_iplayer_wait_for_health() {
  local probe_url deadline code
  probe_url="$(get_iplayer_probe_url)"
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

# Roll the tap package back, restart the previous version, and probe it.
get_iplayer_rollback_and_probe() {
  if tap_pkg_rollback get-iplayer; then
    systemctl restart get-iplayer || true
    if get_iplayer_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the Web PVR Manager probe; check journalctl -u get-iplayer"
    fi
  else
    msg_error "Rollback failed; check journalctl -u get-iplayer"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/get-iplayer/current && ! -x /opt/get-iplayer/current/bin/get-iplayer-web ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$GETIPLAYER_ENV_FILE" ]]; then
    msg_error "${APP} env file ${GETIPLAYER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "${GETIPLAYER_PERL_BIN}/perl" ]] ||
    ! "${GETIPLAYER_PERL_BIN}/perl" -MConfig -e 'if ($Config{version} eq $ARGV[0] && $Config{archname} eq $ARGV[1]) { exit 0 } exit 1' "$GETIPLAYER_PERL_VERSION" "$GETIPLAYER_PERL_ARCH" 2>/dev/null; then
    msg_error "${APP} requires the Perl ${GETIPLAYER_PERL_VERSION} (${GETIPLAYER_PERL_ARCH}) runtime at ${GETIPLAYER_PERL_BIN}; reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (get-iplayer-latest / get-iplayer-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/get-iplayer-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. The per-package tap release
  # ships a releases-shaped manifest, so tap_pkg_update latest cannot
  # resolve an entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.37"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/get-iplayer/current 2>/dev/null || true)
  if ! tap_pkg_update get-iplayer "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/get-iplayer/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      get_iplayer_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart get-iplayer; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    get_iplayer_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host Perl ABI or ffmpeg). Probe the
  # Web PVR Manager root route before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if get_iplayer_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the Web PVR Manager probe on the updated package; rolling back"
  get_iplayer_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Get_iPlayer Web PVR Manager (plain HTTP, no authentication, on the container bind/port; upstream has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${GETIPLAYER_DEFAULT_PORT}${CL}"
echo -e "${INFO}${YW} The installer binds loopback ${GETIPLAYER_DEFAULT_HOST}:${GETIPLAYER_DEFAULT_PORT} by default (the tap formula service bind). Upstream describes its Web PVR Manager as the most insecure web-based PVR manager: it has no authentication and can start downloads and stream recordings. Never expose it directly; front it with your own authenticated TLS reverse proxy and keep the loopback bind. Set GETIPLAYER_HOST/GETIPLAYER_PORT and optional GETIPLAYER_BASE_URL (the full public proxy URL when the proxy serves HTTPS) in ${GETIPLAYER_ENV_FILE} (mode 0600), then: systemctl restart get-iplayer.${CL}"
echo -e "${INFO}${YW} The service runs with HOME=${GETIPLAYER_VAR_DIR}, so its profile (.get_iplayer options, programme cache, history, PVR searches) is separate from a direct CLI run; recordings default to ${GETIPLAYER_VAR_DIR}/recordings.${CL}"
echo -e "${INFO}${YW} The web service does not run PVR searches on a timer: get-iplayer --pvr runs the saved queue once by upstream design. Schedule it with cron or a systemd timer using HOME=/opt/get-iplayer/var/get-iplayer.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback get-iplayer && systemctl restart get-iplayer${CL}"
