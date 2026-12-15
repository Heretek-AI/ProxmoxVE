#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bassmaster187/TeslaLogger

APP="TeslaLogger"
var_tags="${var_tags:-tesla;vehicle;logging;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/teslalogger/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /opt/teslalogger/teslalogger-update ]]; then
    msg_error "TeslaLogger updater not found at /opt/teslalogger/teslalogger-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # teslalogger-update downloads the upstream NET8 docker-compose.yml and
  # .env, verifies them against the pinned SHA-256 hashes, and only then
  # pulls the new images. The live compose file and the operator's .env
  # are replaced only after verification and a successful pull; on any
  # failure the previously working stack is restarted (see the updater).
  $STD /opt/teslalogger/teslalogger-update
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8888/admin/${CL}"
echo -e "${INFO}${YW} Grafana: ${IP}:3000 (admin / teslalogger — change the password after first login)${CL}"
echo -e "${INFO}${YW} First run can take several minutes to initialise the database; enter your Tesla credentials under Settings / MyTesla Credentials.${CL}"
