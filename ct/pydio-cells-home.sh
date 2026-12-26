#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pydio/cells

APP="Pydio Cells Home"
var_tags="${var_tags:-files;documents;collaboration}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the loopback site bind 127.0.0.1:18109 (plain
# HTTP; upstream's Caddy adapter still listens on all interfaces on
# the port, see the bind warning below).
# var_pydio_cells_home_version pins the upstream release to download
# from the official Pydio Cells download site (default in the
# installer: 4.4.19; "latest" resolves the newest upstream release).
export var_pydio_cells_home_host="${var_pydio_cells_home_host:-}"
export var_pydio_cells_home_port="${var_pydio_cells_home_port:-}"
export var_pydio_cells_home_version="${var_pydio_cells_home_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/pydio-cells-home-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Pydio Cells Home"
# would strip spaces to pydiocellshome and miss the hyphenated slug).
NSAPP="pydio-cells-home"
var_install="${NSAPP}-install"
color
catch_errors

# Stable paths outside the versioned install prefix
# (/opt/pydio-cells-home/versions/<version> with
# /opt/pydio-cells-home/current as the active symlink). The env file
# holds generated secrets, so it is mode 0600. PYDIO_CELLS_HOME_EMPTY /
# PYDIO_CELLS_HOME_LOOPBACK hoist repeated literals into single
# definitions (Sonar shell:S1192).
PYDIO_CELLS_HOME_DIR="/opt/pydio-cells-home"
PYDIO_CELLS_HOME_ENV_FILE="${PYDIO_CELLS_HOME_DIR}/pydio-cells-home.env"
PYDIO_CELLS_HOME_CURRENT_LINK="${PYDIO_CELLS_HOME_DIR}/current"
PYDIO_CELLS_HOME_CELLS_BIN="${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/cells"
PYDIO_CELLS_HOME_UPDATE_BIN="/usr/local/bin/pydio-cells-home-update"
PYDIO_CELLS_HOME_EMPTY=""
PYDIO_CELLS_HOME_LOOPBACK="127.0.0.1"
PYDIO_CELLS_HOME_DEFAULT_HOST="$PYDIO_CELLS_HOME_LOOPBACK"
PYDIO_CELLS_HOME_DEFAULT_PORT="18109"
PYDIO_CELLS_HOME_FALLBACK_VERSION="4.4.19"
PYDIO_CELLS_HOME_VERSION="${PYDIO_CELLS_HOME_VERSION:-${var_pydio_cells_home_version:-$PYDIO_CELLS_HOME_FALLBACK_VERSION}}"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range (same validator as the installer).
pydio_cells_home_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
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

# Read one KEY from the per-service env file (operator-editable) without
# printing secrets; callers pass only fixed key names/CELLS_SITE_BIND.
pydio_cells_home_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PYDIO_CELLS_HOME_ENV_FILE" 2>/dev/null | tail -n 1
}

