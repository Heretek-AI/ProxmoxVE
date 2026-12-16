#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/WebODM/WebODM

APP="Web OpenDroneMap"
var_tags="${var_tags:-drone;mapping;gis;photogrammetry}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18145 (plain HTTP; put a TLS reverse proxy in front before
# any non-loopback bind).
export var_web_opendronemap_host="${var_web_opendronemap_host:-}"
export var_web_opendronemap_port="${var_web_opendronemap_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/web-opendronemap-install.sh
# regardless of how variables() derives NSAPP/var_install from APP.
NSAPP="web-opendronemap"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file (mode 0600) outside the versioned tap keg.
WEB_OPENDRONEMAP_ENV_FILE="/opt/web-opendronemap/web-opendronemap.env"
WEB_OPENDRONEMAP_BIN="/opt/web-opendronemap/current/bin/web-opendronemap"
WEB_OPENDRONEMAP_DEFAULT_PORT="18145"
WEB_OPENDRONEMAP_DEFAULT_HOST="127.0.0.1"

web_opendronemap_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WEB_OPENDRONEMAP_ENV_FILE" 2>/dev/null | tail -n 1
}

web_opendronemap_env_host() {
  local host=""
  if [[ -s "$WEB_OPENDRONEMAP_ENV_FILE" ]]; then
    host="$(web_opendronemap_env_value WEBODM_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$WEB_OPENDRONEMAP_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

web_opendronemap_env_port() {
  local port=""
  if [[ -s "$WEB_OPENDRONEMAP_ENV_FILE" ]]; then
    port="$(web_opendronemap_env_value WEBODM_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$WEB_OPENDRONEMAP_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$WEB_OPENDRONEMAP_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
web_opendronemap_probe_host() {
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

# Validated probe scheme knob (Sonar shell:S5332): the packaged nginx
# frontend serves plain HTTP only (no TLS listener), so default http and
# require an explicit override only when a TLS terminator sits in front
# of the configured bind.
web_opendronemap_probe_scheme() {
  local scheme="${WEBODM_PROBE_SCHEME:-http}"
  case "$scheme" in
  http | https)
    printf '%s\n' "$scheme"
    ;;
  *)
    printf 'Invalid WEBODM_PROBE_SCHEME: %s (expected http or https)\n' "$scheme" >&2
    return 1
    ;;
  esac
}

# Bounded readiness probe: GET / answers with a 2xx/3xx redirect once
# Django has booted and is serving (the root redirects to /welcome/ or
# /login/; a database/boot failure answers 500). Bounded to 5s per try
# with a 180s deadline; any other status keeps polling.
web_opendronemap_wait_for_health() {
  local probe_host port scheme probe_url deadline status_code headers
  probe_host="$(web_opendronemap_probe_host "$(web_opendronemap_env_host)")"
  port="$(web_opendronemap_env_port)"
  scheme="$(web_opendronemap_probe_scheme)" || return 1
  probe_url="${scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    headers="$(curl -sS -D - -o /dev/null \
      --proto "=${scheme}" --proto-redir "=${scheme}" \
      --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    status_code="$(printf '%s\n' "$headers" | awk 'NR==1 {print $2}')"
    case "$status_code" in
    2* | 3*) return 0 ;;
    *)
      # Not serving yet; keep polling until the deadline.
      ;;
    esac
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (setup, migrate, restart, or probe failure).
web_opendronemap_rollback_and_probe() {
  if tap_pkg_rollback web-opendronemap; then
    ln -sf "$WEB_OPENDRONEMAP_BIN" /usr/local/bin/web-opendronemap
    systemctl restart web-opendronemap || true
    if web_opendronemap_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the / health probe; check journalctl -u web-opendronemap"
    fi
  else
    msg_error "Rollback failed; check journalctl -u web-opendronemap"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/web-opendronemap/current && ! -x "$WEB_OPENDRONEMAP_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$WEB_OPENDRONEMAP_ENV_FILE" ]]; then
    msg_error "WebODM env file ${WEB_OPENDRONEMAP_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # Standalone runtime prerequisites: CPython 3.14, nginx and
  # gdal-config are resolved from PATH by the relocated launcher and
  # first-run bootstrap. Fail before touching the tap package when the
  # host is missing them.
  local py_minor
  py_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  if [[ "$py_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${py_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    msg_error "${APP} requires nginx on PATH; reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v gdal-config >/dev/null 2>&1; then
    msg_error "${APP} requires gdal-config (gdal development tools) on PATH to rebuild the Python GIS bindings; reinstall ${APP}."
    exit 1
  fi
  unset py_minor

  # The standalone publish job creates per-package rolling/versioned
  # releases (web-opendronemap-latest / web-opendronemap-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/web-opendronemap-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"4.1.1":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="4.1.1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before="" current_after=""
  current_before=$(readlink /opt/web-opendronemap/current 2>/dev/null || true)
  if ! tap_pkg_update web-opendronemap "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/web-opendronemap/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      web_opendronemap_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "$WEB_OPENDRONEMAP_BIN" /usr/local/bin/web-opendronemap
  msg_ok "Updated ${APP} package"

  # Refresh the private Python runtime/app copy for the new package
  # version while the service is still stopped (setup may download and
  # compile GIS wheels; the env file supplies WEBODM_VAR).
  systemctl stop web-opendronemap || true
  if ! (
    set -a
    # shellcheck source=/dev/null
    source "$WEB_OPENDRONEMAP_ENV_FILE"
    set +a
    /usr/local/bin/web-opendronemap setup
  ); then
    msg_error "WebODM runtime setup failed for the updated package; rolling back"
    web_opendronemap_rollback_and_probe
    exit 1
  fi
  msg_ok "Prepared WebODM runtime for the updated package"

  msg_info "Running WebODM database migrations (manage.py migrate)"
  if ! (
    set -a
    # shellcheck source=/dev/null
    source "$WEB_OPENDRONEMAP_ENV_FILE"
    set +a
    /usr/local/bin/web-opendronemap migrate
  ); then
    msg_error "Django migrate failed on the updated package; rolling back"
    web_opendronemap_rollback_and_probe
    exit 1
  fi
  msg_ok "WebODM database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart web-opendronemap; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    web_opendronemap_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a boot/database error). Probe the root redirect
  # before reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if web_opendronemap_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the / health probe on the updated package; rolling back"
  web_opendronemap_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s WebODM dashboard (plain HTTP on the container address; the packaged nginx frontend has no TLS listener configured):%s\n%s%s%s%s:18145%s\n%s%s Service env file and generated secrets: /opt/web-opendronemap/web-opendronemap.env (mode 0600, root only, never printed); PostgreSQL 18 and Redis run in this container (database/user webodm, loopback-only Redis requirepass).%s\n%s%s First visit creates the administrator at /welcome/; there are no default credentials. Add an external ODX processing node (webodm/nodeodx on another host/VM) in the UI or with: web-opendronemap addnode <host> 3000 --label odx-1 (WO_DEFAULT_NODES defaults 0; processing tasks need a reachable node).%s\n%s%s Configure with WEBODM_HOST/WEBODM_PORT in /opt/web-opendronemap/web-opendronemap.env (loopback 127.0.0.1:18145 default; operator edits are preserved across updates), then systemctl restart web-opendronemap. Front it with a TLS reverse proxy for LAN/public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s First-run Python 3.14 runtime lives under /opt/web-opendronemap/var (venv, app copy, media); setup logs at /opt/web-opendronemap/var/web-opendronemap/setup.log. Entwine, splat-tools and cnxt are not packaged (point-cloud EPT tiling logs a warning; pdal/ffmpeg cover exports and video). Licence: AGPL-3.0-only.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback web-opendronemap && systemctl restart web-opendronemap%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
