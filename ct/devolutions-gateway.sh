#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Devolutions/devolutions-gateway

APP="Devolutions Gateway"
var_tags="${var_tags:-gateway;rdp;ssh;remote-access}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Standalone web application user. Optional: when var_dgw_password is
# unset the installer prompts on the controlling terminal, or generates
# a random password stored in /etc/devolutions-gateway/.webapp-initial-password
# (mode 600) for unattended runs. Never put the password in the JSON.
var_dgw_user="${var_dgw_user:-admin}"
var_dgw_password="${var_dgw_password:-}"
var_dgw_hostname="${var_dgw_hostname:-}"
export var_dgw_user="${var_dgw_user:-admin}"
export var_dgw_password="${var_dgw_password:-}"
export var_dgw_hostname="${var_dgw_hostname:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# ("devolutionsgateway-install"), which does not match the real installer
# path install/devolutions-gateway-install.sh. Set the hyphenated slug
# AFTER variables() (pattern: ct/linux-malware-detect.sh).
NSAPP="devolutions-gateway"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/devolutions-gateway ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "devolutions-gateway" "Devolutions/devolutions-gateway"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # devolutions-gateway-update downloads and verifies the official
    # .deb against the release checksums file before stopping the
    # service; the configuration directory is preserved by the package.
    if ! $STD /usr/local/bin/devolutions-gateway-update "${CHECK_UPDATE_RELEASE#v}"; then
      msg_error "Failed to update ${APP}; restarting service."
      systemctl start devolutions-gateway
      exit 1
    fi
    echo "${CHECK_UPDATE_RELEASE#v}" >"${HOME:-/root}/.devolutions-gateway"
    msg_ok "Updated ${APP} ${CHECK_UPDATE_RELEASE}"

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
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:7171/jet/webapp/client${CL}"
echo -e "${INFO}${YW} Standalone webapp user: ${var_dgw_user:-admin} (password: see /etc/devolutions-gateway/.webapp-initial-password if it was generated)${CL}"
echo -e "${INFO}${YW} Config: /etc/devolutions-gateway/gateway.json and users.txt in the same directory${CL}"
