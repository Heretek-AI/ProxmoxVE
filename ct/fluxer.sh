#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/fluxerapp/fluxer

APP="Fluxer"
var_tags="${var_tags:-chat;messaging;voip;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# same requirement upstream documents for its Docker-on-Proxmox route.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script supplies the pinned
# release default, and an empty var_fluxer_version inside the container
# means "latest" to update_script — a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and updates
# would never move past the pin.
export var_fluxer_domain="${var_fluxer_domain:-}"
export var_fluxer_version="${var_fluxer_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/fluxer/compose.yaml || ! -x /usr/local/bin/fluxer-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # fluxer-update resolves the newest fluxer-release (or the pinned
  # var_fluxer_version when the operator sets one), changes only the image
  # tag in /opt/fluxer/compose.yaml — the step upstream's upgrade docs
  # prescribe — then pulls and restarts the service. /opt/fluxer/fluxer.env
  # (FLUXER_DOMAIN and any operator secrets) is never rewritten.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/fluxer-update "${var_fluxer_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u fluxer and docker compose -f /opt/fluxer/compose.yaml logs."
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
# Bare IPv6 is a valid FLUXER_DOMAIN, but a URL host must bracket it.
fluxer_url_host="${var_fluxer_domain:-${IP}}"
if [[ "${fluxer_url_host}" == *:* && "${fluxer_url_host}" != \[*\] ]]; then
  fluxer_url_host="[${fluxer_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}https://${fluxer_url_host}${CL}"
echo -e "${INFO}${YW} First-launch setup token (inside the container):${CL}"
echo -e "${TAB}cat /root/fluxer.creds${CL}"
echo -e "${INFO}${YW} Voice and video also need 7881/tcp and 7882/udp reachable.${CL}"
