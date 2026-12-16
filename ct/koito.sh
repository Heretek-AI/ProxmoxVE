#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gabehf/Koito

APP="Koito"
var_tags="${var_tags:-music;scrobbler;media}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18117 (plain HTTP).
export var_koito_host="${var_koito_host:-}"
export var_koito_port="${var_koito_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/koito-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="koito"
var_install="${NSAPP}-install"
color
catch_errors

# HOSTNAME/PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback 127.0.0.1:18117
# when unset or malformed.
KOITO_ENV_FILE="/opt/koito/koito.env"

koito_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOITO_ENV_FILE" 2>/dev/null | tail -n 1
}

koito_config_host() {
  local host=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    host="$(koito_env_value KOITO_BIND_ADDR)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

koito_config_port() {
  local port=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    port="$(koito_env_value KOITO_LISTEN_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18117"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18117"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
koito_probe_host() {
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

# One bounded probe of the upstream health route. Koito serves
# GET /apis/web/v1/health (engine/routes.go) with HTTP 200 and an empty
# body once the ready flag is set, and 503 "not ready" before that.
koito_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

koito_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(koito_probe_host "$(koito_config_host)")"
  port="$(koito_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/apis/web/v1/health"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to HTTP;
    # the server has no TLS listener).
    probe_url="${probe_host}:${port}/apis/web/v1/health"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if koito_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version and probe it. Used when an update fails after the current swap
# (restart or probe failure).
koito_rollback_and_probe() {
  if tap_pkg_rollback koito; then
    ln -sf /opt/koito/current/bin/koito /usr/local/bin/koito
    systemctl restart koito || true
    if koito_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /apis/web/v1/health probe; check journalctl -u koito"
    fi
  else
    msg_error "Rollback failed; check journalctl -u koito"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/koito/current && ! -x /opt/koito/current/bin/koito ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$KOITO_ENV_FILE" ]]; then
    msg_error "${APP} env file ${KOITO_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (koito-latest / koito-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/koito-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.3.2":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="0.3.2"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/koito/current 2>/dev/null || true)
  if ! tap_pkg_update koito "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/koito/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      koito_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/koito/current/bin/koito /usr/local/bin/koito
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart koito; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    koito_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host libvips.so.42 or a bad build).
  # Probe the upstream health route before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if koito_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /apis/web/v1/health probe on the updated package; rolling back"
  koito_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192). The
# dashboard address is printed scheme-less; the preceding line tells
# clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Koito scrobbler dashboard (plain HTTP on the container address; the packaged Go server has no TLS listener configured):%s\n%s%s%s%s:18117%s\n%s%s Service environment: /opt/koito/koito.env (mode 0600); generated admin credentials operator copy: /root/koito-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s First start note: Koito logs the generated admin username/password to journalctl -u koito when it creates the default user. Sign in, change the admin password in the web UI (or run koito reset-password, which prints a random password once), then treat/rotate the journal entry as a secret.%s\n%s%s Database: embedded SQLite at /opt/koito/var/koito/config/koito.db (WAL, imports and image cache in the same mode-0700 directory); no external database is used and KOITO_DATABASE_URL must stay unset. Back up the whole config directory before updates.%s\n%s%s Bind: loopback 127.0.0.1:18117 by default (KOITO_BIND_ADDR/KOITO_LISTEN_PORT in the env file). For LAN or public use set them, front the port with your own TLS reverse proxy, and never expose the plain-HTTP bind raw to the internet.%s\n%s%s Bind overrides can be preset with var_koito_host / var_koito_port before creating the container. The launcher validates bind/port, requires KOITO_DEFAULT_PASSWORD (>=8 chars) and refuses to start without it.%s\n%s%s Outbound HTTPS requests go to MusicBrainz, Cover Art Archive and Deezer for metadata/cover art by default; optional relay/Subsonic/LastFM settings live in the env file. The server needs host libvips42t64 (Debian 13; libvips42 on bookworm, installed by this script).%s\n%s%s Updates run tap_pkg_update koito 0.3.2 (exact pinned version; the per-package release uses a releases-shaped manifest where latest fails closed), restart and probe /apis/web/v1/health, rolling back on failure.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback koito && systemctl restart koito%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
