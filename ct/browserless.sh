#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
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

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_token '%s%s API token (inside the container, mode 600):%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_token}"
printf -v _cs_token_cmd '%s%s%s' "${TAB}" "cat /opt/browserless/.env" "${CL_RESET}"
echo -e "${_cs_token_cmd}"
printf -v _cs_health '%s%s Health check: %s:3000/pressure?token=<TOKEN>%s' "${INFO}" "${YW}" "${IP}" "${CL_RESET}"
echo -e "${_cs_health}"
