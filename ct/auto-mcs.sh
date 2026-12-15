#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/macarooni-man/auto-mcs

APP="auto-mcs"
var_tags="${var_tags:-gaming;minecraft}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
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

  if [[ ! -f /opt/auto-mcs/auto-mcs ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "auto-mcs" "macarooni-man/auto-mcs"; then
    msg_info "Stopping Service"
    systemctl stop auto-mcs
    msg_ok "Stopped Service"

    msg_info "Backing up Data"
    cp -r /var/lib/auto-mcs/.auto-mcs /opt/auto-mcs_data_backup 2>/dev/null || true
    msg_ok "Backed up Data"

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "auto-mcs" "macarooni-man/auto-mcs" "prebuild" "latest" "/opt/auto-mcs" "auto-mcs-linux$(arch_resolve "" "-arm64")-*.zip"
    chmod 755 /opt/auto-mcs/auto-mcs

    msg_info "Restoring Data"
    mkdir -p /var/lib/auto-mcs/.auto-mcs
    cp -r /opt/auto-mcs_data_backup/. /var/lib/auto-mcs/.auto-mcs 2>/dev/null || true
    rm -rf /opt/auto-mcs_data_backup
    chown -R automcs:automcs /var/lib/auto-mcs
    msg_ok "Restored Data"

    msg_info "Starting Service"
    systemctl start auto-mcs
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Web UI credentials (generated at install) are in /root/auto-mcs.creds inside the container.${CL}"
