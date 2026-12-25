#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://dashy.to

APP="Dashy"
var_tags="${var_tags:-dashboard;homelab;vue}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-6}"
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

  if [[ ! -d /opt/dashy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  NODE_VERSION="24" NODE_MODULE="yarn" setup_nodejs

  if check_for_gh_release "dashy" "Lissy93/dashy"; then
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start dashy 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop dashy || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Backing up user-data"
    rm -rf /opt/dashy_user_data_backup
    mkdir -p /opt/dashy/user-data
    cp -r /opt/dashy/user-data /opt/dashy_user_data_backup
    msg_ok "Backed up user-data"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "dashy" "Lissy93/dashy" "prebuild" "latest" "/opt/dashy" "dashy-*.tar.gz" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Installing Dependencies"
    cd /opt/dashy || exit 1
    $STD yarn install --ignore-engines --network-timeout 300000 || exit 1
    msg_ok "Installed Dependencies"

    msg_info "Restoring user-data"
    mkdir -p /opt/dashy/user-data
    cp -r /opt/dashy_user_data_backup/. /opt/dashy/user-data/
    rm -rf /opt/dashy_user_data_backup
    msg_ok "Restored user-data"

    msg_info "Starting Service"
    systemctl start dashy || exit 1
    service_stopped=0
    trap - EXIT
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4000${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /opt/dashy/user-data/conf.yml${CL}"
