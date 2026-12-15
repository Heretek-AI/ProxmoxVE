#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://znc.in

APP="ZNC"
var_tags="${var_tags:-chat;irc;bouncer}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_znc_version="${var_znc_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/znc ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_znc_version:-}" && "${var_znc_version}" != "latest" ]]; then
    pinned="${var_znc_version#znc-}"
  fi

  msg_info "Updating ${APP} to Debian's latest znc package"
  # znc-update downloads and verifies the .deb (Debian repository hash) before
  # stopping the service for the binary swap, and restarts it on failure.
  $STD /usr/local/bin/znc-update "${pinned}"
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  systemctl start znc
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:6697${CL}"
echo -e "${INFO}${YW} Server config: /var/lib/znc/configs/znc.conf${CL}"
echo -e "${INFO}${YW} Generated admin credentials: /root/znc.creds${CL}"
