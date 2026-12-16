#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MacRimi/ProxMenux

APP="ProxMenux"
var_tags="${var_tags:-monitoring;proxmox;dashboard}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_proxmenux_host / var_proxmenux_port before creating the
# container to change the Monitor bind; empty keeps the tap formula
# loopback bind 127.0.0.1:18111 (plain HTTP).
export var_proxmenux_host="${var_proxmenux_host:-}"
export var_proxmenux_port="${var_proxmenux_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/proxmenux-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="proxmenux"
var_install="${NSAPP}-install"
color
catch_errors

# PROXMENUX_MONITOR_HOST/PORT and PROXMENUX_HOME from the stable
# per-service env file outside the versioned tap keg (operator-editable,
# mode 0600), falling back to the tap formula service bind loopback
# 127.0.0.1:18111 when unset or malformed.
PROXMENUX_DIR="/opt/proxmenux"
PROXMENUX_ENV_FILE="${PROXMENUX_DIR}/proxmenux.env"
PROXMENUX_DEFAULT_HOST="127.0.0.1"
PROXMENUX_DEFAULT_PORT="18111"
PROXMENUX_HEALTH_MARKER="<title>ProxMenux Monitor</title>"

proxmenux_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PROXMENUX_ENV_FILE" 2>/dev/null | tail -n 1
}

proxmenux_config_host() {
  local host=""
  if [[ -s "$PROXMENUX_ENV_FILE" ]]; then
    host="$(proxmenux_env_value PROXMENUX_MONITOR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$PROXMENUX_DEFAULT_HOST"
    ;;
  *)
    # A validated host token passes through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

proxmenux_config_port() {
  local port=""
  if [[ -s "$PROXMENUX_ENV_FILE" ]]; then
    port="$(proxmenux_env_value PROXMENUX_MONITOR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$PROXMENUX_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PROXMENUX_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
proxmenux_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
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

# Bounded dashboard probe: GET / answers HTTP 200 with the built
# ProxMenux Monitor title once Flask is serving. The API /api/health
# route requires auth/setup selection, so the public static root is the
# reliable liveness probe. Any other result keeps looping until the
# deadline.
proxmenux_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"$PROXMENUX_HEALTH_MARKER"* ]]
}

proxmenux_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(proxmenux_probe_host "$(proxmenux_config_host)")"
  port="$(proxmenux_config_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if proxmenux_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap or fails the post-restart dashboard probe.
proxmenux_rollback_and_probe() {
  if tap_pkg_rollback proxmenux; then
    ln -sf /opt/proxmenux/current/bin/proxmenux /usr/local/bin/proxmenux
    systemctl restart proxmenux || true
    if proxmenux_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the Monitor dashboard probe; check journalctl -u proxmenux"
    fi
  else
    msg_error "Rollback failed; check journalctl -u proxmenux"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/proxmenux/current && ! -x /opt/proxmenux/current/bin/proxmenux ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PROXMENUX_ENV_FILE" ]]; then
    msg_error "ProxMenux env file ${PROXMENUX_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged Python wheel closure is CPython 3.13 (cp313); fail
  # before touching the tap package when the runtime is missing or has
  # a different minor.
  local python_minor=""
  python_minor="$(python3.13 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  if [[ "$python_minor" != "3.13" ]]; then
    msg_error "${APP} requires CPython 3.13 as python3.13 on PATH (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (proxmenux-latest / proxmenux-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/proxmenux-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.2.9":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json.
  local version="1.2.9"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/proxmenux/current 2>/dev/null || true)
  if ! tap_pkg_update proxmenux "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/proxmenux/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      proxmenux_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/proxmenux/current/bin/proxmenux /usr/local/bin/proxmenux
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart proxmenux; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback proxmenux; then
      ln -sf /opt/proxmenux/current/bin/proxmenux /usr/local/bin/proxmenux
      systemctl restart proxmenux || true
    else
      msg_error "Rollback failed; check journalctl -u proxmenux"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (missing python3.13, a bad build, a bind conflict). Probe the
  # dashboard root before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if proxmenux_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the Monitor dashboard probe on the updated package; rolling back"
  proxmenux_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} ProxMenux Monitor dashboard (plain HTTP on the container address; no TLS listener is configured):${CL}"
# Scheme-less banner: dashboard is plain HTTP behind the operator's own
# TLS reverse proxy; print the host and port separately to avoid a
# scheme-less host:port literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL} ${INFO}${YW}port 18111${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18111 by default (the tap formula bind; upstream's AppImage hardcodes all-interfaces 8008). Override PROXMENUX_MONITOR_HOST/PROXMENUX_MONITOR_PORT in /opt/proxmenux/proxmenux.env and restart: systemctl restart proxmenux. Front the loopback port with your own TLS reverse proxy for LAN or public use; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} First visit requires the one-time setup code stored in /opt/proxmenux/proxmenux.env (PROXMENUX_MONITOR_SETUP_CODE, mode 0600) and /root/proxmenux-credentials.txt (mode 0600, root only); it is never printed here. Use it on the first page to choose the access mode or create the admin account.${CL}"
echo -e "${INFO}${YW} State, auth.json and SQLite databases live under /opt/proxmenux/var/proxmenux (PROXMENUX_HOME in the env file), outside the versioned tap keg, so updates preserve them. Back up /opt/proxmenux/proxmenux.env and /opt/proxmenux/var/proxmenux together.${CL}"
echo -e "${INFO}${YW} Honest scope: ProxMenux is a Proxmox VE host-management toolkit. Inside this LXC only the Monitor dashboard and local menu parts work; host-management features require a real Proxmox VE host with root access to /etc/pve, pvesh, qm/pct, systemd and the host kernel. Hardware/backup extras use the apt-installed borgbackup, ipmitool, lm-sensors and nut-client tools.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 1.2.9 (proxmenux-latest is a releases-shaped manifest, so 'latest' fails closed), restart the service, and gate on the bounded dashboard probe, rolling back on failure. The upstream in-menu self-update is disabled (menu runs --offline). License: GPL-3.0.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback proxmenux && systemctl restart proxmenux${CL}"
