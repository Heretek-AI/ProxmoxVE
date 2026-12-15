#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://icinga.com

APP="Icinga2"
var_tags="${var_tags:-monitoring;alerting;observability}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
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

  if ! dpkg-query -W -f='${Status}' icinga2 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  $STD apt-get update
  msg_ok "Updated Package Lists"

  msg_info "Upgrading ${APP} Packages"
  # The installer adds the official Icinga apt repository
  # (packages.icinga.com, signed-by the icinga-archive-keyring) — upgrades
  # keep flowing from there. apt-get upgrade covers icinga2, icingadb,
  # icingadb-redis, icingadb-web, icingaweb2 and icingacli together, so the
  # daemon and the web UI never drift apart. Config files under
  # /etc/icinga2, /etc/icingadb and /etc/icingaweb2 (including the generated
  # credentials in /root/.icinga2-credentials) are preserved by dpkg conffile
  # handling.
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y \
    icinga2 icingadb icingadb-redis icingadb-web icingaweb2 icingacli monitoring-plugins
  DEBIAN_FRONTEND=noninteractive $STD apt-get upgrade -y
  msg_ok "Upgraded ${APP} Packages"

  msg_info "Validating Icinga2 Configuration"
  if ! icinga2 daemon -C >/dev/null 2>&1; then
    msg_error "Icinga2 configuration validation failed; check: icinga2 daemon -C"
    exit 1
  fi
  msg_ok "Validated Icinga2 Configuration"

  msg_info "Restarting Services"
  $STD systemctl restart icingadb-redis icingadb icinga2 apache2
  msg_ok "Restarted Services"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/icingaweb2${CL}"
echo -e "${INFO}${YW} Generated credentials (MariaDB, Icinga Web admin, Icinga2 API) are in /root/.icinga2-credentials (mode 600).${CL}"
echo -e "${INFO}${YW} The web UI is plain HTTP on port 80 — put it behind TLS/a reverse proxy before exposing it beyond a trusted LAN/VPN.${CL}"
