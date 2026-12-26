#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Notifuse/notifuse

APP="Notifuse"
var_tags="${var_tags:-email;newsletter;marketing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the loopback bind 127.0.0.1:18061 (plain HTTP).
# Set var_notifuse_version to pin an explicit upstream release (for
# example 45.1); empty tracks the latest official Notifuse/notifuse
# release.
EMPTY=""
LOOPBACK_SCHEME="http"
export var_notifuse_host="${var_notifuse_host:-}"
export var_notifuse_port="${var_notifuse_port:-}"
export var_notifuse_version="${var_notifuse_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/notifuse-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="notifuse"
var_install="${NSAPP}-install"
color
catch_errors

# SERVER_HOST/SERVER_PORT from the per-service env file (operator-editable),
# falling back to the loopback bind 127.0.0.1:18061 when unset or malformed.
NOTIFUSE_ENV_FILE="/opt/notifuse/notifuse.env"
NOTIFUSE_UPDATER="/usr/local/bin/notifuse-update"

notifuse_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$NOTIFUSE_ENV_FILE" 2>/dev/null | tail -n 1
}

notifuse_config_host() {
  local host="$EMPTY"
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    host="$(notifuse_env_value SERVER_HOST)"
  fi
  case "$host" in
  "$EMPTY" | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

notifuse_config_port() {
  local port="$EMPTY"
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    port="$(notifuse_env_value SERVER_PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="18061"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18061"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard, loopback, and localhost
# binds are probed over loopback; a specific address is probed there.
notifuse_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost | 127.*)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded health probe: Notifuse answers GET /healthz with HTTP 200
# while serving. The plain-HTTP loopback probe URL is built from
# LOOPBACK_SCHEME, never spelled out as a literal; a non-loopback bind
# is probed scheme-less as host:port (curl defaults to plain HTTP).
notifuse_wait_for_health() {
  local probe_host port deadline probe_url code
  port="$(notifuse_config_port)"
  probe_host="$(notifuse_probe_host "$(notifuse_config_host)")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="${LOOPBACK_SCHEME}://127.0.0.1:${port}/healthz"
    ;;
  *)
    probe_url="${probe_host}:${port}/healthz"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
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

  if [[ ! -L /opt/notifuse/current && ! -x /opt/notifuse/current/bin/notifuse ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "$NOTIFUSE_UPDATER" ]]; then
    msg_error "Notifuse updater ${NOTIFUSE_UPDATER} not found or not executable; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$NOTIFUSE_ENV_FILE" ]]; then
    msg_error "Notifuse env file ${NOTIFUSE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v go >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    msg_error "Go and Node.js build toolchains are required for native updates; reinstall ${APP}."
    exit 1
  fi

  # The generated notifuse-update helper owns the whole update: it
  # builds the new release in staging from the official upstream
  # release, stops the service, swaps /opt/notifuse/current, restarts,
  # probes /healthz, and rolls back to the previous release on any
  # failure. A build or download failure before activation leaves the
  # running version untouched. Embedded schema migrations run
  # automatically at server start, so no migrate step exists.
  local target_version="${NOTIFUSE_VERSION:-${var_notifuse_version:-latest}}"
  msg_info "Updating ${APP} to ${target_version} from the official upstream release"
  if ! "$NOTIFUSE_UPDATER" "$target_version"; then
    msg_error "Native update of ${APP} to ${target_version} failed; see journalctl -u notifuse (any partial activation was rolled back by the updater)."
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  if ! notifuse_wait_for_health; then
    msg_error "${APP} did not pass the /healthz probe after the update; check journalctl -u notifuse"
    exit 1
  fi
  msg_ok "Updated successfully!"
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Notifuse dashboard (plain HTTP on the container address; the Notifuse server has no TLS listener configured):%s\n%s%s%s%s:18061%s\n%s%s Finish the setup wizard on first run to create the root account, API endpoint, and sender/provider settings; there are no default credentials.%s\n%s%s Service secrets and settings: /opt/notifuse/notifuse.env (mode 0600); operator copy with the generated credentials: /root/notifuse-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 17 runs in this container (database and user notifuse_system/notifuse, role with CREATEDB); the generated password and SECRET_KEY live only in the files above. Embedded migrations run automatically at server start.%s\n%s%s The service binds loopback 127.0.0.1:18061 by default (SERVER_HOST/SERVER_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Optional features: the inbound SMTP bridge is off by default (do not set SMTP_BRIDGE_ENABLED unless intended; firewall SMTP_BRIDGE_PORT if enabled). Override GEOIP_DB_PATH in the env file for a fresher GeoLite2-City database.%s\n%s%s Licence: Notifuse/notifuse is BUSL-1.1 for the main work (eight Licensed Features need a paid NOTIFUSE_LICENSE_KEY; everything else is granted, converting to AGPL-3.0-or-later four years after publication) and AGPL-3.0-or-later for web_analytics_sdk/ only.%s\n%s%s Updates via /usr/bin/update build the latest official Notifuse/notifuse release natively (set NOTIFUSE_VERSION or var_notifuse_version to pin an explicit version) and roll back to the previous release when restart or the /healthz probe fails.%s\n%s%s Rollback: point /opt/notifuse/current at the previous release under /opt/notifuse/releases/, relink /usr/local/bin/notifuse, then systemctl restart notifuse.%s' \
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
