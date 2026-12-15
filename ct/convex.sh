#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://docs.convex.dev/self-hosting

APP="Convex"
var_tags="${var_tags:-database;backend;convex}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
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

  if [[ ! -f /opt/convex/convex-local-backend ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/convex/convex-update-src; then
    msg_error "Update failed for ${APP}; check journalctl -u convex."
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
echo -e "${INFO}${YW} Backend API (use as CONVEX_SELF_HOSTED_URL):${CL}"
echo -e "${TAB}${GATEWAY}${IP}:3210${CL}"
echo -e "${INFO}${YW} HTTP Actions site (use as site URL):${CL}"
echo -e "${TAB}${GATEWAY}${IP}:3211${CL}"
echo -e "${INFO}${YW} Admin key and instance secret are in /opt/convex/admin-key.txt and /opt/convex/instance-secret.txt (0600, owned by the convex user).${CL}"
echo -e "${INFO}${YW} The self-hosted dashboard is a separate upstream image; this LXC installs the backend binary only.${CL}"
