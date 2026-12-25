#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/blastbeng/spotisub

APP="Spotisub"
var_tags="${var_tags:-media;music;spotify;subsonic}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_spotisub_version="${var_spotisub_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/spotisub ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_spotisub_version:-}" && "${var_spotisub_version}" != "latest" ]]; then
    pinned="v${var_spotisub_version#v}"
  fi

  if ! check_for_gh_release "spotisub" "blastbeng/spotisub" "${pinned}"; then
    exit 0
  fi

  msg_info "Stopping Service"
  systemctl stop spotisub || true
  msg_ok "Stopped Service"

  msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
  # spotisub-deploy stages, verifies and atomically swaps the new
  # release; /etc/spotisub/spotisub.env and the cache directory are
  # never rewritten by an update.
  $STD /usr/local/bin/spotisub-deploy "${CHECK_UPDATE_RELEASE}"
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  systemctl start spotisub
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:5183${CL}"
echo -e "${INFO}${YW} Configure Spotify and Subsonic credentials in /etc/spotisub/spotisub.env, then restart the spotisub service.${CL}"
