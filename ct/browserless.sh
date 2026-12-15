#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/browserless/browserless

APP="Browserless"
var_tags="${var_tags:-browser;automation;headless;docker}"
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
# var_browserless_version defaults empty on purpose: the install script
# supplies the pinned release default, and an empty value inside the
# container means "latest" to update_script — a pinned default here would
# be re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export var_browserless_version="${var_browserless_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/browserless/compose.yaml || ! -x /usr/local/bin/browserless-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # browserless-update resolves the newest upstream release (or the pinned
  # var_browserless_version when the operator sets one), changes only the
  # image reference in /opt/browserless/compose.yaml, then pulls and
  # restarts the service. /opt/browserless/.env (which holds the generated
  # TOKEN) is never rewritten.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/browserless-update "${var_browserless_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u browserless and docker compose -f /opt/browserless/compose.yaml logs."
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} API token (inside the container, mode 600):${CL}"
echo -e "${TAB}cat /opt/browserless/.env${CL}"
echo -e "${INFO}${YW} Health check: http://${IP}:3000/pressure?token=<TOKEN>${CL}"
