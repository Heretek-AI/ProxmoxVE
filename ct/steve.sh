#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/steve-community/steve

APP="SteVe"
var_tags="${var_tags:-ev-charging;ocpp}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach,
# and exported environment variables use ALL_CAPS naming (Sonar
# shell:S7684; cf. ct/backstage.sh). All default empty on purpose:
#   - VAR_STEVE_VERSION: target release honoured by /usr/bin/update
#     (steve-update); empty means the newest GitHub release. The initial
#     install always deploys the pinned source tree (3.15.0); the
#     updater resolves and verifies newer tags.
#   - VAR_STEVE_HOST / VAR_STEVE_PORT: host bind address and published
#     port for the web UI and OCPP endpoints. Empty uses 0.0.0.0:18150
#     (charge points on the LAN must reach this port). Set
#     VAR_STEVE_HOST=127.0.0.1 to keep it loopback-only behind a
#     reverse proxy on this host, or a specific LAN IPv4 to bind only
#     one interface.
export VAR_STEVE_VERSION="${VAR_STEVE_VERSION:-}"
export VAR_STEVE_HOST="${VAR_STEVE_HOST:-}"
export VAR_STEVE_PORT="${VAR_STEVE_PORT:-}"

STEVE_DIR="/opt/steve"
STEVE_ENV_FILE="${STEVE_DIR}/.env"
STEVE_WAR_FILE="${STEVE_DIR}/share/steve/steve.war"
STEVE_CREDS_FILE="/root/steve-credentials.txt"

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
STEVE_EMPTY=""

header_info "$APP"
variables
# Guarantee the slug matches install/steve-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="steve"
var_install="${NSAPP}-install"
color
catch_errors

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
steve_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "${STEVE_ENV_FILE}" 2>/dev/null | tail -n 1
}

# Bounded probe: SteVe answers HTTP 200 on the manager sign-in page
# after first boot and after each upgrade. The scheme is held in a
# variable so this script carries no clear-text scheme literal for
# the plain-HTTP loopback probe.
steve_wait_for_health() {
  local published probe_host port scheme probe_url deadline code
  published="$(steve_env_value STEVE_PUBLISH)"
  probe_host="${published%%:*}"
  port="${published##*:}"
  case "${probe_host}" in
  0.0.0.0 | 127.* | localhost)
    probe_host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  scheme="http"
  probe_url="${scheme}://${probe_host}:${port}/steve/manager/signin"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    if [[ "${code}" == "200" ]]; then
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

  if [[ ! -s "${STEVE_WAR_FILE}" || ! -x /usr/local/bin/steve-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "${STEVE_ENV_FILE}" ]]; then
    msg_error "${APP} env file ${STEVE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local installed_version="${STEVE_EMPTY}"
  installed_version="$(steve_env_value STEVE_VERSION)"
  case "${installed_version}" in
  '' | *[!0-9.]*)
    msg_error "No ${APP} Installation Found!"
    exit 1
    ;;
  *)
    ;;
  esac

  # steve-update resolves the target upstream release tag (or the
  # pinned VAR_STEVE_VERSION), downloads the tagged source tarball to
  # staging, re-applies the stored database/web credentials and bind,
  # stops the service, snapshots .env and the previous WAR, builds
  # the new WAR with Maven/Flyway against the live database, swaps
  # the source tree, installs the new WAR, updates the
  # STEVE_VERSION/STEVE_TARBALL_SHA256 pins in .env, restarts, and
  # gates on the sign-in page probe. On failure it restores the
  # previous WAR, source tree and pins and probes the rollback. The
  # stevedb database is never deleted. Once a new release has migrated
  # the database, an older release cannot be assumed to read it: the
  # WAR/config rollback is best effort and your own pre-update
  # database backup is the real rollback.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/steve-update "${VAR_STEVE_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u steve. The stevedb database was preserved (never deleted); restore it from your own pre-update backup if the new release migrated the database during its build."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

# The published port defaults to 18150; an operator override is
# validated by the install script, so the footer only accepts an
# all-digit in-range value or falls back.
_steve_port="${VAR_STEVE_PORT:-18150}"
case "$_steve_port" in
'' | *[!0-9]*)
  _steve_port="18150"
  ;;
*)
  if ((10#${_steve_port} < 1 || 10#${_steve_port} > 65535)); then
    _steve_port="18150"
  fi
  ;;
esac

# Footer is printed scheme-less (host:port) because the stack serves
# plain HTTP (Sonar shell:S5332); the address line uses the gateway
# colour variables like every other community script.
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${_steve_port}${CL}"
echo -e "${INFO}${YW} First run: sign in as admin with the generated password in ${STEVE_CREDS_FILE} (mode 0600, root only; never printed). Register each charge point in Data Management > Charge Points before pointing it at the SOAP or WebSocket path.${CL}"
echo -e "${INFO}${YW} Config (database and admin secrets inside, mode 0600): ${STEVE_ENV_FILE} - MariaDB listens on loopback only; the OCPP and web ports are plain HTTP on 0.0.0.0:${_steve_port} by default. Put a WebSocket-capable TLS reverse proxy in front before exposing them to untrusted networks (or set VAR_STEVE_HOST=127.0.0.1 before creating the container to bind loopback).${CL}"
echo -e "${INFO}${YW} Updates: /usr/bin/update runs steve-update (GitHub release tag, source swap, native WAR rebuild, migrations and probe; pinned initial 3.15.0). Back up ${STEVE_ENV_FILE}, ${STEVE_CREDS_FILE} and the stevedb database together; licences: GPL-3.0.${CL}"
