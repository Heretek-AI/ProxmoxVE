#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bayang/jelu

APP="Jelu"
var_tags="${var_tags:-media;books;reading}"
var_cpu="${var_cpu:-1}"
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

  if [[ ! -f /opt/jelu/jelu.jar ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/jelu-update ]]; then
    msg_error "Jelu updater not found at /usr/local/bin/jelu-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # jelu-update resolves the latest bayang/jelu release, verifies the
  # jelu-<version>.jar SHA-256 against the release asset digest, swaps it
  # into /opt/jelu/jelu.jar and restarts the service. The env file and the
  # data under /var/lib/jelu (SQLite database, images, imports) are not
  # touched by the swap.
  $STD /usr/local/bin/jelu-update latest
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:11111${CL}"
echo -e "${INFO}${YW} First run opens a setup wizard where you create the first user — there are no default credentials.${CL}"
echo -e "${INFO}${YW} The automatic metadata search via calibre's fetch-ebook-metadata is not bundled in this installer; manual import and the other metadata providers work without it.${CL}"
