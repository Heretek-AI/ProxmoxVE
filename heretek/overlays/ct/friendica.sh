#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://friendi.ca/

APP="Friendica"
var_tags="${var_tags:-social;fediverse;activitypub}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_friendica_version="${var_friendica_version:-}"
export var_friendica_url="${var_friendica_url:-}"
export var_friendica_admin_email="${var_friendica_admin_email:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/friendica/index.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if [[ ! -x /usr/local/bin/friendica-update ]]; then
    msg_error "Friendica updater not found at /usr/local/bin/friendica-update; reinstall or restore it before updating."
    exit 1
  fi

  # friendica-update resolves the requested release (pinned version or
  # latest), downloads the official full + addons tarballs from
  # files.friendi.ca, verifies their SHA-256 sums, preserves
  # config/local.config.php (and storage/, if present) across the swap,
  # and runs `bin/console.php postupdate` against MariaDB afterwards.
  $STD /usr/local/bin/friendica-update "${var_friendica_version:-latest}"
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
echo -e "${INFO}${YW} Register the first account in the browser — it becomes the site admin — then close registration in the Admin panel (Site settings).${CL}"
echo -e "${INFO}${YW} For federation, put an HTTPS reverse proxy on a public hostname in front of this container and set var_friendica_url to that URL (see the website notes).${CL}"
