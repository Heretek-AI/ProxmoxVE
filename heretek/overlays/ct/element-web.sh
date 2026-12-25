#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/element-hq/element-web

APP="Element Web"
var_tags="${var_tags:-matrix;messaging;chat}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-5}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_element_web_version="${var_element_web_version:-}"
export var_element_web_homeserver_url="${var_element_web_homeserver_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/element-web-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="element-web"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/element-web/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_element_web_version:-}" && "${var_element_web_version}" != "latest" ]]; then
    pinned="v${var_element_web_version#v}"
  fi

  if check_for_gh_release "element-web" "element-hq/element-web" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # element-web-update downloads and verifies the release tarball before
    # swapping the webroot, and restarts nginx on failure; it preserves
    # /opt/element-web/config.json across the update.
    $STD /usr/local/bin/element-web-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