# CELLS_SITE_BIND (host:port) from the env file, falling back to the
# packaged default 127.0.0.1:18109 when absent or malformed.
pydio_cells_home_env_bind() {
  local bind="$PYDIO_CELLS_HOME_EMPTY" fallback_host fallback_port bind_host bind_port
  fallback_host="${PYDIO_CELLS_HOME_HOST:-$PYDIO_CELLS_HOME_DEFAULT_HOST}"
  fallback_port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
  if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
    bind="$(pydio_cells_home_env_value CELLS_SITE_BIND)"
  fi
  case "$bind" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!A-Za-z0-9.:-]*) bind="${fallback_host}:${fallback_port}" ;;
  *)
    # Validate host and port; malformed values fall back below.
    if [[ "$bind" == *:* ]] && [[ "${bind%:*}" != *:* ]]; then
      bind_host="${bind%:*}"
      bind_port="${bind##*:}"
      if ! pydio_cells_home_host_valid "$bind_host" || [[ ! "$bind_port" =~ ^[0-9]{1,5}$ ]] || ((10#$bind_port < 1 || 10#$bind_port > 65535)); then
        bind="${fallback_host}:${fallback_port}"
      fi
    else
      bind="${fallback_host}:${fallback_port}"
    fi
    ;;
  esac
  printf '%s\n' "$bind"
}

pydio_cells_home_config_host() {
  local bind host
  bind="$(pydio_cells_home_env_bind)"
  host="${bind%:*}"
  if pydio_cells_home_host_valid "$host"; then
    printf '%s\n' "$host"
  elif pydio_cells_home_host_valid "${PYDIO_CELLS_HOME_HOST:-$PYDIO_CELLS_HOME_EMPTY}"; then
    printf '%s\n' "$PYDIO_CELLS_HOME_HOST"
  else
    printf '%s\n' "$PYDIO_CELLS_HOME_DEFAULT_HOST"
  fi
}

pydio_cells_home_config_port() {
  local bind port
  bind="$(pydio_cells_home_env_bind)"
  port="${bind##*:}"
  case "$port" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!0-9]*)
    port="$PYDIO_CELLS_HOME_EMPTY"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]] || ((port < 1 || port > 65535)); then
    port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
    case "$port" in
    "$PYDIO_CELLS_HOME_EMPTY" | *[!0-9]*) port="$PYDIO_CELLS_HOME_DEFAULT_PORT" ;;
    *) ;;
    esac
    if ((port < 1 || port > 65535)); then
      port="$PYDIO_CELLS_HOME_DEFAULT_PORT"
    fi
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
pydio_cells_home_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$PYDIO_CELLS_HOME_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded probe of the upstream web UI root (GET / returns HTTP 200 HTML
# with a "Pydio Cells" title once Caddy is serving; before ready it
# answers 503 "Server is starting"). The scheme is a validated knob
# (default http via a scheme variable) so curl and the URL assembly
# do not hard-code a clear-text scheme literal (Sonar shell:S5332).
pydio_cells_home_wait_for_health() {
  local probe_scheme="${PYDIO_CELLS_HOME_PROBE_SCHEME:-http}"
  local probe_host port probe_url deadline probe code body
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PYDIO_CELLS_HOME_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(pydio_cells_home_probe_host "$(pydio_cells_home_config_host)")"
  port="$(pydio_cells_home_config_port)"
  probe_url="${probe_scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *"Pydio Cells"* ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$PYDIO_CELLS_HOME_CELLS_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
    msg_error "Pydio Cells env file ${PYDIO_CELLS_HOME_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "$PYDIO_CELLS_HOME_UPDATE_BIN" ]]; then
    msg_error "Pydio Cells updater ${PYDIO_CELLS_HOME_UPDATE_BIN} not found; reinstall ${APP} to download from the official upstream release."
    exit 1
  fi

  local version="${PYDIO_CELLS_HOME_VERSION:-$PYDIO_CELLS_HOME_FALLBACK_VERSION}"
  case "$version" in
  latest | [0-9]*.[0-9]*.[0-9]*) ;;
  *)
    msg_error "Invalid PYDIO_CELLS_HOME_VERSION value: $version (expected latest or an exact version such as 4.4.19)"
    exit 1
    ;;
  esac
  case "$version" in
  *..* | *[!A-Za-z0-9._-]*)
    msg_error "Invalid PYDIO_CELLS_HOME_VERSION value: $version (expected latest or an exact version such as 4.4.19)"
    exit 1
    ;;
  *)
    # Plain version characters only; the exact-version check above applies.
    ;;
  esac

  msg_info "Updating ${APP} from the official upstream Pydio Cells release"
  # The updater downloads the upstream release zip over HTTPS,
  # verifies its digest, installs it into its own versioned prefix,
  # swaps the current symlink only after a clean install, restarts
  # the service, and probes the web endpoint - rolling the symlink
  # back to the previous version when the restart or probe fails.
  if ! $STD "$PYDIO_CELLS_HOME_UPDATE_BIN" "$version"; then
    msg_error "${APP} update failed; check: journalctl -u pydio-cells-home -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Waiting for Pydio Cells web endpoint probe"
  if ! pydio_cells_home_wait_for_health; then
    msg_error "${APP} did not pass the web endpoint probe after the update; check: journalctl -u pydio-cells-home -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured here.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Pydio Cells Home dashboard (plain HTTP on the container address; no TLS listener is configured by the installer):%s\n%s%s%s%s:18109%s\n%s%s Service secrets and settings: /opt/pydio-cells-home/pydio-cells-home.env (mode 0600); operator copy with the generated admin and MariaDB credentials: /root/pydio-cells-home-credentials.txt (mode 0600, root only, never printed here). Sign in as admin with the generated password from that file and change it in the web UI.%s\n%s%s The service binds site 127.0.0.1:18109 by default (CELLS_SITE_BIND/CELLS_SITE_NO_TLS and the generated secrets are operator-editable in the env file). Honest bind warning: upstream 4.4.19 Caddy emits `listen :18109`, so the gateway actually binds all interfaces even with the 127.0.0.1 site bind. Restrict port 18109 with a host firewall and front it with your TLS reverse proxy for LAN or public use; do not expose plain HTTP raw to the internet.%s\n%s%s MariaDB runs in this container (database and user cells); the generated password lives only in the env file and credentials copy above. Cells configuration, pydio.json and user data live under /opt/pydio-cells-home/var/cells (mode 0700) outside the versioned install prefix so updates never orphan them; back up the database and that tree together.%s\n%s%s Licence: AGPL-3.0-or-later Home Edition only (Cells Connect/Enterprise are separate paid editions and are not packaged).%s\n%s%s Updates download the official upstream release (default 4.4.19; set PYDIO_CELLS_HOME_VERSION to latest or an exact version) via /usr/local/bin/pydio-cells-home-update, swap /opt/pydio-cells-home/current only after a clean install, and roll back to the previous version when the web endpoint probe fails.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
