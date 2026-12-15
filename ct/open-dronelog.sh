#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/arpanghosh8453/open-dronelog | https://www.opendronelog.com

APP="Open DroneLog"
var_tags="${var_tags:-drones;flight-logs;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/open-dronelog ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ ! -f /opt/open-dronelog/docker-compose.yml || ! -f /opt/open-dronelog/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "open-dronelog" "arpanghosh8453/open-dronelog"; then
    msg_info "Stopping ${APP} Service"
    systemctl stop open-dronelog
    msg_ok "Stopped ${APP} Service"

    msg_info "Updating ${APP} Release"
    sed -i "s/^OPEN_DRONELOG_VERSION=.*/OPEN_DRONELOG_VERSION=$(get_gh_release_from_repo open-dronelog arpanghosh8453/open-dronelog)/" /opt/open-dronelog/.env
    msg_ok "Updated ${APP} Release"

    msg_info "Pulling ${APP} Image"
    cd /opt/open-dronelog || exit
    $STD docker compose pull
    msg_ok "Pulled ${APP} Image"

    msg_info "Starting ${APP} Service"
    systemctl start open-dronelog
    msg_ok "Started ${APP} Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} No TLS is built in and profiles are unprotected by default: set profile passwords (or PROFILE_CREATION_PASS in /opt/open-dronelog/.env) before exposing it beyond a trusted LAN.${CL}"
