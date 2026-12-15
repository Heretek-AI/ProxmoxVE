#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lissy93/networking-toolbox

APP="Networking Toolbox"
var_tags="${var_tags:-network;tools;utilities}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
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

  if [[ ! -d /opt/networking-toolbox ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "networking-toolbox" "lissy93/networking-toolbox"; then
    msg_info "Stopping Service"
    systemctl stop networking-toolbox
    msg_ok "Stopped Service"

    NODE_VERSION="22" setup_nodejs

    # Networking Toolbox is stateless (preferences live in the browser), so
    # there is no config or data to preserve across the clean install.
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "networking-toolbox" "lissy93/networking-toolbox" "tarball" "latest" "/opt/networking-toolbox"

    msg_info "Building ${APP} (Patience)"
    cd /opt/networking-toolbox || exit
    $STD npm ci --no-audit --no-fund
    $STD npm run build:node
    if [[ ! -f /opt/networking-toolbox/build/handler.js ]]; then
      msg_error "Node build output missing (build/handler.js); refusing to start a static build"
      exit 1
    fi
    $STD npm prune --omit=dev --no-audit --no-fund
    chown -R networking-toolbox:networking-toolbox /opt/networking-toolbox
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start networking-toolbox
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
