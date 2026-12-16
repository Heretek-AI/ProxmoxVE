#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/yumata/lampa

APP="Lampa"
var_tags="${var_tags:-media;streaming;frontend}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_lampa_host / var_lampa_port before creating the container to
# change the bind the launcher renders; empty keeps the tap formula
# defaults (loopback 127.0.0.1:18064, plain HTTP).
export var_lampa_host="${var_lampa_host:-}"
export var_lampa_port="${var_lampa_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/lampa-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="lampa"
var_install="${NSAPP}-install"
color
catch_errors

# LAMPA_HOST/LAMPA_PORT from the per-service env file (operator-editable),
# falling back to the tap formula loopback bind 127.0.0.1:18064 when
# unset or malformed.
LAMPA_ENV_FILE="/opt/lampa/lampa.env"

lampa_env_value() {
  local key="$1" raw
  raw="$(sed -n "s/^${key}=//p" "$LAMPA_ENV_FILE" 2>/dev/null | tail -n 1)"
  case "$raw" in
  \"*\")
    raw="${raw#\"}"
    raw="${raw%\"}"
    ;;
  \'*\')
    raw="${raw#\'}"
    raw="${raw%\'}"
    ;;
  *) ;;
  esac
  printf '%s\n' "$raw"
}

lampa_config_host() {
  local host=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    host="$(lampa_env_value LAMPA_HOST)"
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

lampa_config_port() {
  local port="" digits=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    port="$(lampa_env_value LAMPA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="" ;;
  *) ;;
  esac
  digits="${port#"${port%%[!0]*}"}"
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    port="18064"
  else
    port="$digits"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
lampa_probe_host() {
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

# One bounded probe of the static site. nginx answers GET / with HTTP
# 200 and the pinned index.html contains the Lampa title once serving.
# The probe checks both the status and the body token.
lampa_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"Lampa"* ]]
}

lampa_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(lampa_probe_host "$(lampa_config_host)")"
  port="$(lampa_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if lampa_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
lampa_rollback_and_probe() {
  if tap_pkg_rollback lampa; then
    ln -sf /opt/lampa/current/bin/lampa /usr/local/bin/lampa
    systemctl restart lampa || true
    if lampa_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the site probe; check journalctl -u lampa"
    fi
  else
    msg_error "Rollback failed; check journalctl -u lampa"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/lampa/current && ! -x /opt/lampa/current/bin/lampa ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$LAMPA_ENV_FILE" ]]; then
    msg_error "Lampa env file ${LAMPA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (lampa-latest / lampa-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lampa-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.5.3.20261213070401-gita299315":{"linux-x86_64":{...}}}}),
  # so resolving "latest" finds no entry and fails closed. Keep the pin
  # in step with homebrew-tap pkg/packages.json; a newer tap build is
  # picked up when this script's pin is bumped.
  local version="3.5.3.20261213070401-gita299315"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before="" current_after=""
  current_before=$(readlink /opt/lampa/current 2>/dev/null || true)
  if ! tap_pkg_update lampa "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/lampa/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      lampa_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  # tap_pkg_update also succeeds when current already names the pinned
  # version (it leaves .previous pointing at an older install). Track
  # whether this attempt actually changed the active version so a later
  # restart/probe failure does not roll back an unchanged selection.
  local activated="false"
  current_after=$(readlink /opt/lampa/current 2>/dev/null || true)
  if [[ "$current_after" != "$current_before" ]]; then
    activated="true"
  fi
  ln -sf /opt/lampa/current/bin/lampa /usr/local/bin/lampa
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart lampa; then
    if [[ "$activated" == "true" ]]; then
      msg_error "Failed to restart ${APP} on the updated package; rolling back"
      lampa_rollback_and_probe
    else
      msg_error "Failed to restart ${APP}; this update did not change the active version, keeping it unchanged"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe GET / before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if lampa_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  if [[ "$activated" == "true" ]]; then
    msg_error "${APP} did not pass the site probe on the updated package; rolling back"
    lampa_rollback_and_probe
  else
    msg_error "${APP} did not pass the site probe; this update did not change the active version, keeping it unchanged"
  fi
  exit 1
}

start
build_container
description

readonly LAMPA_LOOPBACK_URL="http://127.0.0.1:18064/"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Lampa static web client (plain HTTP on the container bind; nginx here has no TLS listener configured). Default loopback URL:%s\n%s%s%s%s%s\n%s%s The installer binds loopback 127.0.0.1:18064 by default (the tap formula service bind). For LAN or public use set LAMPA_HOST/LAMPA_PORT in /opt/lampa/lampa.env (mode 0600), put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart lampa. Do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Honest scope: Lampa is a pure static frontend with no backend, database, or server-side state. Catalog data and playback run in the browser against third-party sources (by default the public CUB API cub.best/cub.black) plus any plugins or optional Lampac backend you configure in the app (Lampac is a separate .NET app not packaged here). Serving it locally does not make content offline and does not add a media library; settings, profile, and bookmarks live in browser localStorage on each device, and only nginx logs render on this host under /opt/lampa/var/lampa/run/nginx/logs.%s\n%s%s The MSX entry /opt/lampa/current/libexec/site/msx/start.json is baked for http://127.0.0.1:18064/: behind a reverse proxy or whenever LAMPA_HOST/LAMPA_PORT change the bind, edit it to the reachable origin if you use the MSX client.%s\n%s%s The service state (nginx config and logs) lives under /opt/lampa/var/lampa outside the versioned tap keg; the env file is preserved across reinstalls. Updates pin exact version 3.5.3.20261213070401-gita299315 (the tap release manifest is releases-shaped so latest resolution fails closed) and roll back on restart/probe failure. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback lampa && systemctl restart lampa%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL}" \
  "${INFO}" "${YW}" "${CL}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${LAMPA_LOOPBACK_URL}" "${CL}" \
  "${INFO}" "${YW}" "${CL}" \
  "${INFO}" "${YW}" "${CL}" \
  "${INFO}" "${YW}" "${CL}" \
  "${INFO}" "${YW}" "${CL}"
echo -e "${_cs_footer}"
