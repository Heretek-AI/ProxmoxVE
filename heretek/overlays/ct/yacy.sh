#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://yacy.net

APP="YaCy"
var_tags="${var_tags:-search;p2p;crawler}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_yacy_version="${var_yacy_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/yacy-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="yacy"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/yacy-update || ! -f /opt/yacy_version.txt ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # yacy-update resolves the newest upstream tarball release (or the
  # pinned var_yacy_version when the operator sets one), verifies the
  # SHA-256 for the pinned release, swaps the code tree while keeping
  # DATA/, health-checks port 8090 and rolls back on failure.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/yacy-update "${var_yacy_version:-latest}"; then
    msg_error "Updating ${APP} failed; check: journalctl -u yacy -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:8090%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_conf '%s%s Config: /opt/yacy/DATA/SETTINGS/yacy.conf%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_pw '%s%s Admin password (generated per install, mode 0600): /root/yacy-admin-password.txt inside the container%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_pw}"
