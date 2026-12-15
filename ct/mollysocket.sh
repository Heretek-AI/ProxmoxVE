#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mollyim/mollysocket

APP="MollySocket"
var_tags="${var_tags:-messaging;signal;unifiedpush;push}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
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

  if [[ ! -x /opt/mollysocket/mollysocket ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "mollysocket" "mollyim/mollysocket"; then
    local asset_arch=""
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_arch="amd64" ;;
    arm64 | aarch64) asset_arch="arm64" ;;
    armhf | armv7l) asset_arch="arm_v7" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    msg_info "Stopping Service"
    systemctl stop mollysocket
    msg_ok "Stopped Service"

    create_backup /opt/mollysocket/conf.toml /opt/mollysocket/vapid.key /opt/mollysocket/mollysocket.db

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    fetch_and_deploy_gh_release "mollysocket" "mollyim/mollysocket" "singlefile" "latest" "/opt/mollysocket" "mollysocket-linux_${asset_arch}"
    chown root:mollysocket /opt/mollysocket/mollysocket
    chmod 755 /opt/mollysocket/mollysocket
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start mollysocket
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8020${CL}"
echo -e "${INFO}${YW} Molly can only connect over HTTPS: put a TLS reverse proxy in front of this port (forward Host and X-Original-URL). Do not expose plain HTTP to the internet.${CL}"
echo -e "${INFO}${YW} After registering your Molly account, restrict allowed_uuids in /opt/mollysocket/conf.toml to your account UUID, then run: systemctl restart mollysocket${CL}"
