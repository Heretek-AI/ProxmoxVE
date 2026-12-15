#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gaseous-project/gaseous-server

APP="Gaseous Server"
var_tags="${var_tags:-games;emulation;roms}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty means "upstream default 5198" at install time and "keep the port
# already in /opt/gaseous-server/.env" on update, so never default it
# here: a non-empty default would reset a customised port on every update.
export var_gaseous_host_port="${var_gaseous_host_port:-}"
export var_gaseous_igdb_client_id="${var_gaseous_igdb_client_id:-}"
export var_gaseous_igdb_client_secret="${var_gaseous_igdb_client_secret:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("gaseousserver-install"); set the slug explicitly AFTER
# variables() so core always resolves install/gaseous-server-install.sh
# (cf. ct/albyhub.sh, ct/keto.sh pattern).
NSAPP="gaseous-server"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/gaseous-server/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  if ! /opt/gaseous-server/gaseous-update "${var_gaseous_host_port:-}" "${var_gaseous_igdb_client_id:-}" "${var_gaseous_igdb_client_secret:-}"; then
    msg_error "Update failed for ${APP}; check journalctl -u gaseous-server."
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
echo -e "${INFO}${YW} Access it using the following URL (complete the first-run setup wizard to create the administrator account):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:${var_gaseous_host_port:-5198}${CL}"
echo -e "${INFO}${YW} (5198 is the default; a customised var_gaseous_host_port changes it.)${CL}"
echo -e "${INFO}${YW} Configuration (database password inside, mode 0600): /opt/gaseous-server/.env${CL}"
echo -e "${INFO}${YW} Application data: /opt/gaseous-server/data (config.json, ROMs, saves)${CL}"
