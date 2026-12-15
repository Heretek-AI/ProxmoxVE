#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/panteLx/BetterShift

APP="BetterShift"
var_tags="${var_tags:-calendar;scheduling;shifts}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Upstream only publishes linux/amd64 images since v3.0.0 (v2.2.1 was the
# last arm64 build); the official image is deployed via Docker in the LXC.
var_arm64="${var_arm64:-no}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_bettershift_version="${var_bettershift_version:-}"
export var_bettershift_tz="${var_bettershift_tz:-Europe/Berlin}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("bettershift-install"); set them explicitly AFTER
# variables() so core always resolves install/bettershift-install.sh
# (cf. ct/albyhub.sh, ct/siyuan.sh).
NSAPP="bettershift"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/bettershift/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_bettershift_version:-}" && "${var_bettershift_version}" != "latest" ]]; then
    pinned="v${var_bettershift_version#v}"
  fi

  if check_for_gh_release "bettershift" "panteLx/BetterShift" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/bettershift-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u bettershift -n 50"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} The first registered user becomes superadmin. No default credentials are created.${CL}"
echo -e "${INFO}${YW} Config (session secret inside, mode 0600): /opt/bettershift/.env${CL}"
