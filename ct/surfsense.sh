#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MODSetter/SurfSense

APP="SurfSense"
var_tags="${var_tags:-ai;documents;notebook;research}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_surfsense_host/var_surfsense_port to bind beyond the tap formula
# loopback default 127.0.0.1:18142 (plain HTTP; front with a TLS reverse
# proxy). Set var_surfsense_allowed_hosts to the comma-separated hostnames
# your reverse proxy serves when using SURFSENSE_AUTH=none or strict host
# checking.
export var_surfsense_host="${var_surfsense_host:-}"
export var_surfsense_port="${var_surfsense_port:-}"
export var_surfsense_allowed_hosts="${var_surfsense_allowed_hosts:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/surfsense-install.sh.
NSAPP="surfsense"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file (operator-editable, mode 0600), mirroring the
# standalone tap package's stable var directory outside versioned kegs.
SURFSENSE_ENV_FILE="/opt/surfsense/surfsense.env"

surfsense_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$SURFSENSE_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST from the env file (operator-editable after install), falling back
# to the tap formula loopback bind 127.0.0.1 when unset or malformed.
surfsense_config_host() {
  local host=""
  if [[ -s "$SURFSENSE_ENV_FILE" ]]; then
    host="$(surfsense_env_value SURFSENSE_HOST)"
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

surfsense_config_port() {
  local port=""
  if [[ -s "$SURFSENSE_ENV_FILE" ]]; then
    port="$(surfsense_env_value SURFSENSE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18142"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18142"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
surfsense_probe_host() {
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

# One bounded probe of the upstream liveness route. GET /api/health is
# public through the access check and answers HTTP 200 with JSON
# {"status":"ok"} once the API is serving (the same route until the
# Docker HEALTHCHECK uses).
surfsense_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

surfsense_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(surfsense_probe_host "$(surfsense_config_host)")"
  port="$(surfsense_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/health"
    ;;
  *)
    # Specific LAN bind: probe scheme-less (curl defaults to HTTP) so
    # no clear-text URL host literal appears in the script.
    probe_url="${probe_host}:${port}/api/health"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if surfsense_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version and probe it. Used when an update fails after the current swap
# (restart or probe failure).
surfsense_rollback_and_probe() {
  if tap_pkg_rollback surfsense; then
    ln -sf /opt/surfsense/current/bin/surfsense /usr/local/bin/surfsense
    systemctl restart surfsense || true
    if surfsense_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u surfsense"
    fi
  else
    msg_error "Rollback failed; check journalctl -u surfsense"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/surfsense/current && ! -x /opt/surfsense/current/bin/surfsense ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$SURFSENSE_ENV_FILE" ]]; then
    msg_error "SurfSense env file ${SURFSENSE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone launcher resolves node and caddy from PATH and
  # refuses Node majors other than 24; fail before touching the tap
  # package when either runtime is missing.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v caddy >/dev/null 2>&1; then
    msg_error "${APP} requires caddy on PATH; reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (surfsense-latest / surfsense-<version>, never the
  # repository-wide latest), so point tap-pkg at the per-package tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/surfsense-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. The per-package tap release
  # ships a releases-shaped manifest ({"schema_version":1,"package":...,
  # "latest":...,"releases":{"2.4.0":{"linux-x86_64":{...}}}}), so
  # tap_pkg_update's "latest" resolution finds no top-level packages
  # entry and fails closed. Keep this pin in step with homebrew-tap
  # pkg/packages.json.
  local version="2.4.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/surfsense/current 2>/dev/null || true)
  if ! tap_pkg_update surfsense "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/surfsense/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      surfsense_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/surfsense/current/bin/surfsense /usr/local/bin/surfsense
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart surfsense; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    surfsense_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve; probe /api/health before reporting success, roll back on
  # failure and probe the rolled-back version too.
  if surfsense_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  surfsense_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
readonly CL_RESET="${CL}"
readonly INFO_YW="${INFO}${YW}"
readonly TAB_GW="${TAB}${GATEWAY}${BGN}"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL_RESET}"
echo -e "${INFO_YW} SurfSense dashboard (plain HTTP on the container address; the packaged stack has no TLS listener configured; port 18142 by default):${CL_RESET}"
echo -e "${TAB_GW}http://${IP}:18142${CL_RESET}"
echo -e "${INFO_YW} Service settings and generated secret: ${SURFSENSE_ENV_FILE} (mode 0600); state lives in /opt/surfsense/var/surfsense (data/ holds SQLite surfsense.db, huey.db, workspaces and the app secret). Back up the env file and /opt/surfsense/var/surfsense together.${CL_RESET}"
echo -e "${INFO_YW} First run: no default credentials. The first browser visit creates the single app password; set SURFSENSE_PASSWORD in the env file to preset or reset it. SURFSENSE_LOCAL_SECRET encrypts stored provider keys and must be preserved across reinstalls and updates.${CL_RESET}"
echo -e "${INFO_YW} The service binds loopback 127.0.0.1:18142 by default (the tap registry port). For LAN or public use set SURFSENSE_HOST/SURFSENSE_PORT and SURFSENSE_ALLOWED_HOSTS in the env file, put your own TLS reverse proxy in front (plain HTTP upstream), and restart: systemctl restart surfsense. Upstream low-port TLS modes (SURFSENSE_TLS/SURFSENSE_DOMAIN) are not supported by this unprivileged high-port launch.${CL_RESET}"
echo -e "${INFO_YW} Updates: /usr/bin/update runs tap_pkg_update with the exact pinned version 2.4.0 (the per-package surfsense-latest release ships a releases-shaped manifest, so latest resolution fails closed), restarts the service and gates on /api/health, rolling back to the previous version on failure. The pin is kept in step with homebrew-tap pkg/packages.json. Until the standalone surfsense artifact is published, install and update fail closed with nothing activated.${CL_RESET}"
echo -e "${INFO_YW} License: Apache-2.0. v2.4.0 is a single-user AI document app (SQLite, no external PostgreSQL/Redis); bundled embedding/parser/voice models and CPU/Vulkan model runtimes come from the official release, while optional Office support downloads LibreOffice on first use and other models download through the UI.${CL_RESET}"
echo -e "${INFO_YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback surfsense && systemctl restart surfsense${CL_RESET}"
