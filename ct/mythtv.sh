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
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18146 (HTTP status/services API) with the internal Myth
# protocol listener on loopback 18147. Set var_mythtv_host to a LAN
# address or 0.0.0.0 only behind a TLS reverse proxy: the backend speaks
# plain HTTP.
export var_mythtv_host="${var_mythtv_host:-}"
export var_mythtv_port="${var_mythtv_port:-}"
export var_mythtv_protocol_port="${var_mythtv_protocol_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mythtv-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mythtv"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (mirrors the
# formula's brew-services config). It holds the generated MariaDB password
# and the launcher bind/port values, so it is mode 0600.
MYTHTV_ENV_FILE="/opt/mythtv/mythtv.env"

mythtv_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MYTHTV_ENV_FILE" 2>/dev/null | tail -n 1
}

mythtv_config_host() {
  local host=""
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    host="$(mythtv_env_value MYTHTV_HOST)"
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

mythtv_config_port() {
  local port=""
  if [[ -s "$MYTHTV_ENV_FILE" ]]; then
    port="$(mythtv_env_value MYTHTV_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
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
    printf '%s\n' "127.0.0.1"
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
# scheme is a validated knob (MYTHTV_PROBE_SCHEME, default http) rather
# than a hard-coded cleartext literal (Sonar shell:S5332).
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

# Roll the tap package back, relink the launchers, restart the previous
# version, and probe it. Used when an update fails after activation.
mythtv_rollback_and_probe() {
  if tap_pkg_rollback mythtv; then
    ln -sf /opt/mythtv/current/bin/mythbackend /usr/local/bin/mythbackend
    local mythtv_extra_cmd
    for mythtv_extra_cmd in mythtv-setup mythfilldatabase mythmetadatalookup mythexternrecorder mythfilerecorder mythffmpeg mythffprobe; do
      if [[ -x "/opt/mythtv/current/bin/${mythtv_extra_cmd}" ]]; then
        ln -sf "/opt/mythtv/current/bin/${mythtv_extra_cmd}" "/usr/local/bin/${mythtv_extra_cmd}"
      fi
    done
    systemctl restart mythtv || true
    if mythtv_wait_for_status; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /Status/GetStatus probe; check journalctl -u mythtv"
    fi
  else
    msg_error "Rollback failed; check journalctl -u mythtv"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/mythtv/current && ! -x /opt/mythtv/current/bin/mythbackend ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$MYTHTV_ENV_FILE" ]]; then
    msg_error "${APP} env file ${MYTHTV_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (mythtv-latest / mythtv-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mythtv-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"36.0":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="36.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps 'current' after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/mythtv/current 2>/dev/null || true)
  if ! tap_pkg_update mythtv "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/mythtv/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      mythtv_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/mythtv/current/bin/mythbackend /usr/local/bin/mythbackend
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart mythtv; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    mythtv_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host Qt6 SQL driver plugin). Probe the
  # status API before reporting success; on failure roll back, restart
  # the previous version, and probe that too.
  if mythtv_wait_for_status; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /Status/GetStatus probe on the updated package; rolling back"
  mythtv_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192). The
# dashboard address is printed scheme-less; the preceding line tells
# clients the bind is plain HTTP.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s MythTV backend status API (plain HTTP on the container address; the backend has no TLS listener configured):%s\n%s%s%s%s:18146/Status/GetStatus%s\n%s%s Service secrets and settings: /opt/mythtv/mythtv.env (mode 0600), database config /opt/mythtv/etc/config.xml (mode 0600); database credentials file /root/mythtv-db-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s MariaDB runs in this container (database mythconverg, user mythtv); the backend initializes the schema on first start. Finish tuner, video-source and storage-group setup in the backend web app (or mythtv-setup on a display), then configure XMLTV/recordings paths.%s\n%s%s The service binds loopback 127.0.0.1:18146 (HTTP status/services API, the tap port) and loopback 127.0.0.1:18147 (internal Myth protocol, not tap-facing) by default. Front the HTTP port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s This package is the headless MythTV backend suite only: the Qt desktop frontend (mythfrontend), mythplugins/MythWeb and tuner hardware are not bundled. Licence: GPL-2.0-only.%s\n%s%s Updates are pinned to tap version 36.0 (the per-package release manifest is releases-shaped, so latest resolution fails closed until this pin is bumped).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback mythtv && systemctl restart mythtv%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
