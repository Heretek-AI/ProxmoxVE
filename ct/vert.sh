#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/VERT-sh/VERT

APP="Vert"
var_tags="${var_tags:-converter;files;media;productivity}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_vert_host / var_vert_port before creating the container to
# change the bind the launcher renders; empty keeps the tap formula
# defaults (loopback 127.0.0.1:18127, plain HTTP).
export var_vert_host="${var_vert_host:-}"
export var_vert_port="${var_vert_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/vert-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="vert"
var_install="${NSAPP}-install"
color
catch_errors

# VERT_HOST/VERT_PORT from the per-service env file (operator-editable),
# falling back to the tap formula loopback bind 127.0.0.1:18127 when
# unset or malformed.
readonly VERT_ENV_FILE="/opt/vert/vert.env"
readonly VERT_DEFAULT_HOST="127.0.0.1"
readonly VERT_DEFAULT_PORT="18127"
readonly VERT_INSTALL_DIR="/opt/vert"

vert_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$VERT_ENV_FILE" 2>/dev/null | tail -n 1
}

vert_config_host() {
  local host=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    host="$(vert_env_value VERT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$VERT_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

vert_config_port() {
  local port=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    port="$(vert_env_value VERT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$VERT_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$VERT_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
vert_probe_host() {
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

# Bounded site probe: nginx answers GET / with a 2xx or 3xx status once
# it is serving the static VERT site. Any other result keeps the loop
# going until the deadline.
vert_wait_for_site() {
  local probe_host port deadline code probe_url
  probe_host="$(vert_probe_host "$(vert_config_host)")"
  port="$(vert_config_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or nginx failed); keep probing.
      ;;
    esac
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or site-probe failure).
vert_rollback_and_probe() {
  if tap_pkg_rollback vert; then
    ln -sf /opt/vert/current/bin/vert /usr/local/bin/vert
    systemctl restart vert || true
    if vert_wait_for_site; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the site probe; check journalctl -u vert"
    fi
  else
    msg_error "Rollback failed; check journalctl -u vert"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/vert/current && ! -x /opt/vert/current/bin/vert ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (vert-latest / vert-<version>, never the repository-wide
  # latest), so point tap-pkg at the per-package rolling tag unless the
  # operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/vert-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"<version>":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="0.0.1.20261126202441-git5f014fb"
  local current_before=""
  current_before=$(readlink /opt/vert/current 2>/dev/null || true)
  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  if ! tap_pkg_update vert "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/vert/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      vert_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/vert/current/bin/vert /usr/local/bin/vert
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart vert; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    vert_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe GET / before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if vert_wait_for_site; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the GET / probe on the updated package; rolling back"
  vert_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Vert browser-based file converter (plain HTTP on the container address; nginx here has no TLS listener configured):%s\n%s%s%s port 18127%s\n%s%s The installer binds loopback 127.0.0.1:18127 by default (the tap formula service bind). For LAN or public use, set VERT_HOST/VERT_PORT in /opt/vert/vert.env (mode 0600), put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart vert. Do not expose the plain-HTTP bind raw to the internet; the PWA service worker and cross-origin isolated conversion paths require HTTPS or a loopback origin.%s\n%s%s There is no database, account system, or server-side state: image, audio, and document conversions run entirely in the browser with bundled WebAssembly, and settings/cache live in the browser. Nothing is stored on this host beyond the static site and the nginx runtime tree under /opt/vert/var/vert/run/nginx.%s\n%s%s Build-time configuration is baked into the package and cannot be changed at runtime without rebuilding it: analytics and Stripe donations are disabled; server-side video conversion defaults to upstream official vertd at vertd.vert.sh (Settings > VERTD instance URL can point at a self-hosted vertd instead), and the About page may fetch contributor data from api.github.com.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback vert && systemctl restart vert%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
