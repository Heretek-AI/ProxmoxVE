#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ory.com/kratos | https://github.com/ory/kratos

APP="Kratos"
var_tags="${var_tags:-identity;authentication;ory}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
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

  if [[ ! -f /opt/kratos/kratos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "kratos" "ory/kratos"; then
    msg_info "Stopping Service"
    systemctl stop kratos
    msg_ok "Stopped Service"

    msg_info "Backing up Configuration and Data"
    create_backup /etc/kratos /var/lib/kratos
    msg_ok "Backed up Configuration and Data"

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "kratos" "ory/kratos" "prebuild" "latest" "/opt/kratos" "kratos_*_linux_sqlite_$(arch_resolve "64bit" "arm64").tar.gz"
    msg_ok "Updated Kratos binary"

    restore_backup

    msg_info "Migrating Database"
    /opt/kratos/kratos migrate sql -e --yes -c /etc/kratos/kratos.yaml
    msg_ok "Migrated Database"

    msg_info "Starting Service"
    systemctl start kratos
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
echo -e "${INFO}${YW} Access it using the following URLs:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Public API: http://${IP}:4433/health/ready${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Admin API:  http://${IP}:4434/health/ready${CL}"
