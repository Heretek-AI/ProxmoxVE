#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/steve-community/steve

APP="SteVe"
var_tags="${var_tags:-ev-charging;ocpp;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the two-container upstream Compose stack (SteVe + MariaDB).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach,
# and exported environment variables use ALL_CAPS naming (Sonar
# shell:S7684; cf. ct/backstage.sh). All default empty on purpose:
#   - VAR_STEVE_VERSION: target release honoured by /usr/bin/update
#     (steve-update); empty means the newest GitHub release. The initial
#     install always deploys the pinned source tree (3.15.0); the
#     updater resolves and verifies newer tags.
#   - VAR_STEVE_HOST / VAR_STEVE_PORT: host bind address and published
#     port for the web UI and OCPP endpoints. Empty uses 0.0.0.0:18150
#     (upstream Compose publishes all interfaces; charge points on the
#     LAN must reach this port). Set VAR_STEVE_HOST=127.0.0.1 to keep it
#     loopback-only behind a reverse proxy on this host, or a specific
#     LAN IPv4 to bind only one interface.
export VAR_STEVE_VERSION="${VAR_STEVE_VERSION:-}"
export VAR_STEVE_HOST="${VAR_STEVE_HOST:-}"
export VAR_STEVE_PORT="${VAR_STEVE_PORT:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/steve-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="steve"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/steve/docker-compose.yml || ! -x /usr/local/bin/steve-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # steve-update resolves the target upstream release tag (or the
  # pinned VAR_STEVE_VERSION), downloads the tagged source tarball to
  # staging, re-applies the stored database/web credentials, pulls the
  # pinned base images before touching the running stack, stops the
  # stack, snapshots /opt/steve/.env and the compose/entrypoint files,
  # swaps /opt/steve/app, updates STEVE_VERSION/STEVE_TARBALL_SHA256 in
  # .env, restarts, and gates on the sign-in page probe. The app
  # container rebuilds the WAR and runs Flyway's migrations against the
  # live MariaDB on first start of the new source. The steve_db-data
  # volume is never deleted. Once a new release has migrated the
  # database, an older release cannot be assumed to read it: the
  # source/config rollback is best effort and your own pre-update
  # volume backup is the real rollback.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/steve-update "${VAR_STEVE_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u steve and docker compose -p steve --project-directory /opt/steve logs. The steve_db-data volume was preserved (never deleted); restore it from your own pre-update backup if the new release migrated the database before rolling the source back manually."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

# The published host port defaults to the assigned tap/wave port 18150;
# an operator override is validated by the install script, so the
# footer only accepts an all-digit in-range value or falls back.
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

# Footer built as one printf -v string (colour vars as %s args, reset
# hoisted into CL_RESET) and printed with a single echo, so no string
# literal is repeated per line (Sonar shell:S1192). The address is
# printed scheme-less because the stack serves plain HTTP (Sonar
# shell:S5332).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
_cs_address="${IP}:${_steve_port}"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s%s\n%s%s First run: sign in as admin with the generated password in /root/steve-credentials.txt (mode 0600, root only; never printed). Register each charge point in Data Management > Charge Points before pointing it at the SOAP or WebSocket path.%s\n%s%s Config (database and admin secrets inside, mode 0600): /opt/steve/.env - MariaDB is internal only (no 3306 publish); the OCPP and web ports are plain HTTP on 0.0.0.0:18150 by default. Put a WebSocket-capable TLS reverse proxy in front before exposing them to untrusted networks (or set VAR_STEVE_HOST=127.0.0.1 before creating the container to bind loopback).%s\n%s%s Updates: /usr/bin/update runs steve-update (GitHub release tag, source swap, rebuild, migrations and probe; pinned initial 3.15.0). Back up /opt/steve/.env, /root/steve-credentials.txt and the steve_db-data Docker volume together; licences: GPL-3.0.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${_cs_address}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
