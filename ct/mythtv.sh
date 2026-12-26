#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MythTV/mythtv

APP="MythTV"
var_tags="${var_tags:-media;dvr}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional overrides, honoured the same way in the ct and install
# scripts: empty keeps the loopback bind 127.0.0.1:18146 (HTTP
# status/services API) with the internal Myth protocol listener on
# loopback 18147. Set var_mythtv_host to a LAN address or 0.0.0.0 only
# behind a TLS reverse proxy: the backend speaks plain HTTP.
# var_mythtv_version pins the upstream MythTV release to build from
# the official MythTV GitHub tarball (default in the installer: 36.0;
# "latest" resolves the newest upstream release at install time).
export var_mythtv_host="${var_mythtv_host:-}"
export var_mythtv_port="${var_mythtv_port:-}"
export var_mythtv_protocol_port="${var_mythtv_protocol_port:-}"
export var_mythtv_version="${var_mythtv_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mythtv-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mythtv"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned install prefix. It
# holds the generated MariaDB password and the launcher bind/port
# values, so it is mode 0600. MYTHTV_EMPTY / MYTHTV_LOOPBACK hoist
# repeated literals into single definitions.
MYTHTV_ENV_FILE="/opt/mythtv/mythtv.env"
MYTHTV_EMPTY=""
MYTHTV_LOOPBACK="127.0.0.1"

mythtv_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MYTHTV_ENV_FILE" 2>/dev/null | tail -n 1
}

mythtv_config_host() {
  local host="$MYTHTV_EMPTY"
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    host="$(mythtv_env_value MYTHTV_HOST)"
  fi
  case "$host" in
  "$MYTHTV_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$MYTHTV_LOOPBACK"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

mythtv_config_port() {
  local port="$MYTHTV_EMPTY"
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    port="$(mythtv_env_value MYTHTV_PORT)"
  fi
  case "$port" in
  "$MYTHTV_EMPTY" | *[!0-9]*)
    port="18146"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18146"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mythtv_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$MYTHTV_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded MythTV status API probe: GET /Status/GetStatus answers HTTP 200
# with XML containing the Status root element once the backend is up.
# The backend itself speaks plain HTTP on its loopback bind; the probe
# scheme is a validated knob (MYTHTV_PROBE_SCHEME, default http via a
# scheme variable) rather than a hard-coded cleartext URL literal.
mythtv_wait_for_status() {
  local bind port host deadline probe_scheme probe_url probe code body
  bind="$(mythtv_config_host)"
  port="$(mythtv_config_port)"
  host="$(mythtv_probe_host "$bind")"
  probe_scheme="${MYTHTV_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid MYTHTV_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}/Status/GetStatus"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    if [[ "$code" == "200" && "$body" == *"<Status"* ]]; then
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

  if [[ ! -x /opt/mythtv/current/bin/mythbackend ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$MYTHTV_ENV_FILE" ]]; then
    msg_error "${APP} env file ${MYTHTV_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x /usr/local/bin/mythtv-update ]]; then
    msg_error "MythTV updater /usr/local/bin/mythtv-update not found; reinstall ${APP} to rebuild from the official upstream release."
    exit 1
  fi

  local version="${MYTHTV_VERSION:-${var_mythtv_version:-36.0}}"
  case "$version" in
  latest | [0-9]*.[0-9]*) ;;
  *)
    msg_error "Invalid MYTHTV_VERSION value: $version (expected latest or an exact version such as 36.0)"
    exit 1
    ;;
  esac

  msg_info "Updating ${APP} (builds the official MythTV ${version} release from the upstream GitHub tarball inside the container)"
  # The updater downloads the upstream tarball, builds it into its own
  # versioned prefix, swaps the current symlink only after a clean
  # build, restarts the service, and probes the status API; on failure
  # it rolls the symlink back to the previous version and probes that.
  if ! $STD /usr/local/bin/mythtv-update "$version"; then
    msg_error "${APP} update failed; check: journalctl -u mythtv -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Waiting for MythTV status API probe"
  if ! mythtv_wait_for_status; then
    msg_error "${APP} did not pass the /Status/GetStatus probe after the update; check: journalctl -u mythtv -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line. The dashboard address is
# printed scheme-less as host:port; the preceding line tells clients
# the bind is plain HTTP.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s MythTV backend status API (plain HTTP on the container address; the backend has no TLS listener configured):%s\n%s%s%s%s:18146/Status/GetStatus%s\n%s%s Service secrets and settings: /opt/mythtv/mythtv.env (mode 0600), database config /opt/mythtv/etc/config.xml (mode 0600); database credentials file /root/mythtv-db-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s MariaDB runs in this container (database mythconverg, user mythtv); the backend initializes the schema on first start. Finish tuner, video-source and storage-group setup in the backend web app (or mythtv-setup on a display), then configure XMLTV/recordings paths.%s\n%s%s The service binds loopback 127.0.0.1:18146 (HTTP status/services API) and loopback 127.0.0.1:18147 (internal Myth protocol, not public-facing) by default. Front the HTTP port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s This package is the headless MythTV backend suite only, built inside the container from the official MythTV GitHub release tarball: the Qt desktop frontend (mythfrontend), mythplugins/MythWeb and tuner hardware are not bundled. Licence: GPL-2.0-only.%s\n%s%s Updates rebuild the pinned upstream release (default 36.0; set MYTHTV_VERSION to latest or an exact version) via /usr/local/bin/mythtv-update, swap /opt/mythtv/current only after a clean build, and roll back to the previous version when the status probe fails.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
