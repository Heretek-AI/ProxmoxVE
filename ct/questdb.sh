#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://questdb.com

APP="QuestDB"
var_tags="${var_tags:-database;timeseries;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/questdb/bin/questdb.sh ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "questdb" "questdb/questdb"; then
    msg_info "Stopping Service"
    systemctl stop questdb
    msg_ok "Stopped Service"

    msg_info "Updating QuestDB"
    # Upstream publishes the x86_64 runtime as questdb-<ver>-rt-linux-x86-64.tar.gz
    # (hyphen, not the x86_64 that uname -m reports).
    if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release "questdb" "questdb/questdb" "prebuild" "latest" "/opt/questdb" "questdb-*-rt-linux-x86-64.tar.gz"; then
      msg_error "QuestDB update failed. Restarting the service with the previous installation."
      systemctl start questdb 2>/dev/null || true
      exit 1
    fi
    if ! chmod +x /opt/questdb/bin/questdb.sh /opt/questdb/bin/java /opt/questdb/bin/keytool /opt/questdb/bin/print-hello.sh; then
      msg_error "QuestDB update failed while setting executable bits. Restarting the service."
      systemctl start questdb 2>/dev/null || true
      exit 1
    fi
    msg_ok "Updated QuestDB"

    msg_info "Starting Service"
    systemctl start questdb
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:9000${CL}"
echo -e "${INFO}${YW} PostgreSQL wire protocol on port 8812, ILP ingestion on port 9009.${CL}"
echo -e "${INFO}${YW} PostgreSQL wire password is generated at install and stored in /var/lib/questdb/conf/server.conf (pg.password, mode 600).${CL}"
