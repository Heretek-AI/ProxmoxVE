#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.fossbilling.org

APP="FOSSBilling"
var_tags="${var_tags:-billing;hosting;invoice}"
var_cpu="${var_cpu:-2}"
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

  if [[ ! -d /opt/fossbilling ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  setup_mariadb

  PHP_VERSION="8.4" PHP_APACHE="YES" setup_php

  if check_for_gh_release "fossbilling" "FossBilling/FossBilling"; then
    BACKUP_DIR="/opt/fossbilling_backup"

    # Preserve operator-installed themes and extensions: FOSSBilling keeps
    # themes under themes/<name> and extensions under modules/<name>, and
    # neither shipped tree is in the backup below. CLEAN_INSTALL_KEEP
    # moves those directories aside for the wipe and restores them, after
    # which the release overlay supplies the shipped themes/modules; if
    # either tree is absent the keep entry is simply skipped.
    msg_info "Backing up ${APP}"
    create_backup /opt/fossbilling/config.php \
      /opt/fossbilling/data

    msg_info "Stopping Apache2"
    systemctl stop apache2
    msg_ok "Stopped Apache2"

    # Authoritative snapshot after writes stop: an upload completing
    # between the preliminary copy above and the stop is committed to
    # the database but absent from that copy, and restore_backup would
    # replace data/ with the earlier tree, deleting the accepted file.
    # create_backup is idempotent per manifest path and cp -a into an
    # existing destination directory nests instead of replacing, so
    # clear the whole backup store before re-copying.
    rm -rf "$BACKUP_DIR"
    msg_info "Backing up ${APP} (final, uploads stopped)"
    create_backup /opt/fossbilling/config.php \
      /opt/fossbilling/data

    # fetch_and_deploy_gh_release downloads and unpacks the release before
    # it wipes the target, so a download failure leaves the intact
    # application in place. Guard it: on failure restore the backup,
    # restart Apache, and exit non-zero instead of reporting success.
    if ! CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP="themes modules" fetch_and_deploy_gh_release "fossbilling" "FossBilling/FossBilling" "prebuild" "latest" "/opt/fossbilling" "FOSSBilling-*.zip"; then
      msg_error "Download or deployment failed - check network connectivity and GitHub release availability"
      restore_backup
      if systemctl start apache2; then
        msg_ok "Restarted the previously installed ${APP}"
      else
        msg_error "${APP} could not be restarted - reinstall it or restore the container from a backup"
      fi
      exit 250
    fi
    restore_backup

    msg_info "Setting up Permissions"
    chown -R www-data:www-data /opt/fossbilling/data
    chown www-data:www-data /opt/fossbilling
    # Huraga writes at runtime: theme save requires assets/ writable and
    # settings regeneration dumps into config/ (Symfony dumpFile needs
    # write access to the containing directory). After a clean deploy
    # both directories are root-owned again, so grant www-data ownership
    # of just those runtime directories (application code stays
    # root-owned), and of settings_data.json itself when it already
    # exists. The web installer copies
    # themes/huraga/config/settings_data.json.example to
    # settings_data.json only if it is missing; create it with
    # www-data ownership when it is.
    if [[ -d /opt/fossbilling/themes/huraga/assets ]]; then
      chown www-data:www-data /opt/fossbilling/themes/huraga/assets
    fi
    if [[ -d /opt/fossbilling/themes/huraga/config ]]; then
      chown www-data:www-data /opt/fossbilling/themes/huraga/config
      if [[ -e /opt/fossbilling/themes/huraga/config/settings_data.json ]]; then
        chown www-data:www-data /opt/fossbilling/themes/huraga/config/settings_data.json
      fi
    fi
    if [[ -f /opt/fossbilling/themes/huraga/config/settings_data.json.example &&
      ! -e /opt/fossbilling/themes/huraga/config/settings_data.json ]]; then
      install -o www-data -g www-data -m 0644 \
        /opt/fossbilling/themes/huraga/config/settings_data.json.example \
        /opt/fossbilling/themes/huraga/config/settings_data.json
    fi
    msg_ok "Setup Permissions"

    msg_info "Starting Apache2"
    systemctl start apache2
    msg_ok "Started Apache2"

    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Complete the web installer in your browser (database credentials are in ~/fossbilling_db.creds inside the container):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}/install/install.php${CL}"
