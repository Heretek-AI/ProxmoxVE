#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ClaperCo/Claper

APP="Claper"
var_tags="${var_tags:-presentation;slides;polls;education}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_claper_base_url to the public origin (for example
# https://claper.example.com) before creating the container so generated
# URLs and cookies use it from the first boot; empty seeds the loopback
# launcher default http://127.0.0.1:18041. BASE_URL is read at boot, so it
# can also be changed afterwards in the env file followed by a service
# restart (old session cookies signed with the previous URL stop matching).
export var_claper_base_url="${var_claper_base_url:-}"
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18041 (plain HTTP). LISTEN_IP/PORT in the env file are
# operator-editable after install.
export var_claper_host="${var_claper_host:-}"
export var_claper_port="${var_claper_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/claper-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="claper"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services claper.env). The
# Claper launcher parses it itself when CLAPER_ENV_FILE is set (KEY=value
# without shell evaluation), so secrets never appear in the systemd unit.
CLAPER_ENV_FILE="/opt/claper/claper.env"

# Loopback, wildcard, ::, ::1, or a dotted-quad IPv4 address with each
# octet in range. Upstream config/runtime.exs parses LISTEN_IP with
# :inet.parse_address/1, so host names such as localhost are rejected.
claper_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | :: | ::1)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

claper_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit candidate; the range check below applies.
    ;;
  esac
  ((port >= 1 && port <= 65535))
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below. The file
# is not sourced: the launcher parses its lines verbatim so percent-encoded
# and metacharacter values reach Claper unchanged.
claper_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLAPER_ENV_FILE" 2>/dev/null | tail -n 1
}

# LISTEN_IP/PORT from the env file (operator-editable), falling back to
# the tap formula service bind loopback 127.0.0.1:18041 when unset or
# malformed.
claper_config_host() {
  local host="" fallback="${CLAPER_HOST:-127.0.0.1}"
  if [[ -s "$CLAPER_ENV_FILE" ]]; then
    host="$(claper_env_value LISTEN_IP)"
  fi
  if ! claper_host_valid "$host"; then
    host="$fallback"
  fi
  printf '%s\n' "$host"
}

claper_config_port() {
  local port="" fallback="${CLAPER_PORT:-18041}"
  if [[ -s "$CLAPER_ENV_FILE" ]]; then
    port="$(claper_env_value PORT)"
  fi
  if ! claper_port_valid "$port"; then
    port="$fallback"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; ::1 and a specific LAN bind are probed directly.
claper_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.*)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Local probe URL for the root route GET /. Upstream mounts the
# attendee join LiveView at / (unauthenticated), which answers HTTP 200
# once Phoenix is serving and the database connection works. Loopback
# binds probe the literal loopback URL; ::1 and a specific LAN bind are
# probed scheme-less (curl defaults to plain HTTP, the only protocol
# this endpoint speaks behind the operator's TLS reverse proxy).
claper_probe_url() {
  local probe_host port
  probe_host="$(claper_probe_host "$(claper_config_host)")"
  port="$(claper_config_port)"
  case "$probe_host" in
  127.0.0.1)
    printf 'http://127.0.0.1:%s/\n' "$port"
    ;;
  *)
    printf '%s:%s/\n' "$probe_host" "$port"
    ;;
  esac
}

# One bounded probe of the root route: HTTP 200 proves the Phoenix
# endpoint is serving.
claper_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

