#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://easyappointments.org | Github: https://github.com/alextselegidis/easyappointments

APP="Easy!Appointments"
var_tags="${var_tags:-scheduling;appointments;calendar}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/easyappointments-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="easyappointments"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/easyappointments/config.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "easyappointments" "alextselegidis/easyappointments"; then
    msg_info "Stopping Service"
    systemctl stop apache2
    msg_ok "Stopped Service"

    create_backup /opt/easyappointments/config.php

    msg_info "Updating ${APP}"
    fetch_and_deploy_gh_release "easyappointments" "alextselegidis/easyappointments" "prebuild" "latest" "/opt/easyappointments" "easyappointments-*.zip"
    msg_ok "Updated ${APP} Files"

    restore_backup

    # Re-apply the install-time permissions: the release overlay must not
    # widen config.php (it holds the database password) or leave the
    # storage tree unwritable for www-data.
    msg_info "Setting Folder and File Permissions"
    mkdir -p /opt/easyappointments/storage/{backups,cache,logs,sessions,uploads}
    chown -R www-data:www-data /opt/easyappointments/storage
    chown root:www-data /opt/easyappointments/config.php
    chmod 0640 /opt/easyappointments/config.php
    msg_ok "Configured Folder and File Permissions"

    # Upstream update guide: replace files (keeping config.php), then run
    # the database migrations. Skip the migrate step until the browser
    # setup wizard has created the users table -- migrating a fresh
    # database here would mark the app installed with no admin account.
    ea_db_name="$(sed -n "s/.*const DB_NAME = '\([^']*\)'.*/\1/p" /opt/easyappointments/config.php | head -n 1)"
    if [[ -z "$ea_db_name" ]]; then
      msg_error "Could not read the database name from config.php; not reporting a successful update."
      systemctl start apache2
      exit 1
    fi
    # Distinguish a failed probe (database unreachable/misconfigured) from
    # a successful probe that found no users table: the former must fail
    # the update loudly instead of being reported as "wizard not finished"
    # with the new files already deployed and unmigrated.
    ea_probe_output=""
    ea_probe_rc=0
    ea_probe_output="$(mariadb -N -B -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='${ea_db_name}' AND TABLE_NAME='users';" 2>/dev/null)" || ea_probe_rc=$?
    if [[ "${ea_probe_rc}" -ne 0 ]]; then
      msg_error "Database probe failed for '${ea_db_name}' (mariadb exit ${ea_probe_rc}); migrations were NOT run. Fix the database connection and re-run the update."
      systemctl start apache2
      exit 1
    fi
    if [[ "${ea_probe_output}" == "1" ]]; then
      msg_info "Running ${APP} Database Migrations"
      if ! $STD bash -c 'cd /opt/easyappointments && php index.php console migrate'; then
        msg_error "Database migrations failed; not reporting a successful update. Fix the error and re-run the update."
        systemctl start apache2
        exit 1
      fi
      msg_ok "Ran ${APP} Database Migrations"
    else
      msg_custom "⚠️" "${YW}" "Setup wizard not completed yet; finish it in the browser (it runs the migrations and creates the admin account): http://${LOCAL_IP}/"
    fi

    msg_info "Starting Service"
    systemctl start apache2
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Open the setup wizard to create the admin account:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/${CL}"
