#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.hestiacp.com

APP="HestiaCP"
var_tags="${var_tags:-hosting;control-panel;webmail}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Privileged: Hestia installs iptables/fail2ban rules and binds privileged
# ports (80/443/25/993...). An unprivileged LXC gets EPERM on the firewall
# programming and capability-restricted binds; Hestia targets a dedicated
# host/root-owned system, so run this container privileged.
var_unprivileged="${var_unprivileged:-0}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /usr/local/hestia ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Hestia ships its own apt repository (apt.hestiacp.com) and autoupdate
  # cron (v-add-cron-hestia-autoupdate apt). /usr/bin/update therefore only
  # refreshes the package index and upgrades; the hestia package itself is
  # pinned/updated by Hestia's own repository machinery, like upstream.
  msg_info "Updating ${APP}"
  $STD apt-get update
  $STD apt-get -y upgrade
  msg_ok "Updated ${APP} Successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8083${CL}"
echo -e "${INFO}${YW} Admin credentials are stored in /root/hestiacp.creds inside the container (mode 600).${CL}"
