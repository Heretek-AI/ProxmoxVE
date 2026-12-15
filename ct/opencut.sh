#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCut-app/opencut-classic

APP="OpenCut"
var_tags="${var_tags:-video;editor;media}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_opencut_site_url optionally pins the public site URL, e.g. an
# https:// URL behind a TLS reverse proxy (secure context required
# for browser OPFS media import); empty defaults to the scheme-less
# plain-HTTP LAN address <ip>:3100.
export var_opencut_site_url="${var_opencut_site_url:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/opencut/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/opencut/opencut-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u opencut."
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
if [[ -n "${var_opencut_site_url:-}" ]]; then
  echo -e "${INFO}${YW} Access it using the following URL:${CL}"
  echo -e "${TAB}${GATEWAY}${var_opencut_site_url}${CL}"
  # Same parsed-hostname secure-context check as the installer: exact
  # localhost/127.0.0.1 over http (or any https host) is exempt;
  # prefix lookalikes such as localhost.example.com are not.
  _opencut_scheme="${var_opencut_site_url%%://*}"
  _opencut_authority="${var_opencut_site_url#*://}"
  _opencut_authority="${_opencut_authority%%/*}"
  _opencut_authority="${_opencut_authority##*@}"
  _opencut_host="${_opencut_authority%%:*}"
  case "${_opencut_scheme}:${_opencut_host}" in
  https:?* | http:localhost | http:127.0.0.1) ;;
  *) echo -e "${INFO}${YW} Warning: ${var_opencut_site_url} is not a secure context - media import (browser OPFS storage) will fail there. Serve OpenCut via HTTPS or access it via http://localhost:3100.${CL}" ;;
  esac
  unset _opencut_scheme _opencut_authority _opencut_host
else
  echo -e "${INFO}${YW} Access it using the following URL:${CL}"
  echo -e "${TAB}${GATEWAY}${IP}:3100${CL}"
  echo -e "${INFO}${YW} Media import needs a secure context (https:// or http://localhost:3100) - at this plain-HTTP IP address the editor loads but imports fail. See the OpenCut notes for var_opencut_site_url=${CL}"
fi
