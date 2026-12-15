#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/intelowlproject/IntelOwl

APP="IntelOwl"
var_tags="${var_tags:-security;threat-intelligence;malware-analysis}"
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

  if [[ ! -d /opt/intelowl ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ ! -f /opt/intelowl/docker/.env ]]; then
    msg_error "No ${APP} Configuration Found!"
    exit
  fi

  msg_info "Stopping ${APP} Services"
  systemctl stop intelowl
  msg_ok "Stopped ${APP} Services"

  msg_info "Backing up Configuration"
  mkdir -p /opt/intelowl_backup
  cp /opt/intelowl/docker/env_file_app /opt/intelowl/docker/env_file_postgres /opt/intelowl_backup/ 2>/dev/null || true
  msg_ok "Backed up Configuration"

  msg_info "Updating ${APP} to v6.8.0"
  # Re-fetch the pinned upstream release and restore the local secrets
  # afterwards; env_file_app / env_file_postgres are never overwritten.
  INTELLOWL_UPDATE=1 bash /opt/intelowl/update_intelowl.sh
  msg_ok "Updated ${APP}"

  msg_info "Restoring Configuration"
  cp /opt/intelowl_backup/env_file_app /opt/intelowl/docker/env_file_app 2>/dev/null || true
  cp /opt/intelowl_backup/env_file_postgres /opt/intelowl/docker/env_file_postgres 2>/dev/null || true
  chmod 600 /opt/intelowl/docker/env_file_app /opt/intelowl/docker/env_file_postgres 2>/dev/null || true
  rm -rf /opt/intelowl_backup
  msg_ok "Restored Configuration"

  msg_info "Starting ${APP} Services"
  systemctl start intelowl
  msg_ok "Started ${APP} Services"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:80${CL}"
echo -e "${INFO}${YW} Create the first user inside the container:${CL}"
echo -e "${TAB}docker exec -it intelowl_uwsgi python3 manage.py createsuperuser${CL}"
