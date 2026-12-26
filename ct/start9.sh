#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Start9Labs/start-os

APP="Start9"
var_tags="${var_tags:-server-os;self-hosting;bitcoin;dashboard}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional StartOS release override (a tag such as start-os/vX.Y.Z, or
# latest); empty resolves the newest start-os release upstream.
export var_start9_version="${var_start9_version:-}"

header_info "$APP"
variables
# Pin the slug to install/start9-install.sh; variables() derives
# NSAPP/var_install from APP.
NSAPP="start9"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/start9/start9 ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_start9_version:-}" && "${var_start9_version}" != "latest" ]]; then
    pinned="${var_start9_version}"
  fi

  msg_info "Updating ${APP}"
  # Start9Labs/start-os is a monorepo: the newest GitHub release may be a
  # router (StartWRT) release, so /usr/local/bin/start9-deploy resolves
  # the newest start-os/ release carrying an OS-image asset, records its
  # metadata under /opt/start9, and (only with START9_FETCH_IMAGE=1)
  # downloads + SHA-256-verifies the image. It never touches the running
  # service payload, so a failed resolve keeps the existing installation.
  if check_for_gh_release "start9" "Start9Labs/start-os" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if [[ ! -x /usr/local/bin/start9-deploy ]]; then
      msg_error "Start9 updater not found at /usr/local/bin/start9-deploy; reinstall the container to restore it."
      exit 1
    fi
    if ! $STD /usr/local/bin/start9-deploy "${CHECK_UPDATE_RELEASE}"; then
      msg_warn "Start9 deploy of ${CHECK_UPDATE_RELEASE} failed; keeping the existing installation and service."
    else
      msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    fi
  fi
  msg_ok "Updated ${APP}"

  msg_info "Restarting Service"
  if ! systemctl restart start9; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -xeu start9"
    exit 1
  fi
  msg_ok "Restarted Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less host:port banner on purpose (no clear-text scheme literal).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:5959${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/start9/start9.conf${CL}"
echo -e "${INFO}${YW} Official StartOS release metadata/images (when resolved): /opt/start9/release.json, /opt/start9/images/${CL}"
echo -e "${INFO}${YW} Full StartOS is a complete OS image for bare metal or a VM on the Proxmox host; this LXC runs the native Start9 service (see the frontend notes).${CL}"
