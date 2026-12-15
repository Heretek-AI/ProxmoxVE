#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/teamhanko/hanko

APP="Hanko"
var_tags="${var_tags:-auth;passkey;identity}"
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

  if [[ ! -x /opt/hanko/hanko || ! -f /opt/hanko/config/config.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "hanko" "teamhanko/hanko" "" "" "backend/"; then
    msg_info "Stopping Service"
    systemctl stop hanko
    msg_ok "Stopped Service"

    create_backup /opt/hanko/config/config.yaml

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "hanko" "teamhanko/hanko" "prebuild" "latest" "/opt/hanko" "hanko_*_Linux_$(arch_resolve "x86_64" "arm64").tar.gz" "backend/"

    restore_backup

    msg_info "Applying Database Migrations"
    /opt/hanko/hanko migrate up --config /opt/hanko/config/config.yaml
    msg_ok "Applied Database Migrations"

    msg_info "Starting Service"
    systemctl start hanko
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
echo -e "${INFO}${YW} Public API (backend only - no bundled web UI). Protect the Admin API (port 8001, loopback only inside the container) through your reverse proxy or API gateway, and set WebAuthn/CORS origins in /opt/hanko/config/config.yaml to your real domain before production use.${CL}"
echo -e "${INFO}${YW} Access the public API using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8000${CL}"
