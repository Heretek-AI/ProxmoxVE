#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gravitl/netmaker

APP="Netmaker"
var_tags="${var_tags:-network;vpn;wireguard}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Honest unprivileged default: this installs the Netmaker control plane
# (REST API on 8081 + local Mosquitto broker), which needs no host TUN
# device or kernel WireGuard interface. Enrolling THIS container as a
# mesh node/gateway (netclient) is a separate, privileged step the
# operator opts into - see frontend/public/json/netmaker.json notes.
var_unprivileged="${var_unprivileged:-1}"
# Hostname/IP clients use to reach this server (SERVER_HOST). Preset it
# for unattended runs; the installer prompts on a terminal when unset
# and otherwise falls back to the container's primary IP.
var_server_host="${var_server_host:-}"
export var_server_host="${var_server_host:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/netmaker/netmaker || ! -f /etc/netmaker/netmaker.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # /usr/local/bin/netmaker-update (installed by the install script)
  # fetches the latest release, verifies it against the release
  # checksums, backs up data + binary, swaps, restarts, and rolls
  # back if the API does not become healthy.
  msg_info "Updating ${APP}"
  if [[ -x /usr/local/bin/netmaker-update ]]; then
    if /usr/local/bin/netmaker-update; then
      msg_ok "Updated ${APP} successfully!"
    else
      msg_error "Update failed; check whether the previous version was restored or the healthy replacement remains installed (a late backup-cleanup failure does not roll back). Check: journalctl -u netmaker -u mosquitto; /opt/netmaker/netmaker.pre-update and data.pre-update if present"
      exit 1
    fi
  else
    msg_error "Updater not found at /usr/local/bin/netmaker-update"
    exit 1
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} API (plain HTTP - trusted network / reverse proxy only):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8081${CL}"
echo -e "${INFO}${YW} Config: /etc/netmaker/netmaker.env  Data: /opt/netmaker/data${CL}"
echo -e "${INFO}${YW} Public deployments need TLS for api/broker/dashboard subdomains - see frontend notes.${CL}"
echo -e "${INFO}${YW} Netclient enrollment needs a certificate-valid HTTPS endpoint (also on a LAN) - a bare-IP plain-HTTP install cannot enroll clients until a TLS proxy is configured; see frontend notes.${CL}"
