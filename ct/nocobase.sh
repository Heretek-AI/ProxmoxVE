#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/nocobase/nocobase

APP="NocoBase"
var_tags="${var_tags:-no-code;low-code;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-15}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the two-service upstream Compose stack.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# VAR_NOCOBASE_VERSION defaults empty on purpose: the install script
# always deploys the pinned NocoBase release, and an empty value here
# means "latest" to update_script - a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export VAR_NOCOBASE_VERSION="${VAR_NOCOBASE_VERSION:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/nocobase-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="nocobase"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/nocobase/docker-compose.yml || ! -x /usr/local/bin/nocobase-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # nocobase-update resolves the target NocoBase release (or the pinned
  # VAR_NOCOBASE_VERSION when the operator sets one) plus the Docker Hub
  # digest of the app image, pulls the new image before touching the
  # running stack, stops it, snapshots .env and the compose file, moves
  # only the version/digest pins in /opt/nocobase/.env, and restarts the
  # stack. The image entrypoint runs the new release's upgrade (with its
  # database migrations) on the first quickstart boot, so once that has
  # run an older release cannot be assumed to read the database: the
  # updater restores the previous pin on failure but the pre-update
  # volume backup is the real rollback for a migrated database. The
  # Docker named volumes (postgres_data, app_storage) are preserved
  # across the update and are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/nocobase-update "${VAR_NOCOBASE_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u nocobase and docker compose -p nocobase --project-directory /opt/nocobase logs. The postgres_data and app_storage volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated the database before rolling the pin back manually."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following host and port (plain HTTP; put a TLS reverse proxy in front of port 13000 before exposing NocoBase beyond a trusted network):%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
# Scheme-less on purpose: NocoBase serves plain HTTP on port 13000 in
# this install behind your own TLS reverse proxy, and a bare host
# keeps this banner free of any clear-text scheme literal.
printf -v _cs_link '%s%s%s%s:13000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First login: username nocobase (admin@nocobase.com); the bootstrap password was generated once into /opt/nocobase/.env (INIT_ROOT_PASSWORD, mode 0600, never printed by the installer) - read it there, log in, then change the password in the UI.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/nocobase/.env - plain HTTP on port 13000 with APP_HOST=127.0.0.1 inside the app container; put a TLS terminator in front on its own hostname (nocobase cookies are per hostname, shared across ports) before exposing it to untrusted networks.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_lic '%s%s License caution: NocoBase is under its custom LICENSE.txt (GitHub reports NOASSERTION; Apache-2.0 is incorporated but the supplementary terms prevail, including no branding removal and no public no-code SaaS/PaaS provision) - it is not plain Apache-2.0, see the frontend JSON for this script.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_lic}"
