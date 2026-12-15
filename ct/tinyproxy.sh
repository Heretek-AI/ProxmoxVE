#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tinyproxy/tinyproxy

APP="Tinyproxy"
var_tags="${var_tags:-proxy;network;http}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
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

  if [[ ! -x /usr/bin/tinyproxy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP} (Debian package)"
  $STD apt-get update
  # --force-confold keeps local edits to /etc/tinyproxy/tinyproxy.conf
  # (Allow rules, optional BasicAuth) instead of prompting or replacing
  # them with the packaged defaults on upgrade.
  $STD apt-get install -y -o Dpkg::Options::="--force-confold" tinyproxy
  msg_ok "Updated ${APP}"

  msg_info "Restarting ${APP} Service"
  systemctl restart tinyproxy
  if ! systemctl is-active --quiet tinyproxy; then
    msg_error "${APP} failed to restart; check: journalctl -u tinyproxy"
    exit 1
  fi
  msg_ok "Restarted ${APP} Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Configure clients to use this HTTP proxy:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8888${CL}"
echo -e "${INFO}${YW} Config: /etc/tinyproxy/tinyproxy.conf${CL}"
echo -e "${YW} WARNING: no authentication by default - trusted/private networks only, never expose to the internet.${CL}"
