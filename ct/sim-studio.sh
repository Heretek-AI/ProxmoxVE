#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/simstudioai/sim

APP="Sim Studio"
var_tags="${var_tags:-ai;workflow;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the seven-service upstream Compose stack.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP (http://<ip>:3000) and the pinned Sim release, and an
# empty var_simstudio_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set var_simstudio_url=https://sim.example.com before
# creating the container when a TLS reverse proxy will serve Sim under
# that public origin (it becomes NEXT_PUBLIC_APP_URL in /opt/sim-studio/.env).
export var_simstudio_url="${var_simstudio_url:-}"
export var_simstudio_version="${var_simstudio_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/sim-studio-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="sim-studio"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/sim-studio/docker-compose.yml || ! -x /usr/local/bin/sim-studio-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # sim-studio-update resolves the target Sim release (or the pinned
  # var_simstudio_version when the operator sets one) plus the GHCR
  # digests of every versioned image, pulls the new images before
  # touching the running stack, stops it, snapshots .env and the
  # compose file, moves only the version/digest pins in
  # /opt/sim-studio/.env, and restarts the stack. The migrations
  # service runs as part of that restart, so once it has applied a
  # new schema an older release cannot be assumed to read the
  # database: the updater restores the previous pin on failure but
  # the pre-update volume backup is the real rollback for a migrated
  # database. The Docker named volumes (postgres_data, sim_uploads)
  # are preserved across the update and are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/sim-studio-update "${var_simstudio_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u sim-studio and docker compose -p sim-studio --project-directory /opt/sim-studio logs. The postgres_data and sim_uploads volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated the database before rolling the pin back manually."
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
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
if [[ -n "${var_simstudio_url:-}" ]]; then
  printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${var_simstudio_url}" "${CL_RESET}"
else
  printf -v _cs_link '%s%s%shttp://%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
fi
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run: open the URL and complete initial setup to create the first account (no default credentials are created).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/sim-studio/.env - plain HTTP on port 3000; put a TLS terminator in front for untrusted networks and route /socket.io to the loopback-only realtime port 3002.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_ee '%s%s License caution: the Sim core is Apache-2.0, but the bundled enterprise (ee/) features require a Sim Enterprise subscription for production use - see /opt/sim-studio/.env notes and the frontend JSON for this script.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_ee}"
