#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://cyberpanel.net | Github: https://github.com/usmannasir/cyberpanel

APP="CyberPanel"
var_tags="${var_tags:-hosting;webserver}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-15}"
var_os="${var_os:-ubuntu}"
var_version="${var_version:-24.04}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /usr/local/CyberCP ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Upstream updates through its own `cyberpanel upgrade` command (the
  # utility the installer drops in as /usr/bin/cyberpanel_utility); the
  # installer itself refuses to run over an existing installation.
  if command -v cyberpanel >/dev/null 2>&1; then
    msg_info "Updating ${APP}"
    cyberpanel upgrade
  elif [[ -x /usr/bin/cyberpanel_utility ]]; then
    msg_info "Updating ${APP}"
    /usr/bin/cyberpanel_utility upgrade
  else
    msg_error "Upstream cyberpanel command not found; cannot update ${APP}."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8090${CL}"
