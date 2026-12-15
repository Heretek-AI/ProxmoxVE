#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sentriz/gonic

APP="Gonic"
var_tags="${var_tags:-music;subsonic}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/gonic ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "gonic" "sentriz/gonic"; then
    msg_info "Stopping Service"
    systemctl stop gonic
    msg_ok "Stopped Service"

    case "$(uname -m)" in
    x86_64 | amd64) GONIC_ARCH="amd64" ;;
    aarch64 | arm64) GONIC_ARCH="arm64" ;;
    i386 | i486 | i586 | i686) GONIC_ARCH="386" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    fetch_and_deploy_gh_release "gonic" "sentriz/gonic" "singlefile" "latest" "/usr/local/bin" "gonic-linux-${GONIC_ARCH}-v*"
    chmod +x /usr/local/bin/gonic

    msg_info "Starting Service"
    systemctl start gonic
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following address:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4747${CL}"
