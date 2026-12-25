#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.opensignlabs.com | Github: https://github.com/OpenSignLabs/OpenSign

APP="OpenSign"
var_tags="${var_tags:-documents;esignature;pdf;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/opensign/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  # Images are pinned by digest in /opt/opensign/docker-compose.yml;
  # pulling and recreating reapplies those pins. Upstream publishes
  # the OpenSign images under the mutable `main` tag only, so to move
  # to a newer build, update the digests there first (see the
  # frontend catalogue notes for the current pins).
  $STD docker compose -f /opt/opensign/docker-compose.yml pull
  if [[ -f /etc/systemd/system/opensign.service ]]; then
    $STD systemctl restart opensign
  else
    $STD docker compose -f /opt/opensign/docker-compose.yml up -d
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3001${CL}"
echo -e "${INFO}${YW} The first account you register becomes the administrator. The generated MASTER_KEY, signing-certificate passphrase and SMTP settings live in /opt/opensign/.env inside the container (mode 600):${CL}"
echo -e "${TAB}${BGN}pct exec ${CTID} -- cat /opt/opensign/.env${CL}"
