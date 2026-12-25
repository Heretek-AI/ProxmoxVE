#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.drupal.org/project/drupal

APP="Drupal CMS"
var_tags="${var_tags:-cms;website;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_drupal_site_name="${var_drupal_site_name:-}"
export var_drupal_site_email="${var_drupal_site_email:-}"
export var_drupal_admin_email="${var_drupal_admin_email:-}"

header_info "$APP"
variables
NSAPP="drupal"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/drupal ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if [[ ! -x /usr/local/bin/drupal-update ]]; then
    msg_error "Drupal updater not found at /usr/local/bin/drupal-update; reinstall or restore it before updating."
    exit 1
  fi

  # drupal-update re-downloads the pinned official tarball, verifies
  # its SHA-256 before touching the live tree, preserves
  # sites/default/settings.php, files/ and the sync directory across
  # the swap, re-pins Drush from the live Composer requirements, then
  # runs drush updb + cache rebuild against MariaDB. The version
  # marker is advanced only after a verified start.
  if [[ -f /opt/drupal/vendor/bin/drush ]]; then
    $STD runuser -u www-data -- /opt/drupal/vendor/bin/drush -r /opt/drupal status 2>/dev/null || true
  fi
  $STD drupal-update
  msg_ok "Updated ${APP} successfully!"

  echo -e "${INFO}${YW} If the post-update site is down, check: journalctl -u nginx -u php8.4-fpm -n 50; /opt/drupal/vendor/bin/drush -r /opt/drupal status${CL}"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
echo -e "${INFO}${YW} Site admin login (generated password, mode 600): /root/drupal-credentials${CL}"
echo -e "${INFO}${YW} MariaDB credentials (mode 600): ~/drupal.creds — never commit either file.${CL}"
