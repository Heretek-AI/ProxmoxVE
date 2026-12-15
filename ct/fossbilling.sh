#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.fossbilling.org

APP="FOSSBilling"
var_tags="${var_tags:-billing;hosting;invoice}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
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

  if [[ ! -d /opt/fossbilling ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  setup_mariadb

  PHP_VERSION="8.4" PHP_APACHE="YES" setup_php

  if check_for_gh_release "fossbilling" "FossBilling/FossBilling"; then
    BACKUP_DIR="/opt/fossbilling_backup"

    msg_info "Stopping Apache2"
    systemctl stop apache2
    msg_ok "Stopped Apache2"

    create_backup /opt/fossbilling/config.php \
      /opt/fossbilling/data
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "fossbilling" "FossBilling/FossBilling" "prebuild" "latest" "/opt/fossbilling" "FOSSBilling-*.zip"
    restore_backup

    msg_info "Setting up Permissions"
    chown -R www-data:www-data /opt/fossbilling/data
    chown www-data:www-data /opt/fossbilling
    msg_ok "Setup Permissions"

    msg_info "Starting Apache2"
    systemctl start apache2
    msg_ok "Started Apache2"

    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Complete the web installer in your browser (database credentials are in ~/fossbilling_db.creds inside the container):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}/install/install.php${CL}"
