#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://invoiceplane.com/

APP="InvoicePlane"
var_tags="${var_tags:-finance;invoicing;accounting}"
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

  if [[ ! -d /opt/invoiceplane ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # No configuration-preserving update path exists yet: the installer
  # unconditionally provisions the database and overwrites ipconfig.php
  # from the example, discarding the saved encryption key and setup state.
  # Do not offer it as an update; the catalog marks this app not updateable.
  msg_error "No automatic update is available for ${APP}; back up ipconfig.php and uploads before any manual upgrade."
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
INFO_PREFIX="${INFO}${YW}"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO_PREFIX} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}/index.php/setup${CL}\n${INFO_PREFIX}Note: HTTPS uses a self-signed certificate generated at install; replace /etc/ssl/certs/invoiceplane.crt with a CA-issued cert for production.${CL}"
echo -e "${INFO_PREFIX}Database credentials are in ~/invoiceplane.creds${CL}"
