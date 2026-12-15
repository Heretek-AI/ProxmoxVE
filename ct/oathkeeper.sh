#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ory.com/oathkeeper

APP="Ory Oathkeeper"
var_tags="${var_tags:-identity;access;proxy;security}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/oathkeeper/oathkeeper ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "oathkeeper" "ory/oathkeeper"; then
    msg_info "Stopping Service"
    systemctl stop oathkeeper
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/oathkeeper-deploy "$CHECK_UPDATE_RELEASE"
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Starting Service"
    systemctl start oathkeeper
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Reverse proxy (port 4455):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4455${CL}"
echo -e "${INFO}${YW} Decision/API (port 4456):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4456/decisions${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/oathkeeper/oathkeeper.yaml${CL}"
echo -e "${INFO}${YW} Access rules (inside the container): /etc/oathkeeper/access-rules.json (default: deny-all)${CL}"
