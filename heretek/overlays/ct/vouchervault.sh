#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/l4rm4nd/VoucherVault

APP="VoucherVault"
var_tags="${var_tags:-finance;vouchers;giftcards}"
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

  if [[ ! -f /opt/vouchervault/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/vouchervault/vouchervault-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u vouchervault."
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:8000${CL}"
echo -e "${INFO}${YW} First login is user admin; its auto-generated password is printed once in the container logs on first start. Retrieve it inside the container with: docker compose -f /opt/vouchervault/docker-compose.yml --env-file /opt/vouchervault/.env logs app${CL}"
echo -e "${INFO}${YW} Back up /opt/vouchervault/volume-data (SQLite database and uploads) before updating.${CL}"
