#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/beyonders-studio/initiative

APP="Initiative"
var_tags="${var_tags:-workspace;collaboration;projects}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_initiative_version="${var_initiative_version:-}"
export var_app_url="${var_app_url:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/initiative-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_initiative_version:-}" && "${var_initiative_version}" != "latest" ]]; then
    pinned="v${var_initiative_version#v}"
  fi

  if check_for_gh_release "initiative" "beyonders-studio/initiative" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # initiative-update verifies the .deb checksum before touching the
    # running service, preserves /etc/initiative/server.env and
    # /var/lib/initiative across the upgrade, and requires a healthy
    # readiness answer after the restart (degraded = warning).
    $STD /usr/local/bin/initiative-update "${CHECK_UPDATE_RELEASE}"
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
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}${CL}"
echo -e "${INFO}${YW} The certificate is self-signed: accept the warning or replace it, then register the first account (it becomes the owner) on a private network.${CL}"
echo -e "${INFO}${YW} Server config: /etc/initiative/server.env${CL}"
