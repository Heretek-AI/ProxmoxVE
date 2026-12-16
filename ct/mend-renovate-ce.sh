#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mend/renovate-ce-ee

APP="Mend Renovate CE"
var_tags="${var_tags:-devops;automation;renovate}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-15}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/mend-renovate-ce-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Mend Renovate CE"
# as a slug would not).
NSAPP="mend-renovate-ce"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/mend-renovate-ce ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ ! -f /opt/mend-renovate-ce/docker-compose.yml ]]; then
    msg_error "No ${APP} docker-compose.yml Found!"
    exit
  fi

  msg_info "Pulling ${APP} Container Image (Pinned Digest)"
  cd /opt/mend-renovate-ce || exit
  $STD docker compose pull
  msg_ok "Pulled ${APP} Container Image"

  msg_info "Recreating ${APP} Services"
  $STD docker compose up -d
  msg_ok "Recreated ${APP} Services"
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
echo -e "${INFO}${YW} Configure the license key and TOS in: /opt/mend-renovate-ce/.env${CL}"
