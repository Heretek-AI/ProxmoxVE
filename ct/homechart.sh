#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/candiddev/homechart | https://homechart.app

APP="Homechart"
var_tags="${var_tags:-household;calendar;family}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-10}"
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

  if [[ ! -x /opt/homechart/homechart ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/homechart-update ]]; then
    msg_error "Homechart updater not found at /usr/local/bin/homechart-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # homechart-update downloads and verifies the new binary before
  # stopping anything, swaps it into /opt/homechart/homechart and
  # restarts the service on success or failure. The environment file
  # (/opt/homechart/homechart.env) and the PostgreSQL data are not
  # touched by the swap.
  $STD /usr/local/bin/homechart-update latest
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} First run: create your account and household in the web UI. There are no default credentials.${CL}"
echo -e "${INFO}${YW} Configuration (database URI, base URL): /opt/homechart/homechart.env (mode 600).${CL}"
