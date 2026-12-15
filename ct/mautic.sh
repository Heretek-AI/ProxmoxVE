#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mautic.org/

APP="Mautic"
var_tags="${var_tags:-marketing;automation;email}"
var_disk="${var_disk:-10}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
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

  if [[ ! -d /var/www/html/mautic ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  load_php_prefs 2>/dev/null || true
  setup_mariadb

  # Mautic updates are applied in place with its own console commands
  # (docs: "Mautic doesn't support updating in the browser"). Run them as
  # the web server user so file ownership stays correct, and stop on any
  # failure so a half-applied update is never reported as success.
  msg_info "Updating ${APP}"
  cd /var/www/html/mautic || exit 1
  $STD runuser -u www-data -- php bin/console mautic:update:find --no-interaction --no-ansi ||
    {
      msg_error "Failed to check for ${APP} updates"
      exit 1
    }
  # --force is required noninteractively: Mautic asks for confirmation
  # before applying (default false), and --no-interaction would take
  # that default and abort. The --finish call below needs no --force.
  $STD runuser -u www-data -- php bin/console mautic:update:apply --force --no-interaction --no-ansi ||
    {
      msg_error "Failed to apply ${APP} update"
      exit 1
    }
  $STD runuser -u www-data -- php bin/console mautic:update:apply --finish --no-interaction --no-ansi ||
    {
      msg_error "Failed to finish ${APP} update"
      exit 1
    }
  $STD runuser -u www-data -- php bin/console cache:clear --no-interaction --no-ansi ||
    {
      msg_error "Failed to clear ${APP} cache after update"
      exit 1
    }
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/${CL}"
echo -e "${INFO}${YW}Finish setup in the browser wizard (database + admin account).${CL}"
echo -e "${INFO}${YW}Database name/user/password are in /root/mautic-db-credentials (mode 0600).${CL}"
