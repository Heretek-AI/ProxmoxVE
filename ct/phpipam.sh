#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/phpipam/phpipam

APP="phpIPAM"
var_tags="${var_tags:-network;ipam}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/phpipam-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="phpipam"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/phpipam/config.php || ! -f /etc/phpipam/version || ! -x /usr/local/bin/phpipam-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if ! $STD /usr/local/bin/phpipam-update; then
    msg_error "${APP} update failed; check: journalctl -u nginx -u php8.4-fpm -n 50"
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
printf -v _pi_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_pi_done}"
printf -v _pi_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_pi_url}"
printf -v _pi_link '%s%s%s%s:80/%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_pi_link}"
printf -v _pi_first '%s%s Sign in as Admin with the generated password in /root/phpipam.creds (mode 600) and change it on first login.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_pi_first}"
printf -v _pi_conf '%s%s Config (generated database password inside, mode 0640): /opt/phpipam/config.php%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_pi_conf}"
