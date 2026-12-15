#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Cacti/cacti

APP="Cacti"
var_tags="${var_tags:-monitoring;network;graphs}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_cacti_version="${var_cacti_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/cacti-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="cacti"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/cacti/include/config.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if ! $STD /usr/local/bin/cacti-update; then
    msg_error "${APP} update failed; check: journalctl -u cacti -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit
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
printf -v _cs_link '%s%s%s%s:80/cacti/%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s Sign in as admin with the generated password in /root/cacti.creds (mode 600) and change it on first login.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated database password inside, mode 0600): /opt/cacti/include/config.php%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