claper_wait_for_health() {
  local deadline probe_url
  probe_url="$(claper_probe_url)"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if claper_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# The bundled crypto NIF links libcrypto.so.4 (OpenSSL 4); the host must
# provide it or resolve a self-contained bundle from the active package.
claper_libcrypto4_available() {
  if find "${CLAPER_CURRENT_DIR:-/opt/claper/current}" -name libcrypto.so.4 -type f -print -quit 2>/dev/null | grep -q .; then
    return 0
  fi
  ldconfig -p 2>/dev/null | grep -qE 'libcrypto\.so\.4([[:space:]]|$)' || return 1
}

# Run the pinned release's migration task (Claper.Release.migrate/0)
# with the launcher parsing the mode-0600 env file; never prints the URL.
claper_run_migrate() {
  local claper_bin="${CLAPER_BIN:-/usr/local/bin/claper}"
  CLAPER_ENV_FILE="$CLAPER_ENV_FILE" "$claper_bin" migrate
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
claper_rollback_and_probe() {
  if tap_pkg_rollback claper; then
    ln -sf /opt/claper/current/bin/claper /usr/local/bin/claper
    systemctl restart claper || true
    if claper_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the HTTP probe on /; check journalctl -u claper"
    fi
  else
    msg_error "Rollback failed; check journalctl -u claper"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/claper/current && ! -x /opt/claper/current/bin/claper ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$CLAPER_ENV_FILE" ]]; then
    msg_error "Claper env file ${CLAPER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! claper_libcrypto4_available; then
    msg_error "OpenSSL 4 libcrypto.so.4 provider is missing on this host; reinstall ${APP} to provision it or copy a libcrypto.so.4 into /usr/local/lib and run ldconfig."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (claper-latest / claper-3.3.0, never the repository-wide
  # latest; claper-latest publish is in flight), so point tap-pkg at the
  # rolling tag unless the operator preset TAP_RELEASE_BASE. Until the
  # claper standalone artifact is published this fails closed and leaves
  # the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/claper-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.3.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.3.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/claper/current 2>/dev/null || true)
  if ! tap_pkg_update claper "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/claper/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      claper_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/claper/current/bin/claper /usr/local/bin/claper
  msg_ok "Updated ${APP} package"

  msg_info "Running Claper database migrations (claper migrate)"
  # Migrations run against the stopped new version with PostgreSQL still
  # up: catch_errors stops only the app service, never the PostgreSQL
  # unit.
  systemctl stop claper || true
  if ! claper_run_migrate; then
    # Migrations are forward-only: a failed run may have applied some
    # migrations. Rolling the code back is best-effort; the probe below
    # confirms the previous version still serves.
    msg_error "claper migrate failed on the updated package; rolling back"
    claper_rollback_and_probe
    exit 1
  fi
  msg_ok "Claper database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart claper; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    claper_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing libcrypto.so.4 or a bad release build).
  # Probe the root route before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if claper_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the HTTP probe on / with the updated package; rolling back"
  claper_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Claper web interface (plain HTTP on its bind/port inside the container; upstream has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18041${CL}"
echo -e "${INFO}${YW} Default admin from claper seed: admin@claper.co / claper -- log in and change that password immediately.${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/claper/claper.env (mode 0600); operator copy with the generated credentials: /root/claper-credentials.txt (mode 0600, root only, never printed here).${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user claper); claper migrate and claper seed ran once at install, updates re-run migrate, and the generated password and SECRET_KEY_BASE are preserved across reinstalls.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18041 by default (the tap formula service bind; upstream's default is 0.0.0.0:4000). Set LISTEN_IP/PORT/BASE_URL in /opt/claper/claper.env for LAN/public use, front the bind with your own TLS reverse proxy on your public hostname, and restart: systemctl restart claper. BASE_URL is read at boot, so a change needs a restart. Do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Slide conversion tools installed: Ghostscript (gs), ImageMagick (magick/convert), and LibreOffice (libreoffice-impress for PPT/PPTX; PDF uploads need only the first two). The installer also provisioned the OpenSSL 4 libcrypto.so.4 provider; uploads live under /opt/claper/var/claper/uploads.${CL}"
echo -e "${INFO}${YW} Erlang distribution defaults off (RELEASE_DISTRIBUTION=none); remote/stop require an explicit sname/name opt-in plus a private per-install RELEASE_COOKIE. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback claper && systemctl restart claper${CL}"
