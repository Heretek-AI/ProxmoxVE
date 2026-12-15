#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SergiX44/XBackBone | Docs: https://sergix44.github.io/XBackBone/

APP="XBackBone"
var_tags="${var_tags:-files;sharing;sharex}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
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

  if [[ ! -d /opt/xbackbone ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "xbackbone" "SergiX44/XBackBone"; then
    msg_info "Stopping Services"
    systemctl stop nginx php8.4-fpm
    msg_ok "Stopped Services"

    msg_info "Creating Backup"
    create_backup \
      /opt/xbackbone/config.php \
      /opt/xbackbone/resources/database \
      /opt/xbackbone/storage
    msg_ok "Backup Created"

    msg_info "Updating XBackBone"
    fetch_and_deploy_gh_release "xbackbone" "SergiX44/XBackBone" "prebuild" "latest" "/opt/xbackbone" "release-*.zip"
    restore_backup
    msg_ok "Updated XBackBone"

    msg_info "Migrating Database"
    $STD php /opt/xbackbone/bin/migrate
    $STD php /opt/xbackbone/bin/clean
    msg_ok "Migrated Database"

    msg_info "Starting Services"
    chown -R www-data:www-data /opt/xbackbone
    chmod -R ug+rwX /opt/xbackbone/resources/database \
      /opt/xbackbone/resources/cache \
      /opt/xbackbone/resources/sessions \
      /opt/xbackbone/storage \
      /opt/xbackbone/logs
    systemctl start nginx php8.4-fpm
    msg_ok "Started Services"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
