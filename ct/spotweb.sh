#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/spotweb/spotweb

APP="Spotweb"
var_tags="${var_tags:-usenet;spotnet;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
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

  if [[ ! -d /var/www/html/spotweb ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "spotweb" "spotweb/spotweb"; then
    msg_info "Stopping Apache2"
    systemctl stop apache2
    msg_ok "Stopped Apache2"

    load_php_prefs 2>/dev/null || true
    setup_mariadb

    msg_info "Backing up Spotweb configuration"
    create_backup \
      /var/www/html/spotweb/dbsettings.inc.php \
      /var/www/html/spotweb/ownsettings.php \
      /var/www/html/spotweb/reallymyownsettings.php \
      /var/www/html/spotweb/cache
    msg_ok "Backed up Spotweb configuration"

    msg_info "Updating ${APP}"
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "spotweb" "spotweb/spotweb" "tarball" "latest" "/var/www/html/spotweb"
    restore_backup
    mkdir -p /var/www/html/spotweb/cache
    chown -R www-data:www-data /var/www/html/spotweb
    msg_ok "Updated ${APP}"

    # Spotweb ships its schema upgrades as a CLI script that must be run
    # from the console (bin/upgrade-db.php refuses browser execution).
    # Only run it once the setup wizard has written dbsettings.inc.php.
    if [[ -f /var/www/html/spotweb/dbsettings.inc.php ]]; then
      msg_info "Upgrading Spotweb database"
      cd /var/www/html/spotweb || exit 1
      # bin/upgrade-db.php exits 0 on diagnostic-only failures (e.g.
      # InvalidOwnSettingsSettingException, cache-migration notices)
      # without migrating. Require its completion marker — printed only
      # after the schema, users and settings upgrades all ran — in
      # addition to a zero exit status.
      UPGRADE_LOG="$(mktemp)" || {
        msg_error "Failed to upgrade ${APP} database"
        msg_error "Apache2 is still stopped; recover with: systemctl start apache2"
        exit 1
      }
      UPGRADE_OK=1
      if ! runuser -u www-data -- php bin/upgrade-db.php >"$UPGRADE_LOG" 2>&1; then
        UPGRADE_OK=0
      elif ! grep -q "Settings update done" "$UPGRADE_LOG"; then
        UPGRADE_OK=0
      fi
      if [[ "${UPGRADE_OK}" != "1" ]]; then
        msg_error "Failed to upgrade ${APP} database"
        tail -n 20 "$UPGRADE_LOG"
        rm -f "$UPGRADE_LOG"
        msg_error "Apache2 is still stopped; recover with: systemctl start apache2"
        exit 1
      fi
      rm -f "$UPGRADE_LOG"
      msg_ok "Upgraded Spotweb database"
    fi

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

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no string literal is repeated per line. Spotweb serves plain
# HTTP via Apache on this trusted-LAN default, so the addresses are
# printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s/%s\n%s%s Finish setup in the browser wizard at %s/install.php (database, Usenet server and admin account).%s\n%s%s Database name/user/password are in /root/spotweb-db-credentials (mode 0600).%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
