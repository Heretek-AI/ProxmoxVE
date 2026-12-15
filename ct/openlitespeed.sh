#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openlitespeed.org | Github: https://github.com/litespeedtech/openlitespeed

APP="OpenLiteSpeed"
var_tags="${var_tags:-webserver;proxy}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-5}"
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

  if [[ ! -x /usr/local/lsws/bin/lshttpd ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "openlitespeed" "litespeedtech/openlitespeed"; then
    msg_info "Stopping Service"
    systemctl stop lshttpd
    msg_ok "Stopped Service"

    msg_info "Backing up Data"
    create_backup /usr/local/lsws/conf /usr/local/lsws/admin/conf /usr/local/lsws/Example
    msg_ok "Backed up Data"

    msg_info "Updating ${APP}"
    OLS_RELEASE="${CHECK_UPDATE_RELEASE#v}"
    OLS_ARCH="x86_64"
    [[ "$(arch)" == "aarch64" ]] && OLS_ARCH="aarch64"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://github.com/litespeedtech/openlitespeed/releases/download/v${OLS_RELEASE}/openlitespeed-${OLS_RELEASE}-${OLS_ARCH}-linux.tgz" -o /tmp/openlitespeed.tgz
    rm -rf /tmp/openlitespeed
    mkdir -p /tmp/openlitespeed
    tar -xzf /tmp/openlitespeed.tgz -C /tmp/openlitespeed
    rm -f /tmp/openlitespeed.tgz
    "$STD" bash /tmp/openlitespeed/install.sh /usr/local/lsws nobody nobody admin yes root@localhost yes 7080 no /tmp yes 8088 no
    rm -rf /tmp/openlitespeed
    msg_ok "Updated ${APP}"

    msg_info "Restoring Data"
    cp -rf "$BACKUP_DIR/conf"/. /usr/local/lsws/conf/
    cp -rf "$BACKUP_DIR/admin/conf"/. /usr/local/lsws/admin/conf/
    [[ -d "$BACKUP_DIR/Example" ]] && cp -rf "$BACKUP_DIR/Example"/. /usr/local/lsws/Example/
    rm -rf "$BACKUP_DIR"
    msg_ok "Restored Data"

    msg_info "Starting Service"
    systemctl start lshttpd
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8088${CL}"
echo -e "${INFO}${YW} Administration interface:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7080${CL}"
