#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/teamhanko/hanko

APP="Hanko"
var_tags="${var_tags:-auth;passkey;identity}"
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

  if [[ ! -x /opt/hanko/hanko || ! -f /opt/hanko/config/config.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "hanko" "teamhanko/hanko" "" "" "backend/"; then
    local backup_store="${BACKUP_DIR:-/opt/hanko.backup}"

    # A backup store retained by an interrupted run whose deployment never
    # removed the live config (e.g. the download failed) is stale: drop it
    # so create_backup snapshots the current config instead of restore_backup
    # later overwriting edits made since the failure with pre-failure bytes.
    # If the live config is gone, a previous deployment was interrupted
    # mid-swap and the retained store is the only copy - keep it.
    if [[ -f "${backup_store}/.manifest" && -f /opt/hanko/config/config.yaml ]]; then
      rm -rf "$backup_store"
    fi

    # Back up before stopping the service: config.yaml is not written by the
    # running service, so a backup failure here leaves Hanko untouched.
    create_backup /opt/hanko/config/config.yaml

    msg_info "Stopping Service"
    systemctl stop hanko
    msg_ok "Stopped Service"

    local deploy_rc=0
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "hanko" "teamhanko/hanko" "prebuild" "latest" "/opt/hanko" "hanko_*_Linux_$(arch_resolve "x86_64" "arm64").tar.gz" "backend/" || deploy_rc=$?
    if [[ $deploy_rc -ne 0 ]]; then
      msg_error "Download or deployment failed - check network connectivity and GitHub API availability"
      if [[ -x /opt/hanko/hanko && -f /opt/hanko/config/config.yaml ]]; then
        if systemctl start hanko; then
          msg_ok "Restarted the previously installed ${APP}"
        else
          msg_error "${APP} could not be restarted - reinstall it or restore the container from a backup"
        fi
      else
        msg_error "${APP} deployment is incomplete; the retained backup at ${backup_store} will be restored on the next update attempt"
      fi
      exit 250
    fi

    restore_backup

    msg_info "Applying Database Migrations"
    if ! /opt/hanko/hanko migrate up --config /opt/hanko/config/config.yaml; then
      msg_error "Database migration failed - check the Hanko service log"
      systemctl start hanko || true
      exit 250
    fi
    msg_ok "Applied Database Migrations"

    msg_info "Starting Service"
    systemctl start hanko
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
echo -e "${INFO}${YW} Public API (backend only - no bundled web UI). Protect the Admin API (port 8001, loopback only inside the container) through your reverse proxy or API gateway, and set WebAuthn/CORS origins in /opt/hanko/config/config.yaml to your real domain before production use.${CL}"
echo -e "${INFO}${YW} Access the public API using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8000${CL}"
