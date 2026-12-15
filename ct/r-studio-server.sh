#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.rstudio.com/products/rstudio/download-server/

APP="r-studio-server"
var_tags="${var_tags:-r;rstudio;ide;development}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_rstudio_version: "latest" (default) or a pinned package revision
# such as 2026.11.1-204 (see https://docs.posit.co/ide/user/download.html).
export var_rstudio_version="${var_rstudio_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/lib/rstudio-server/bin/rserver ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  if ! /usr/local/bin/rstudio-server-update "${var_rstudio_version:-latest}"; then
    msg_error "Update failed for ${APP}; check journalctl -u rstudio-server."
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8787${CL}"
echo -e "${INFO}${YW} Log in with a Linux user account on this container (create one with: adduser <name>).${CL}"
echo -e "${INFO}${YW} WARNING: port 8787 serves plain HTTP. Put it behind a TLS reverse proxy before exposing it beyond your LAN.${CL}"
