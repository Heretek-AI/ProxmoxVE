#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/k4yt3x/video2x

APP="Video2X"
var_tags="${var_tags:-ai;media;video}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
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

  if [[ ! -x /usr/local/bin/video2x ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Stopping ${APP} Service"
  systemctl stop video2x 2>/dev/null || true
  msg_ok "Stopped ${APP} Service"

  msg_info "Updating ${APP}"
  # The installer script is kept in sync from upstream releases under
  # /opt/video2x/ (appImage + checksum marker written by the installer).
  # Re-running it performs the pinned-version install and re-seeds the
  # config-driven service unit; /etc/video2x/video2x.env is preserved.
  if [[ -x /opt/video2x/video2x-install.sh ]]; then
    if ! bash /opt/video2x/video2x-install.sh; then
      msg_error "Video2X update failed; check the installer output above"
      exit 1
    fi
  else
    msg_error "Installer copy not found at /opt/video2x/video2x-install.sh; re-run the container installer"
    exit 1
  fi
  msg_ok "Updated ${APP}"

  systemctl start video2x 2>/dev/null || true
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Video2X is a command-line upscaler with no web interface. Edit /etc/video2x/video2x.env (input/output paths, scale, model) and run: systemctl start video2x${CL}"
echo -e "${INFO}${YW} Videos are read from and written to /srv/video2x/:${CL}"
echo -e "${TAB}${BGN}/srv/video2x/input /srv/video2x/output${CL}"
echo -e "${INFO}${YW} GPU acceleration needs a Vulkan-capable device passed into this container (see the JSON notes). Without one, jobs run on the CPU fallback backend and are much slower.${CL}"
