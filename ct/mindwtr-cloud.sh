#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dongdongbh/Mindwtr

APP="Mindwtr Cloud"
var_tags="${var_tags:-productivity;todo;gtd}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_mindwtr_cloud_version="${var_mindwtr_cloud_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mindwtr-cloud-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mindwtr-cloud"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/mindwtr-cloud/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_mindwtr_cloud_version:-}" && "${var_mindwtr_cloud_version}" != "latest" ]]; then
    pinned="v${var_mindwtr_cloud_version#v}"
  fi

  if check_for_gh_release "mindwtr-cloud" "dongdongbh/Mindwtr" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # mindwtr-cloud-update rebuilds the server from the release source
    # tarball before stopping the service for the file swap, and restarts
    # it on failure. Sync data and the auth token are not touched.
    $STD /usr/local/bin/mindwtr-cloud-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start mindwtr-cloud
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
echo -e "${INFO}${YW} Sync endpoint:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8787${CL}"
echo -e "${INFO}${YW} In Mindwtr Settings > Sync > Self-Hosted, use the URL above and the sync token shown at install (stored in the container at /etc/mindwtr-cloud/mindwtr-cloud.env).${CL}"
