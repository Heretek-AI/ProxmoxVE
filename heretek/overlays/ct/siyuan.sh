#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/siyuan-note/siyuan

APP="SiYuan"
var_tags="${var_tags:-knowledge;notes;markdown}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/siyuan-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="siyuan"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/siyuan/current/kernel/SiYuan-Kernel ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Re-downloads the latest stable release, verifies it against the
  # published SHA-256 digest, swaps the versioned app directory, and
  # restarts the service. Workspace and access code are untouched.
  msg_info "Updating ${APP}"
  if [[ -x /usr/local/bin/siyuan-update ]]; then
    $STD /usr/local/bin/siyuan-update
  else
    msg_error "Updater not found at /usr/local/bin/siyuan-update"
    exit 1
  fi
  msg_ok "Updated ${APP} (verify with: cat /opt/siyuan/VERSION)"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:6806${CL}"
echo -e "${INFO}${YW} The generated lock-screen access code is in the container:${CL}"
echo -e "${TAB}pct exec ${CTID} -- cat /opt/siyuan/siyuan.env${CL}"
echo -e "${INFO}${YW} Workspace: /opt/siyuan/workspace${CL}"
