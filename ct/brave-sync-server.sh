#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/brave/go-sync

APP="Brave Sync Server"
var_tags="${var_tags:-browser;sync;privacy}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula launcher bind loopback 127.0.0.1:18110
# (plain HTTP). The in-container values are written to the mode-0600 env
# file and can be edited there after install.
export var_brave_sync_server_host="${var_brave_sync_server_host:-}"
export var_brave_sync_server_port="${var_brave_sync_server_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/brave-sync-server-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="brave-sync-server"
var_install="${NSAPP}-install"
color
catch_errors

readonly BRAVE_SYNC_SERVER_ENV_FILE="/opt/brave-sync-server/brave-sync-server.env"
readonly BRAVE_SYNC_SERVER_HEALTH_PATH="/health-check"
readonly BRAVE_SYNC_SERVER_SERVICE="brave-sync-server"
readonly BRAVE_SYNC_SERVER_BIN="/opt/brave-sync-server/current/bin/brave-sync-server"
readonly BRAVE_SYNC_SERVER_BIN_LINK="/usr/local/bin/brave-sync-server"
readonly BRAVE_SYNC_SERVER_PIN="0.1.21.20261106223504-git76745a6"
readonly BRAVE_SYNC_SERVER_TAP_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/brave-sync-server-latest"

# Read one fixed KEY from the per-service env file without printing
# secrets to the terminal.
brave_sync_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BRAVE_SYNC_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install), falling
# back to the tap formula launcher loopback default 127.0.0.1:18110 when
# unset or malformed.
brave_sync_server_env_host() {
  local host=""
  if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    host="$(brave_sync_server_env_value BRAVE_SYNC_SERVER_HOST)"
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

brave_sync_server_env_port() {
  local port=""
  if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    port="$(brave_sync_server_env_value BRAVE_SYNC_SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18110"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18110"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
brave_sync_server_probe_host() {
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

# Bounded readiness probe: upstream go-sync answers GET /health-check
# with HTTP 200 while serving (handlers.HealthCheckHandler). Any other
# result keeps the loop going until the deadline. The server speaks plain
# HTTP only, so the probe is restricted to the http protocol explicitly.
brave_sync_server_wait_for_health() {
  local probe_host port deadline code probe_url
  probe_host="$(brave_sync_server_probe_host "$(brave_sync_server_env_host)")"
  port="$(brave_sync_server_env_port)"
  probe_url="http://${probe_host}:${port}${BRAVE_SYNC_SERVER_HEALTH_PATH}"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (restart or probe failure).
brave_sync_server_rollback_and_probe() {
  if tap_pkg_rollback "$BRAVE_SYNC_SERVER_SERVICE"; then
    ln -sf "$BRAVE_SYNC_SERVER_BIN" "$BRAVE_SYNC_SERVER_BIN_LINK"
    systemctl restart "$BRAVE_SYNC_SERVER_SERVICE" || true
    if brave_sync_server_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the ${BRAVE_SYNC_SERVER_HEALTH_PATH} probe; check journalctl -u ${BRAVE_SYNC_SERVER_SERVICE}"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ${BRAVE_SYNC_SERVER_SERVICE}"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/brave-sync-server/current && ! -x "$BRAVE_SYNC_SERVER_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    msg_error "Brave Sync Server env file ${BRAVE_SYNC_SERVER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (brave-sync-server-latest / brave-sync-server-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="$BRAVE_SYNC_SERVER_TAP_BASE"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's latest resolution
  # reads a manifest with a top-level packages/artifacts array, but the
  # per-package tap release ships a releases-shaped manifest
  # (schema_version/package/latest/releases), so resolving latest finds no
  # entry and fails closed. Keep the pin in step with homebrew-tap
  # pkg/packages.json.
  local version="$BRAVE_SYNC_SERVER_PIN"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/brave-sync-server/current 2>/dev/null || true)
  if ! tap_pkg_update "$BRAVE_SYNC_SERVER_SERVICE" "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/brave-sync-server/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      brave_sync_server_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "$BRAVE_SYNC_SERVER_BIN" "$BRAVE_SYNC_SERVER_BIN_LINK"
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart "$BRAVE_SYNC_SERVER_SERVICE"; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    brave_sync_server_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve; probe the health endpoint before reporting success, and on
  # failure roll back, restart the previous version, and probe that too.
  if brave_sync_server_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the ${BRAVE_SYNC_SERVER_HEALTH_PATH} probe on the updated package; rolling back"
  brave_sync_server_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Brave Sync Server v2 endpoint (plain HTTP on the container address; the server has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18110/v2${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18110 by default (the tap formula launcher default; upstream hardcodes :8295 on all interfaces). For LAN or public use set BRAVE_SYNC_SERVER_HOST and BRAVE_SYNC_SERVER_PORT in /opt/brave-sync-server/brave-sync-server.env (preset var_brave_sync_server_host / var_brave_sync_server_port before creating the container), put your own TLS reverse proxy on your hostname in front of the bind, point Brave clients at https://<your-hostname>/v2, and restart: systemctl restart brave-sync-server. Do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Datastores bundled in this container: Redis on loopback 127.0.0.1:6379 (no AUTH password: upstream go-sync parses REDIS_URL as a host:port address list and sends no AUTH, so keep Redis loopback-only) and DynamoDB Local at 127.0.0.1:8000 (table client-entity-dev created from the pinned table.json schema with ClientIDDataTypeMtimeIndex GSI and ExpirationTime TTL; data under /opt/brave-sync-server/dynamodb/data). Upstream DynamoDB Local has no bind-address flag and listens on all container interfaces on port 8000: firewall it at the container/host edge or point AWS_ENDPOINT and AWS_* at a real AWS DynamoDB table instead. Both datastore units are required by brave-sync-server.service.${CL}"
echo -e "${INFO}${YW} Configuration and secrets: /opt/brave-sync-server/brave-sync-server.env (mode 0600) holds the bind host/port and datastore settings; generated DynamoDB Local access/secret keys are in that file and an operator copy at /root/brave-sync-server-credentials.txt (mode 0600, root only), and the installer never prints them. Existing env files are preserved and secrets are never regenerated over them across reinstalls or updates. Back up the env file and /opt/brave-sync-server/dynamodb/data together.${CL}"
echo -e "${INFO}${YW} First run: there are no default application credentials and no admin account. Brave Sync authentication is client-side: the browser generates an ed25519 key pair and signs short-lived access tokens that the server verifies (optional BLOCKED_CLIENT_IDS in the env file). The upstream server exposes POST /v2/command/, GET /health-check and GET /metrics, with no web UI; keep /metrics and the optional PPROF_ENABLED :6061 listener off public exposure.${CL}"
echo -e "${INFO}${YW} Updates: /usr/bin/update runs tap_pkg_update with the exact pinned version 0.1.21.20261106223504-git76745a6 (the per-package brave-sync-server-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; bump the pin with the installer), relinks the launcher, restarts the service and gates on the bounded /health-check probe, rolling back to the previous version when restart or probe fails. The env file, DynamoDB data and Redis data live outside the versioned tap keg so updates never orphan them.${CL}"
echo -e "${INFO}${YW} Licence: MPL-2.0 (upstream brave/go-sync); the packaged build is pinned to upstream master commit 76745a639255 and patches the hardcoded :8295 listener line to honor GOSYNC_LISTEN_ADDR.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback brave-sync-server && systemctl restart brave-sync-server${CL}"
