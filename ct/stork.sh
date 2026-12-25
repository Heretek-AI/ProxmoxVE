#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.isc.org/isc-projects/stork

APP="ISC Stork"
var_tags="${var_tags:-monitoring;dhcp;dns;kea;isc}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP and the latest ISC apt package, and an empty
# var_stork_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin.
export var_stork_hostname="${var_stork_hostname:-}"
export var_stork_version="${var_stork_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/stork-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="stork"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' isc-stork-server 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  if [[ -n "${var_stork_version:-}" && "${var_stork_version}" != "latest" ]]; then
    # Pinned exact apt version (see install/stork-install.sh: the
    # operator sets var_stork_version to the full Debian version
    # string, e.g. 2.6.1.261127154300). Refuse anything else rather
    # than silently upgrading past the pin.
    if ! [[ "${var_stork_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Invalid ${APP} version '${var_stork_version}' (expect empty, 'latest' or X.Y.Z.<build>)"
      exit 1
    fi
    if ! apt-get install -y "isc-stork-server=${var_stork_version}"; then
      msg_error "${APP} update to ${var_stork_version} failed; that exact version may no longer be in the ISC Stork repository. Clear var_stork_version to follow latest, or check: journalctl -u isc-stork-server"
      exit 1
    fi
  else
    apt_update_safe
    if ! apt-get install -y isc-stork-server; then
      msg_error "${APP} update failed; check: journalctl -u isc-stork-server"
    fi
  fi
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  if ! systemctl restart isc-stork-server; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -u isc-stork-server"
    exit 1
  fi
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
stork_url_host="${var_stork_hostname:-${IP}}"
if [[ "${stork_url_host}" == *:* && "${stork_url_host}" != \[*\] ]]; then
  stork_url_host="[${stork_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}http://${stork_url_host}:8080${CL}"
echo -e "${INFO}${YW} First sign-in: username admin / password admin (upstream default). Change it immediately.${CL}"
echo -e "${INFO}${YW} Config: /etc/stork/server.env (database password inside, mode 0600).${CL}"
