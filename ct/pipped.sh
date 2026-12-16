#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/TeamPiped/Piped

APP="Pipped"
var_tags="${var_tags:-media;youtube;privacy}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Piped needs three absolute hostnames (frontend, API, proxy); empty
# keeps the tap formula defaults localhost / pipedapi.localhost /
# pipedproxy.localhost with https:// URLs. Set the var_pipped_* host
# names (or URLs) to your public names before creating the container
# when the instance will be served behind a TLS reverse proxy.
export var_pipped_host="${var_pipped_host:-}"
export var_pipped_port="${var_pipped_port:-}"
export var_pipped_frontend_host="${var_pipped_frontend_host:-}"
export var_pipped_api_host="${var_pipped_api_host:-}"
export var_pipped_proxy_host="${var_pipped_proxy_host:-}"
export var_pipped_frontend_url="${var_pipped_frontend_url:-}"
export var_pipped_api_url="${var_pipped_api_url:-}"
export var_pipped_proxy_url="${var_pipped_proxy_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/pipped-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="pipped"
var_install="${NSAPP}-install"
color
catch_errors

PIPPED_ENV_FILE="/opt/pipped/pipped.env"
PIPPED_CONFIG_FILE="/opt/pipped/etc/pipped/config.properties"
PIPPED_VAR_DIR="/opt/pipped/var/pipped"

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed non-secret keys below.
pipped_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PIPPED_ENV_FILE" 2>/dev/null | tail -n 1
}

# PIPPED_HOST/PIPPED_PORT from the env file (operator-editable after
# install), falling back to the tap formula service bind loopback
# 127.0.0.1:18158 when unset or malformed.
pipped_env_host() {
  local host=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    host="$(pipped_env_value PIPPED_HOST)"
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

pipped_env_port() {
  local port=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    port="$(pipped_env_value PIPPED_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18158"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18158"
  fi
  printf '%s\n' "$port"
}

# One validated hostname value (PIPPED_FRONTEND_HOST, PIPPED_API_HOST,
# or PIPPED_PROXY_HOST) from the env file, falling back to the supplied
# formula default when unset or outside the plain hostname charset.
pipped_env_hostname() {
  local key="$1" fallback="$2" value=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    value="$(pipped_env_value "$key")"
  fi
  case "$value" in
  '' | *[!A-Za-z0-9._-]*)
    value="$fallback"
    ;;
  *)
    # Plain host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$value"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
