#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/abraunegg/onedrive

APP="OneDrive"
var_tags="${var_tags:-cloud;sync;files;microsoft}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/onedrive ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Upgrades come from the OBS apt repository configured by the
  # installer (signed-by keyring in /usr/share/keyrings), NOT from the
  # Debian archive: upstream warns the distribution package is
  # outdated and unsupported. apt verifies the OBS signature.
  # Remember whether the monitor service was running so an update
  # never starts it on a container that has not been authorised yet.
  local WAS_ACTIVE="no"
  if systemctl is-active --quiet "onedrive@onedrive"; then
    WAS_ACTIVE="yes"
  fi

  msg_info "Updating ${APP} via the OBS apt repository"
  # --error-on=any: a failed OBS index fetch must be fatal, otherwise
  # apt can exit 0 with a warning and install the Debian archive package.
  $STD apt-get update --error-on=any
  $STD apt-get install -y --no-install-recommends --no-install-suggests onedrive
  msg_ok "Updated ${APP}"

  if [[ "$WAS_ACTIVE" == "yes" ]]; then
    msg_info "Restarting ${APP} Service"
    $STD systemctl restart "onedrive@onedrive"
    msg_ok "Restarted ${APP} Service"
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} No web interface or port: this is a sync client. Microsoft authorisation is interactive and has deliberately NOT been done yet, so the onedrive@onedrive service was installed but neither enabled nor started.${CL}"
echo -e "${INFO}${YW} Authorise it once, as the onedrive user (tokens land in /home/onedrive/.config/onedrive):${CL}"
echo -e "${TAB}${GATEWAY}pct exec <CTID> -- su - onedrive${CL}"
echo -e "${TAB}${GATEWAY}onedrive${CL}"
echo -e "${INFO}${YW} Open the URL the client prints, sign in to Microsoft, then copy the full redirect URI from the browser address bar and paste it back into the terminal.${CL}"
echo -e "${INFO}${YW} When authorisation finishes, leave the onedrive shell (exit), then start ongoing sync from the Proxmox host - systemctl there runs as root, whereas inside the onedrive shell it would need administrator authentication:${CL}"
echo -e "${TAB}${GATEWAY}pct exec <CTID> -- systemctl enable --now onedrive@onedrive${CL}"
echo -e "${INFO}${YW} Synced files live in /home/onedrive/OneDrive. Protect the onedrive account's config directory: it holds the authorisation tokens for the Microsoft account.${CL}"
