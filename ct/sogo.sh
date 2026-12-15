#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://sogo.nu

APP="SOGo"
var_tags="${var_tags:-mail;groupware;calendar}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_sogo_external_scheme="${var_sogo_external_scheme:-http}"
export var_sogo_external_port="${var_sogo_external_port:-80}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/sogo-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # sogo-update runs apt-get update && apt-get install -y sogo (Debian-main
  # signed packages), refreshes only managed sogo.conf values (database
  # password URLs, SOGoPasswordChangeEnabled) when the package changes —
  # operator-edited mail-server settings are preserved — and restarts
  # apache2, sogo.service and memcached. The database/accounts are untouched.
  $STD /usr/local/bin/sogo-update
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/SOGo${CL}"
echo -e "${INFO}${YW} Log in as the admin user (password in /etc/sogo/admin-credentials, mode 600) or create SOGo users from the SQL sogo_view table — see the JSON notes for the full first-login steps.${CL}"
echo -e "${INFO}${YW} SOGo is a groupware front end (webmail/CalDAV/CardDAV/ActiveSync) only — it does not bundle an IMAP or SMTP server. Point SOGoIMAPServer/SOGoSMTPServer/SOGoSieveServer in /etc/sogo/sogo.conf at your existing mail stack.${CL}"
