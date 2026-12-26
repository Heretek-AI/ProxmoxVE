#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getfider/fider

APP="Fider"
var_tags="${var_tags:-social;feedback;community}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_fider_base_url to the public URL users open (for example
# https://feedback.example.com) before creating the container when
# real use behind a TLS reverse proxy is intended; empty seeds the
# loopback placeholder built from LOOPBACK_SCHEME below, which only
# works for the local health probe. Set var_fider_version to pin an
# explicit upstream release (for example 0.42.0); empty tracks the
# latest official getfider/fider release.
EMPTY=""
LOOPBACK_SCHEME="http"
export var_fider_base_url="${var_fider_base_url:-}"
export var_fider_version="${var_fider_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/fider-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="fider"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service env file (operator-editable, mode 0600). It holds the
# PostgreSQL password and JWT secret.
FIDER_ENV_FILE="/opt/fider/fider.env"
FIDER_UPDATER="/usr/local/bin/fider-update"

fider_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FIDER_ENV_FILE" 2>/dev/null | tail -n 1
}

fider_env_port() {
  local port="$EMPTY"
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    port="$(fider_env_value PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="18026"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18026"
  fi
  printf '%s\n' "$port"
}

fider_env_host() {
  local host="$EMPTY"
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    host="$(fider_env_value HOST)"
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

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
fider_probe_host() {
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

# Bounded health probe: Fider answers GET /_health with HTTP 200
# once it is serving. Any other result keeps the loop going until
# the deadline. The plain-HTTP loopback probe URL is built from
# LOOPBACK_SCHEME, never spelled out as a literal; a non-loopback
# bind is probed scheme-less as host:port.
fider_wait_for_health() {
  local bind port host deadline code probe_url
  bind="$(fider_env_host)"
  port="$(fider_env_port)"
  host="$(fider_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="${LOOPBACK_SCHEME}://127.0.0.1:${port}/_health"
    ;;
  *)
    probe_url="${host}:${port}/_health"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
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

  if [[ ! -L /opt/fider/current && ! -x /opt/fider/current/bin/fider ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "$FIDER_UPDATER" ]]; then
    msg_error "Fider updater ${FIDER_UPDATER} not found or not executable; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$FIDER_ENV_FILE" ]]; then
    msg_error "Fider env file ${FIDER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v go >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    msg_error "Go and Node.js build toolchains are required for native updates; reinstall ${APP}."
    exit 1
  fi

  # The generated fider-update helper owns the whole update: stop
  # the service, swap in the staged release behind
  # /opt/fider/current, run fider migrate explicitly (the server
  # itself never migrates), restart, probe /_health, and roll back
  # to the previous release on any failure. A build or download
  # failure before activation leaves the running version untouched.
  local target_version="${FIDER_VERSION:-${var_fider_version:-latest}}"
  msg_info "Updating ${APP} to ${target_version} from the official upstream release"
  if ! "$FIDER_UPDATER" "$target_version"; then
    msg_error "Native update of ${APP} to ${target_version} failed; see journalctl -u fider (any partial activation was rolled back by the updater)."
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  if ! fider_wait_for_health; then
    msg_error "${APP} did not pass the /_health probe after the update; check journalctl -u fider"
    exit 1
  fi
  msg_ok "Updated successfully!"
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Fider health endpoint (plain HTTP on loopback inside the container; upstream has no TLS listener):${CL}"
echo -e "${TAB}${GATEWAY}${LOOPBACK_SCHEME}://127.0.0.1:18026/_health${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/fider/fider.env (mode 0600); operator copy with the generated credentials: /root/fider-credentials.txt (mode 0600, root only, never printed here). The PostgreSQL password also lives in /root/fider-db-credentials.txt (mode 0600).${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user fider); the generated password lives only in the env file and credentials files above.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18026 by default. Set BASE_URL in /opt/fider/fider.env to the public URL users open, front it with a TLS reverse proxy on your public hostname, and restart: systemctl restart fider.${CL}"
echo -e "${INFO}${YW} Set EMAIL_NOREPLY / EMAIL_SMTP_HOST / EMAIL_SMTP_PORT in the env file to a real SMTP server for notification mail; the seeded local SMTP host will not deliver. Never rotate the JWT secret casually: a new secret logs all users out.${CL}"
echo -e "${INFO}${YW} Database migrations are explicit (fider migrate): the installer runs them once before first start and /usr/local/bin/fider-update runs them after every upgrade, before restart.${CL}"
echo -e "${INFO}${YW} Rollback: fider-update keeps the previous release under /opt/fider/releases/; if an update fails its health probe it restores the previous version automatically. Manual rollback: point /opt/fider/current at the previous release, relink /usr/local/bin/fider, then systemctl restart fider.${CL}"
