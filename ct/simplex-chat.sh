#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/simplex-chat/simplex-chat

APP="SimpleX Chat"

# Pinned updater values. update_script passes these to the in-container
# helper, so a pin bump here takes effect on existing containers without
# reinstalling; keep in sync with install/simplex-chat-install.sh.
SIMPLEX_CHAT_VERSION="v7.1.7"
SIMPLEX_CHAT_SHA256_X86_64="febcf69f281a0a239873084341c61259c775430521c9df998d7aff9e36ea13e9"
SIMPLEX_CHAT_SHA256_AARCH64="7970c8db0b5d5ad4a304e79ef04957f17feb229c2b769fd5480b40b06afdd54f"
var_tags="${var_tags:-messenger;privacy;simplex;terminal}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-5}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/simplex-chat-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="simplex-chat"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/simplex-chat ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  if ! /usr/local/bin/simplex-chat-update "${SIMPLEX_CHAT_VERSION}" "${SIMPLEX_CHAT_SHA256_X86_64}" "${SIMPLEX_CHAT_SHA256_AARCH64}"; then
    msg_error "Update failed for ${APP}."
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
echo -e "${INFO}${YW} This is the terminal (CLI) client - there is no web interface, service or port. Connect over SSH and run:${CL}"
echo -e "${TAB}${GATEWAY}simplex-chat${CL}"
echo -e "${INFO}${YW} The first run creates your profile and databases under ~/.simplex (for root: /root/.simplex). The default databases are not encrypted at rest. --key sets the key only for new databases; it does not encrypt existing plaintext databases - use the in-app database encryption procedure for those.${CL}"
echo -e "${INFO}${YW} To pre-create a profile unattended, reinstall with var_simplex_display_name set (see the script notes).${CL}"
echo -e "${INFO}${YW} The SimpleX desktop GUI is not included: this package is the CLI client (per its control Description). For the GUI use a desktop X/Wayland session with display passthrough - a headless LXC has no display to show it on.${CL}"
echo -e "${INFO}${YW} Different from the self-hosted SMP/XFTP servers (ct/simplex-xftp.sh from simplex-chat/simplexmq): this container is an end-user client talking to the SimpleX network.${CL}"
echo -e "${INFO}${YW} Back up ~/.simplex - it holds your profile identity and chat databases (protect the backup; --key sets the key only for new databases, use the in-app procedure for existing plaintext ones).${CL}"
