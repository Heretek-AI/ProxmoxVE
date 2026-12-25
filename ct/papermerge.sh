#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://papermerge.dev | Github: https://github.com/papermerge/papermerge-core

APP="Papermerge"
var_tags="${var_tags:-documents;ocr;paperless;productivity}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-24}"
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

  if [[ ! -f /opt/papermerge/compose.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  # Images are pinned by tag in /opt/papermerge/compose.yaml; pulling
  # and recreating applies those pins. To move to a newer Papermerge
  # release, edit the image tags there first.
  $STD docker compose -f /opt/papermerge/compose.yaml pull
  if [[ -f /etc/systemd/system/papermerge.service ]]; then
    $STD systemctl restart papermerge
  else
    $STD docker compose -f /opt/papermerge/compose.yaml up -d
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8000${CL}"
echo -e "${INFO}${YW} Sign in as admin with the generated password from /opt/papermerge/.env inside the container (mode 600):${CL}"
echo -e "${TAB}${BGN}pct exec ${CTID} -- cat /opt/papermerge/.env${CL}"
