#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://simplex.chat/docs/xftp-server.html

APP="SimpleX XFTP server"
var_tags="${var_tags:-messaging;privacy;simplex}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/simplex-xftp-server-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="simplex-xftp-server"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/simplexmq/xftp-server || ! -x /usr/local/bin/simplex-xftp-server-deploy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Optional pin: set var_simplex_xftp_server_version (e.g. 7.2.0 or v7.2.0)
  # to update to a specific upstream release instead of the newest one.
  local pinned=""
  if [[ -n "${var_simplex_xftp_server_version:-}" && "${var_simplex_xftp_server_version}" != "latest" ]]; then
    pinned="v${var_simplex_xftp_server_version#v}"
  fi

  if check_for_gh_release "simplex-xftp-server" "simplex-chat/simplexmq" "${pinned}"; then
    # The deployer downloads and verifies the new binary (ELF + reported
    # version sanity check) before touching the installed one, stops the
    # service only for the atomic swap, and restarts the service with the
    # previous binary if any step fails.
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/simplex-xftp-server-deploy "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u xftp-server -n 50"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} XFTP server address (from journal -u xftp-server):${CL}"
echo -e "${TAB}${GATEWAY}xftp://<fingerprint>@<fqdn>:443${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/opt/simplex-xftp${CL}"
echo -e "${INFO}${YW} Uploaded (encrypted) files are stored in: /srv/xftp${CL}"
