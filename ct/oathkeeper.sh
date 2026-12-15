#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ory.com/oathkeeper

APP="Ory Oathkeeper"
var_tags="${var_tags:-identity;access;proxy;security}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# ("oryoathkeeper-install"), which does not match the real installer
# path install/oathkeeper-install.sh. Set the slug AFTER variables()
# (cf. ct/netboot-xyz.sh, #662 pattern).
NSAPP="oathkeeper"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/oathkeeper/oathkeeper ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "oathkeeper" "ory/oathkeeper"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # Stage + verify BEFORE touching the service: oathkeeper-deploy
    # downloads into a temp dir, verifies the SHA-256, smoke-tests the
    # staged binary, and only then atomically swaps
    # /opt/oathkeeper/oathkeeper (.new + mv). The running process keeps
    # the old inode, and a failed download/verify leaves the service
    # running untouched on the previous version.
    if ! $STD /usr/local/bin/oathkeeper-deploy "$CHECK_UPDATE_RELEASE"; then
      msg_error "Failed to download/verify ${APP} ${CHECK_UPDATE_RELEASE}; service left running on previous version"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Restarting Service"
    if ! systemctl restart oathkeeper; then
      msg_error "Failed to restart oathkeeper after update; attempting to start it again"
      systemctl start oathkeeper || true
      if ! systemctl is-active --quiet oathkeeper; then
        msg_error "Oathkeeper failed to start after update; check: journalctl -u oathkeeper"
        exit 1
      fi
    fi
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
echo -e "${INFO}${YW} Reverse proxy (port 4455):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4455${CL}"
echo -e "${INFO}${YW} Decision/API (port 4456):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4456/decisions${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/oathkeeper/oathkeeper.yaml${CL}"
echo -e "${INFO}${YW} Access rules (inside the container): /etc/oathkeeper/access-rules.json (default: deny-all; replace deny-all when adding allow rules, overlapping matches are rejected)${CL}"
