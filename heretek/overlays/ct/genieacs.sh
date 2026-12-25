#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/genieacs/genieacs

APP="GenieACS"
var_tags="${var_tags:-network;tr069;acs}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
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

  if [[ ! -f /opt/genieacs/package.json ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/genieacs-update ]]; then
    msg_error "GenieACS updater not found at /usr/local/bin/genieacs-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # genieacs-update resolves the latest genieacs/genieacs release, verifies
  # the tarball SHA-256 against the release asset digest, installs into a
  # staging tree and swaps it into /opt/genieacs. genieacs.env (including
  # the UI JWT secret), ext/ and config/ are preserved across the swap.
  $STD /usr/local/bin/genieacs-update latest
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access the web UI using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} CWMP (TR-069) endpoint for CPE devices: http://${IP}:7547 — configure this ACS URL in your devices.${CL}"
echo -e "${INFO}${YW} Ports: 7547 CWMP, 7557 NBI (REST API), 7567 FS (file server), 3000 UI. MongoDB and Node.js updates are not part of this updater — manage them with apt.${CL}"
echo -e "${INFO}${YW} The UI serves plain HTTP and its first run opens a database initialization wizard to create the admin user — keep port 3000 on a trusted LAN/VPN and enable TLS before any wider exposure.${CL}"
