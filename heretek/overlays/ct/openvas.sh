#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://greenbone.github.io/docs/latest/22.4/kali/index.html

APP="OpenVAS"
var_tags="${var_tags:-security;scanner;vulnerability;gvm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-kali}"
var_version="${var_version:-current}"
# Privileged by default: the OpenVAS scanner uses raw sockets and
# promiscuous-mode packet capture (e.g. alive detection), which an
# unprivileged LXC cannot provide reliably.
var_unprivileged="${var_unprivileged:-0}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg -s gvm >/dev/null 2>&1 && ! command -v gvm-setup >/dev/null 2>&1; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP} Packages"
  $STD apt-get update
  $STD apt-get upgrade -y
  msg_ok "Updated ${APP} Packages"

  msg_info "Synchronizing Vulnerability Feeds"
  if command -v greenbone-feed-sync >/dev/null 2>&1; then
    $STD greenbone-feed-sync
    msg_ok "Synchronized Vulnerability Feeds"
  else
    msg_warn "greenbone-feed-sync not found; skipping feed synchronization"
  fi

  msg_info "Restarting ${APP} Services"
  systemctl restart gvmd gsad ospd-openvas 2>/dev/null || true
  msg_ok "Restarted ${APP} Services"
  msg_ok "Updated successfully!"
  exit
}

# Template selection is delegated to build_container: it resolves and
# downloads the template it actually uses (with the linuxcontainers.org
# fallback for unsupported catalogs), so pre-downloading a Kali archive
# here would only retain an unused copy on a fresh cache.
start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:9392${CL}"
echo -e "${INFO}${YW} The generated admin password is in /opt/openvas/credentials.txt inside the container.${CL}"
