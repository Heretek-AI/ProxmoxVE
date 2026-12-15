#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://kopia.io/ | Github: https://github.com/kopia/kopia

APP="Kopia"
var_tags="${var_tags:-backup}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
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

  if [[ ! -x /opt/kopia/kopia ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "kopia" "kopia/kopia"; then
    local was_active=0
    if systemctl is-active --quiet kopia; then
      was_active=1
    fi

    msg_info "Stopping Service"
    systemctl stop kopia 2>/dev/null || true
    msg_ok "Stopped Service"

    fetch_and_deploy_gh_release "kopia" "kopia/kopia" "prebuild" "latest" "/opt/kopia" "kopia-*-linux-$(arch_resolve x64 arm64).tar.gz"
    chmod +x /opt/kopia/kopia

    if [[ "$was_active" == "1" ]]; then
      msg_info "Starting Service"
      systemctl start kopia
      msg_ok "Started Service"
    fi
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} The kopia server service is installed but disabled until a repository is configured:${CL}"
echo -e "${TAB}${YW}1. su - kopia -c 'kopia repository create filesystem --path /srv/kopia/repository'${CL}"
echo -e "${TAB}${YW}2. Set KOPIA_SERVER_PASSWORD in /etc/kopia/kopia.env${CL}"
echo -e "${TAB}${YW}3. systemctl enable --now kopia${CL}"
echo -e "${INFO}${YW} Access it using the following URL (once enabled):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:51515${CL}"
