#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://cypht.org

APP="Cypht"
var_tags="${var_tags:-email;webmail;imap}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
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

  if [[ ! -d /opt/cypht ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  load_php_prefs 2>/dev/null || true
  setup_mariadb

  if check_for_gh_release "cypht" "cypht-org/cypht"; then
    # Remember the installed version marker: a failed update must
    # restore it so the next update retries instead of believing the
    # new release is already deployed.
    saved_version=""
    if [[ -f "$HOME/.cypht" ]]; then
      saved_version="$(cat "$HOME/.cypht")"
    fi
    restore_version_marker() {
      if [[ -n "$saved_version" ]]; then
        echo "$saved_version" >"$HOME/.cypht"
      else
        rm -f "$HOME/.cypht"
      fi
    }

    # Preserve the live .env (database credentials, settings/attachment
    # paths). CLEAN_INSTALL wipes it along with app data, so back it up
    # before Apache stops and restore it after the deploy.
    msg_info "Backing up ${APP} Configuration"
    create_backup /opt/cypht/.env
    msg_ok "Backed up ${APP} Configuration"

    msg_info "Stopping Apache2"
    systemctl stop apache2

    # fetch_and_deploy_gh_release downloads and unpacks the release
    # before it wipes the target, so a download failure leaves the
    # intact application in place. Guard it: on failure restore the
    # backed-up configuration, restart Apache, and exit non-zero
    # instead of reporting success.
    if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release "cypht" "cypht-org/cypht" "prebuild" "latest" "/opt/cypht" "cypht.tar.gz"; then
      msg_error "Download or deployment failed - check network connectivity and GitHub release availability"
      restore_version_marker
      restore_backup
      if systemctl start apache2; then
        msg_ok "Restarted the previously installed ${APP}"
      else
        msg_error "${APP} could not be restarted - restore the container from a backup"
      fi
      exit 250
    fi
    # The fetch recorded the new version marker; hold it back until the
    # migration and config build succeed, so a failed update is retried
    # rather than reported as already up-to-date.
    new_version=""
    if [[ -f "$HOME/.cypht" ]]; then
      new_version="$(cat "$HOME/.cypht")"
    fi
    restore_version_marker
    restore_backup

    # Apply the new schema (idempotent: initializes an empty database or
    # runs pending migrations) and rebuild the production site so the
    # shipped APP_PATH matches this container. Failures abort the
    # update instead of reporting success.
    msg_info "Updating ${APP} Database and Configuration"
    cd /opt/cypht || exit 1
    $STD runuser -u www-data -- php scripts/setup_database.php || {
      msg_error "Failed to update ${APP} database - previous version marker restored for retry"
      exit 1
    }
    $STD runuser -u www-data -- php scripts/config_gen.php || {
      msg_error "Failed to rebuild ${APP} site configuration - previous version marker restored for retry"
      exit 1
    }
    if [[ -n "${new_version:-}" ]]; then
      echo "$new_version" >"$HOME/.cypht"
    fi
    msg_ok "Updated ${APP} Database and Configuration"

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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/${CL}"
echo -e "${INFO}${YW}Log in and add your IMAP/SMTP/JMAP servers under Settings > Accounts.${CL}"
echo -e "${INFO}${YW}Database credentials are in /root/cypht-db-credentials (mode 0600).${CL}"
