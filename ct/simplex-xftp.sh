#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://simplex.chat/docs/xftp-server.html

APP="SimpleX XFTP/SMP"
var_tags="${var_tags:-messenger;privacy;simplex}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/simplex-xftp-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="simplex-xftp"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/simplexmq/smp-server || ! -f /opt/simplexmq/xftp-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/simplexmq/simplex-servers-update-src all; then
    msg_error "Update failed for ${APP}; check journalctl -u smp-server -u xftp-server."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} SMP server address (from journal -u smp-server):${CL}"
echo -e "${TAB}${GATEWAY}smp://<fingerprint>@<fqdn>:5223${CL}"
echo -e "${INFO}${YW} XFTP server address (from journal -u xftp-server):${CL}"
echo -e "${TAB}${GATEWAY}xftp://<fingerprint>@<fqdn>${CL}"
echo -e "${INFO}${YW} Both servers bind TCP 5223 and 443. SMP also uses 443 for its transport; the XFTP transport is 443. Run only one of them on 443 or change the other port in its .ini file.${CL}"
