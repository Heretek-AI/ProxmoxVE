#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/owncloud/ocis

APP="ownCloud Infinite Scale"
var_tags="${var_tags:-file-sharing;collaboration;owncloud;ocis}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_ocis_version="${var_ocis_version:-}"
export var_ocis_url="${var_ocis_url:-}"
export var_ocis_bind="${var_ocis_bind:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/ocis/ocis ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "ocis" "owncloud/ocis"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # ocis-update downloads and verifies the release before stopping
    # the service for the binary swap, and restarts it on failure.
    $STD /usr/local/bin/ocis-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start ocis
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
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:9200${CL}"
echo -e "${INFO}${YW} The proxy binds loopback 127.0.0.1:9200 by default (self-signed certificate); widen PROXY_HTTP_ADDR in /etc/ocis/ocis.env and restart ocis to serve the LAN, or put a TLS reverse proxy in front.${CL}"
echo -e "${INFO}${YW} Admin user: admin - generated password in /etc/ocis/admin-password.txt (mode 0600) and in /etc/ocis/ocis.yaml.${CL}"
