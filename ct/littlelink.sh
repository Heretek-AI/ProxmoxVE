#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sethcottle/littlelink

APP="LittleLink"
var_tags="${var_tags:-linktree;links;static}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Default to the digest-pinned v3.11.0 so a fresh install is always
# SHA-256 verified; `latest` is opt-in (or used by /usr/bin/update).
export var_littlelink_version="${var_littlelink_version:-v3.11.0}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/littlelink/index.html ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_littlelink_version:-}" && "${var_littlelink_version}" != "latest" ]]; then
    pinned="v${var_littlelink_version#v}"
  fi

  if check_for_gh_release "littlelink" "sethcottle/littlelink" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # littlelink-update downloads the release tarball, verifies its
    # SHA-256 where a digest is recorded, layout-checks it, restarts
    # nginx on failure, and preserves the operator's index.html and
    # images/avatar* across the webroot swap.
    $STD /usr/local/bin/littlelink-update "${CHECK_UPDATE_RELEASE}"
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
echo -e "${INFO}${YW} Web root (inside the container): /opt/littlelink — edit index.html and images/avatar.png there, then hard-refresh the page.${CL}"
echo -e "${INFO}${YW} Updates preserve your edited index.html and avatar images; CSS, JS, fonts and icons other than the avatar come from the new release.${CL}"
