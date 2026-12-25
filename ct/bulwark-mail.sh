#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://bulwarkmail.org/

APP="Bulwark Mail"
var_tags="${var_tags:-email;webmail;jmap}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-5}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_bulwark_mail_version="${var_bulwark_mail_version:-}"
export var_bulwark_mail_jmap_server_url="${var_bulwark_mail_jmap_server_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/bulwark-mail-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="bulwark-mail"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/bulwark-mail/index.html ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_bulwark_mail_version:-}" && "${var_bulwark_mail_version}" != "latest" ]]; then
    pinned="${var_bulwark_mail_version#v}"
  fi

  if check_for_gh_release "bulwark-mail" "bulwarkmail/webmail" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # bulwark-mail-update downloads and verifies the release zip before
    # swapping the webroot, and restarts nginx on failure; it preserves
    # /opt/bulwark-mail/config.json (and policy.json) across the update.
    $STD /usr/local/bin/bulwark-mail-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
echo -e "${INFO}${YW} Point it at your Stalwart server in /opt/bulwark-mail/config.json (jmapServerUrl), or enter it on the login page.${CL}"
