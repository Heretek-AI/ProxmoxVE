#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wasi-master/13ft

APP="13 Foot Ladder"
var_tags="${var_tags:-paywall;proxy;web}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind/locale overrides; empty keeps the tap loopback default
# 127.0.0.1:18156 and the upstream default locale en. The standalone
# tap package/formula key is thirteen-footladder (Homebrew formula class
# names cannot start with a digit); the script slug stays 13-footladder.
export var_thirteen_footladder_host="${var_thirteen_footladder_host:-}"
export var_thirteen_footladder_port="${var_thirteen_footladder_port:-}"
export var_thirteen_footladder_locale="${var_thirteen_footladder_locale:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/13-footladder-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("13 Foot Ladder"
# would strip the space to 13footladder and miss the hyphenated slug).
NSAPP="13-footladder"
var_install="${NSAPP}-install"
color
catch_errors

# The tap package installs under /opt/thirteen-footladder (its package
# key); the editable per-service env file lives beside var/ outside the
# versioned keg so updates never orphan it. Mode 0600, no secrets: this
# service has no auth/database/API credentials.
THIRTEEN_FOOTLADDER_ENV_FILE="/opt/thirteen-footladder/thirteen-footladder.env"
THIRTEEN_FOOTLADDER_PKG_DIR="/opt/thirteen-footladder"

thirteen_footladder_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$THIRTEEN_FOOTLADDER_ENV_FILE" 2>/dev/null | tail -n 1
}

thirteen_footladder_env_host() {
  local host=""
  if [[ -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
    host="$(thirteen_footladder_env_value THIRTEEN_FOOTLADDER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

thirteen_footladder_env_port() {
  local port=""
  if [[ -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
    port="$(thirteen_footladder_env_value THIRTEEN_FOOTLADDER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18156"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18156"
  fi
  printf '%s\n' "$port"
}

thirteen_footladder_probe_host() {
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

# One bounded probe of the upstream main page: portable.py GET / renders
# the "13ft Ladder" HTML for the configured locale (default en). The
# probe checks both HTTP 200 and that title token.
thirteen_footladder_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"13ft Ladder"* ]]
}

thirteen_footladder_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(thirteen_footladder_probe_host "$(thirteen_footladder_env_host)")"
  port="$(thirteen_footladder_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if thirteen_footladder_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

thirteen_footladder_rollback_and_probe() {
  if tap_pkg_rollback thirteen-footladder; then
    ln -sf /opt/thirteen-footladder/current/bin/thirteen-footladder /usr/local/bin/thirteen-footladder
    systemctl restart thirteen-footladder || true
    if thirteen_footladder_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the main-page probe; check journalctl -u thirteen-footladder"
    fi
  else
    msg_error "Rollback failed; check journalctl -u thirteen-footladder"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/thirteen-footladder/current && ! -x /opt/thirteen-footladder/current/bin/thirteen-footladder ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
    msg_error "13 Foot Ladder env file ${THIRTEEN_FOOTLADDER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.13 builds (upstream Dockerfile
  # pin); the launcher refuses other minors and resolves python3.13
  # from PATH. Fail before touching the tap package when the runtime no
  # longer matches; reinstalling the LXC re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.13 >/dev/null 2>&1; then
    python_minor="$(python3.13 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.13" ]]; then
    msg_error "${APP} requires CPython 3.13 on PATH as python3.13 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package releases
  # (thirteen-footladder-latest / thirteen-footladder-<version>), never
  # the repository-wide latest, so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/thirteen-footladder-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.5.0":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="0.5.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  local current_before=""
  current_before=$(readlink /opt/thirteen-footladder/current 2>/dev/null || true)
  if ! tap_pkg_update thirteen-footladder "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/thirteen-footladder/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      thirteen_footladder_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/thirteen-footladder/current/bin/thirteen-footladder /usr/local/bin/thirteen-footladder
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart thirteen-footladder; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    thirteen_footladder_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if thirteen_footladder_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the main-page probe on the updated package; rolling back"
  thirteen_footladder_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s 13 Foot Ladder web UI (plain HTTP on the container address; the packaged gunicorn service has no TLS listener configured):%s\n%s%s%s%s:18156%s\n%s%s Environment and bind settings: %s (mode 0600). No secrets, database, or admin credentials are generated or required; the service is unauthenticated.%s\n%s%s Warning: this is an unauthenticated arbitrary-URL fetcher and 13ft paywall-bypass proxy (Googlebot User-Agent, Freedium/archive fallbacks). Any client reaching the port can make the host fetch URLs server-side. Keep loopback 127.0.0.1:18156 and front with a TLS reverse proxy plus access control if exposed; never expose it as an open proxy.%s\n%s%s The upstream code is MIT licensed, but fetched article content remains the publishers\x27 and impersonating Googlebot/stripping paywalls may violate publishers\x27 terms; review your legal/ToS position before use.%s\n%s%s Updates: /usr/bin/update uses tap_pkg_update with exact pin 0.5.0 from the thirteen-footladder-latest release, restarts the service, and gates on the main-page probe with rollback. The tap standalone artifact must be published before install/update succeeds. The host must provide CPython 3.13 (the installer provisions it via setup_uv).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback thirteen-footladder && systemctl restart thirteen-footladder%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${THIRTEEN_FOOTLADDER_ENV_FILE}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
