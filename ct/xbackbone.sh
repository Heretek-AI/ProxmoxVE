#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SergiX44/XBackBone | Docs: https://sergix44.github.io/XBackBone/

APP="XBackBone"
var_tags="${var_tags:-files;sharing;sharex}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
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

  if [[ ! -d /opt/xbackbone ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "xbackbone" "SergiX44/XBackBone"; then
    msg_info "Stopping Services"
    systemctl stop nginx php8.4-fpm
    msg_ok "Stopped Services"

    # Isolate this attempt's backup transaction: the core backup helpers
    # retain their manifest after a failure and skip paths already recorded
    # there, so reusing the default store would restore a previous attempt's
    # snapshot over uploads accepted since. A unique per-attempt store
    # snapshots the current data; a failed attempt's store is retained for
    # explicit manual recovery and never reused automatically.
    local update_backup_dir="/opt/xbackbone.update-backup-$(date +%Y%m%d%H%M%S)-$$"
    if compgen -G "/opt/xbackbone.update-backup-*" >/dev/null || [[ -d /opt/xbackbone.backup ]]; then
      msg_warn "Previous failed-attempt backup snapshot(s) retained for manual recovery (/opt/xbackbone.update-backup-*, /opt/xbackbone.backup); this attempt uses an isolated backup"
    fi

    msg_info "Creating Backup"
    BACKUP_DIR="${update_backup_dir}" create_backup \
      /opt/xbackbone/config.php \
      /opt/xbackbone/resources/database \
      /opt/xbackbone/storage
    msg_ok "Backup Created"

    msg_info "Updating XBackBone"
    # Run the deploy in a background subshell and collect its status with
    # wait: the fetch itself stays out of an ||/if conditional context (which
    # would disable errexit inside it), the subshell drops the inherited ERR
    # trap so a deploy failure cannot exit before services are restarted,
    # and catch_errors remains the sole owner of the parent shell's traps.
    local fetch_status=0
    (
      trap - ERR
      set -e
      fetch_and_deploy_gh_release "xbackbone" "SergiX44/XBackBone" "prebuild" "latest" "/opt/xbackbone" "release-*.zip"
    ) &
    local fetch_pid=$!
    wait "${fetch_pid}" || fetch_status=$?
    if ((fetch_status != 0)); then
      msg_error "XBackBone update failed (exit code ${fetch_status}); restarting services. Backup snapshot retained at ${update_backup_dir} for manual recovery."
      systemctl start nginx php8.4-fpm
      exit "${fetch_status}"
    fi
    # The deploy ran in a background subshell, so it could not set
    # _CS_DEPLOYED in this parent shell. Propagate it now (success
    # path only): core's exit handler removes ~/.xbackbone.pending
    # only when the exiting shell has the flag, and without this the
    # marker survives a successful update, forcing every later update
    # to redeploy the release (stopping services) even when the stored
    # version already matches.
    _CS_DEPLOYED=1
    BACKUP_DIR="${update_backup_dir}" restore_backup
    msg_ok "Updated XBackBone"

    msg_info "Migrating Database"
    $STD php /opt/xbackbone/bin/migrate
    $STD php /opt/xbackbone/bin/clean
    msg_ok "Migrated Database"

    msg_info "Starting Services"
    chown -R www-data:www-data /opt/xbackbone
    chmod -R ug+rwX /opt/xbackbone/resources/database \
      /opt/xbackbone/resources/cache \
      /opt/xbackbone/resources/sessions \
      /opt/xbackbone/storage \
      /opt/xbackbone/logs
    systemctl start nginx php8.4-fpm
    msg_ok "Started Services"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
