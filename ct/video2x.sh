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

# Only exported variables reach the install script through lxc-attach.
EMPTY=""
export var_video2x_version="${var_video2x_version:-${EMPTY}}"

header_info "$APP"
variables
# Guarantee the slug matches install/video2x-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="video2x"
var_install="${NSAPP}-install"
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

  local pinned="${EMPTY}"
  if [[ -n "${var_video2x_version:-}" && "${var_video2x_version}" != "latest" ]]; then
    pinned="${var_video2x_version#v}"
  fi

  # video2x-update is written by the installer as a standalone file
  # (install scripts are fed on stdin, so no installer copy exists in
  # the guest to re-run). Default behaviour keeps the installer pin
  # 6.4.0; an explicit var_video2x_version or a newer upstream release
  # is verified against the pin file by the updater before any swap.
  if check_for_gh_release "video2x" "k4yt3x/video2x" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/video2x-update "${CHECK_UPDATE_RELEASE}" </dev/null; then
      msg_error "${APP} update failed; previous version restored where safe (check: journalctl -u video2x -n 50)"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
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