pipped_probe_host() {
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

# Bounded readiness probe: the embedded nginx frontend must answer
# GET / (frontend Host) with HTTP 200 and GET /healthcheck on the API
# Host must answer HTTP 200 with body OK (the backend route opens a
# PostgreSQL session, so this gates Liquibase migrations and the DB).
pipped_wait_for_health() {
  local probe_host port frontend_host api_host deadline
  local probe_scheme curl_opts=() frontend_code probe_out api_code api_body
  probe_host="$(pipped_probe_host "$(pipped_env_host)")"
  port="$(pipped_env_port)"
  frontend_host="$(pipped_env_hostname PIPPED_FRONTEND_HOST localhost)"
  api_host="$(pipped_env_hostname PIPPED_API_HOST pipedapi.localhost)"
  # The embedded nginx router serves plain HTTP only (no TLS listener),
  # so the probe scheme is a validated knob (PIPPED_PROBE_SCHEME,
  # default http) instead of a hard-coded clear-text scheme literal.
  probe_scheme="${PIPPED_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PIPPED_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  curl_opts=(
    --proto "=${probe_scheme}"
    --proto-redir "=${probe_scheme}"
    --connect-timeout 2
    --max-time 5
  )
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    frontend_code="$(curl -sS "${curl_opts[@]}" -o /dev/null -w '%{http_code}' \
      -H "Host: ${frontend_host}" \
      "${probe_scheme}://${probe_host}:${port}/" 2>/dev/null || true)"
    probe_out="$(curl -sS "${curl_opts[@]}" -w '\n%{http_code}' \
      -H "Host: ${api_host}" \
      "${probe_scheme}://${probe_host}:${port}/healthcheck" 2>/dev/null || true)"
    api_code="${probe_out##*$'\n'}"
    api_body="${probe_out%$'\n'*}"
    if [[ "$frontend_code" == "200" && "$api_code" == "200" && "$api_body" == "OK" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (restart or probe failure).
pipped_rollback_and_probe() {
  if tap_pkg_rollback pipped; then
    ln -sf /opt/pipped/current/bin/pipped /usr/local/bin/pipped
    systemctl restart pipped || true
    if pipped_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the frontend/API health probe; check journalctl -u pipped"
    fi
  else
    msg_error "Rollback failed; check journalctl -u pipped"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/pipped/current && ! -x /opt/pipped/current/bin/pipped ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PIPPED_ENV_FILE" ]]; then
    msg_error "Pipped env file ${PIPPED_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PIPPED_CONFIG_FILE" ]]; then
    msg_error "Pipped config file ${PIPPED_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (pipped-latest / pipped-<version>, never the repository-
  # wide latest), so point tap-pkg at the rolling tag unless the
  # operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/pipped-latest"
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
  # homebrew-tap pkg/packages.json and install/pipped-install.sh; a
  # newer tap build is picked up when this script's pin is bumped.
  local version="1.0.20260529230331-git6d0ad06"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/pipped/current 2>/dev/null || true)
  if ! tap_pkg_update pipped "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/pipped/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      pipped_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/pipped/current/bin/pipped /usr/local/bin/pipped
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  systemctl stop pipped || true
  if ! systemctl restart pipped; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    pipped_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host runtime or a bad frontend build).
  # Probe both the frontend and API healthcheck before reporting
  # success; on failure roll back, restart the previous version, and
  # probe that too.
  if pipped_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the frontend/API health probe on the updated package; rolling back"
  pipped_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The frontend address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Pipped frontend (plain HTTP on the container address; the embedded nginx router has no TLS listener configured):%s\n%s%s%s%s:18158%s\n%s%s Service settings: /opt/pipped/pipped.env (mode 0600); backend config with the generated PostgreSQL password: /opt/pipped/etc/pipped/config.properties (mode 0600); operator copy of the database credentials: /root/pipped-db-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Three hostnames are required (frontend localhost, API pipedapi.localhost, proxy pipedproxy.localhost by default, with https URLs). For LAN or public use preset var_pipped_frontend_host / var_pipped_api_host / var_pipped_proxy_host and the optional *_url values before creating the container, or edit /opt/pipped/pipped.env and /opt/pipped/etc/pipped/config.properties and restart: systemctl restart pipped. Put a TLS reverse proxy forwarding all three public hostnames preserving Host in front of the loopback bind; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s PostgreSQL 17 runs in this container (database and user pipped); the backend runs Liquibase migrations at startup. The backend internal port 18259 binds ALL interfaces upstream-side (no host knob), so restrict it with the Proxmox/container firewall; the internal proxy 18260 and bg-helper 18261 are loopback-only.%s\n%s%s YouTube bans server IPs for public instances: route backend/proxy egress through a VPN, HTTP(S) proxy, or IPv6 rotator, and review the bundled bg-helper PoToken helper plus the upstream public RYD/SponsorBlock/instance-list defaults before exposing the service.%s\n%s%s Licence: AGPL-3.0-only (all four upstream Piped components); review upstream terms before distribution.%s\n%s%s Updates via /usr/bin/update pin the exact tap package version 1.0.20260529230331-git6d0ad06 from the pipped-latest release (the releases-shaped manifest makes tap_pkg_update latest fail closed), re-link the launcher, restart, probe the frontend and API /healthcheck, and roll back on failure; config, env, and var/pipped data live outside the versioned keg and are preserved.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback pipped && systemctl restart pipped%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
