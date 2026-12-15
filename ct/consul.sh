#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.consul.io

APP="HashiCorp Consul"
var_tags="${var_tags:-consul;service-discovery;hashicorp}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_consul_version="${var_consul_version:-2.1.1}"

header_info "$APP"
variables
# Guarantee the slug matches install/consul-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="consul"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/consul ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # consul-update downloads and verifies the release against HashiCorp's
  # SHA256SUMS before stopping the service for the binary swap, restarts
  # it on failure, and exits as a no-op when the installed version is
  # already current. Data and configuration are never touched.
  $STD /usr/local/bin/consul-update latest
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  systemctl start consul
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:8500${CL}"
echo -e "${INFO}${YW} ACLs are enabled with a deny-by-default policy: bootstrap your first admin token inside the container (see the script notes).${CL}"
echo -e "${INFO}${YW} Config: /etc/consul.d/server.hcl${CL}"
