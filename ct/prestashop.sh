#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/PrestaShop/PrestaShop

APP="PrestaShop"
var_tags="${var_tags:-ecommerce;php;web}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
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

  if [[ ! -d /opt/prestashop ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Stopping Service"
  systemctl stop apache2
  msg_ok "Stopped Service"

  create_backup /opt/prestashop/app/config/parameters.yml \
    /opt/prestashop/app/config/parameters.php \
    /opt/prestashop/.htaccess

  # No check_for_gh_release gate: the latest 9.x tags ship no zip asset, so
  # fetch_and_deploy_gh_release resolves the latest asset-carrying release
  # and skips itself when that version is already installed.
  fetch_and_deploy_gh_release "prestashop" "PrestaShop/PrestaShop" "prebuild" "latest" "/opt/prestashop" "prestashop_*.zip"

  # The outer zip wraps the real application in a nested prestashop.zip
  # (present only when a new version was just deployed).
  if [[ -f /opt/prestashop/prestashop.zip ]]; then
    msg_info "Unpacking PrestaShop"
    unzip -q -o /opt/prestashop/prestashop.zip -d /opt/prestashop
    rm -f /opt/prestashop/prestashop.zip /opt/prestashop/Install_PrestaShop.html
    msg_ok "Unpacked PrestaShop"
  fi

  restore_backup
  chown -R www-data:www-data /opt/prestashop

  msg_info "Starting Service"
  systemctl start apache2
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Complete the installation wizard in your browser:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/install/${CL}"
echo -e "${INFO}${YW} Database credentials are stored in /root/prestashop.creds.${CL}"
