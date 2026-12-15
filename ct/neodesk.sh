#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://neode.sk

APP="NeoDesk"
var_tags="${var_tags:-remote-desktop;rustdesk}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Public DNS name or IP RustDesk clients use to reach this server. Empty
# means the container's LAN address. Exported so the install script inside
# the container sees the same value.
export var_neodesk_hostname="${var_neodesk_hostname:-}"
# Optional web-console admin password (8-128 UTF-16 units, the upstream
# password rule). Empty means one is generated at install and stored in
# ~/neodesk.creds in the container.
export var_neodesk_admin_password="${var_neodesk_admin_password:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/neodesk/neodesk-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "neodesk" "neodeskapp/neodesk"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/neodesk-update "$CHECK_UPDATE_RELEASE"
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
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
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:5443${CL}"
echo -e "${INFO}${YW} Web console sign-in (inside the container): cat ~/neodesk.creds${CL}"
echo -e "${INFO}${YW} RustDesk clients use ports 21114-21117 and 21121 on this host.${CL}"
