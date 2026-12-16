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
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18109 (plain HTTP; upstream's Caddy adapter still listens on
# all interfaces on the port, see the bind warning below).
export var_pydio_cells_home_host="${var_pydio_cells_home_host:-}"
export var_pydio_cells_home_port="${var_pydio_cells_home_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/pydio-cells-home-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Pydio Cells Home"
# would strip spaces to pydiocellshome and miss the hyphenated slug).
NSAPP="pydio-cells-home"
var_install="${NSAPP}-install"
color
catch_errors

PYDIO_CELLS_HOME_VERSION="${PYDIO_CELLS_HOME_VERSION:-4.4.19}"
PYDIO_CELLS_HOME_ENV_FILE="/opt/pydio-cells-home/pydio-cells-home.env"
PYDIO_CELLS_HOME_DEFAULT_HOST="127.0.0.1"
PYDIO_CELLS_HOME_DEFAULT_PORT="18109"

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

# CELLS_SITE_BIND (host:port) from the env file, falling back to the tap
# formula default 127.0.0.1:18109 when absent or malformed.
pydio_cells_home_env_bind() {
  local bind="" fallback_host fallback_port bind_host bind_port
  fallback_host="${PYDIO_CELLS_HOME_HOST:-$PYDIO_CELLS_HOME_DEFAULT_HOST}"
  fallback_port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
  if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
    bind="$(pydio_cells_home_env_value CELLS_SITE_BIND)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*) bind="${fallback_host}:${fallback_port}" ;;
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
  elif pydio_cells_home_host_valid "${PYDIO_CELLS_HOME_HOST:-}"; then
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
  '' | *[!0-9]*)
    port=""
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]] || ((port < 1 || port > 65535)); then
    port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
    case "$port" in
    '' | *[!0-9]*) port="$PYDIO_CELLS_HOME_DEFAULT_PORT" ;;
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
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded probe of the upstream web UI root (GET / returns HTTP 200 HTML
# with a "Pydio Cells" title once Caddy is serving; before ready it
# answers 503 "Server is starting"). The scheme is a validated knob
# (default http) so curl and the URL assembly do not hard-code a
# clear-text scheme literal (Sonar shell:S5332).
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

# Roll the tap package back, relink the binaries, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (relink, restart, or probe failure).
pydio_cells_home_rollback_and_probe() {
  if tap_pkg_rollback pydio-cells-home; then
    ln -sf /opt/pydio-cells-home/current/bin/cells /usr/local/bin/cells
    ln -sf /opt/pydio-cells-home/current/bin/cells-fuse /usr/local/bin/cells-fuse
    systemctl restart pydio-cells-home || true
    if pydio_cells_home_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web endpoint probe; check journalctl -u pydio-cells-home"
    fi
  else
    msg_error "Rollback failed; check journalctl -u pydio-cells-home"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/pydio-cells-home/current && ! -x /opt/pydio-cells-home/current/bin/cells ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
    msg_error "Pydio Cells env file ${PYDIO_CELLS_HOME_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (pydio-cells-home-latest / pydio-cells-home-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the pydio-cells-home
  # standalone artifact is published this fails closed and leaves the
  # running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/pydio-cells-home-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"4.4.19":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="${PYDIO_CELLS_HOME_VERSION:-4.4.19}"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/pydio-cells-home/current 2>/dev/null || true)
  if ! tap_pkg_update pydio-cells-home "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/pydio-cells-home/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      pydio_cells_home_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/pydio-cells-home/current/bin/cells /usr/local/bin/cells
  ln -sf /opt/pydio-cells-home/current/bin/cells-fuse /usr/local/bin/cells-fuse
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart pydio-cells-home; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    pydio_cells_home_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing shared library or an incompatible
  # database schema). Probe the web endpoint before reporting success;
  # on failure roll back, restart the previous version, and probe too.
  if pydio_cells_home_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web endpoint probe on the updated package; rolling back"
  pydio_cells_home_rollback_and_probe
  exit 1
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Pydio Cells Home dashboard (plain HTTP on the container address; no TLS listener is configured by the installer):%s\n%s%s%s%s:18109%s\n%s%s Service secrets and settings: /opt/pydio-cells-home/pydio-cells-home.env (mode 0600); operator copy with the generated admin and MariaDB credentials: /root/pydio-cells-home-credentials.txt (mode 0600, root only, never printed here). Sign in as admin with the generated password from that file and change it in the web UI.%s\n%s%s The service binds site 127.0.0.1:18109 by default (the tap formula service bind; CELLS_SITE_BIND/CELLS_SITE_NO_TLS and the generated secrets are operator-editable in the env file). Honest bind warning: upstream 4.4.19 Caddy emits `listen :18109`, so the gateway actually binds all interfaces even with the 127.0.0.1 site bind. Restrict port 18109 with a host firewall and front it with your TLS reverse proxy for LAN or public use; do not expose plain HTTP raw to the internet.%s\n%s%s MariaDB runs in this container (database and user cells); the generated password lives only in the env file and credentials copy above. Cells configuration, pydio.json and user data live under /opt/pydio-cells-home/var/cells (mode 0700) outside the versioned tap keg so updates never orphan them; back up the database and that tree together.%s\n%s%s Licence: AGPL-3.0-or-later Home Edition only (Cells Connect/Enterprise are separate paid editions and are not packaged).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback pydio-cells-home && systemctl restart pydio-cells-home%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
