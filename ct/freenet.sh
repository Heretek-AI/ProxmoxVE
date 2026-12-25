#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://freenet.org

APP="Freenet"
var_tags="${var_tags:-network;p2p;decentralized}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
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

  if [[ ! -x /usr/local/bin/freenet ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "freenet" "freenet/freenet-core"; then
    # If the deploy fails (download or checksum error, corrupt archive,
    # partial install), the service must be left running on the existing
    # installation instead of staying stopped. freenet-deploy itself
    # verifies everything before touching /usr/local/bin and restores the
    # old binary on failure; this trap is the caller-side guarantee.
    # freenet-deploy also preserves the previous binary and version
    # marker (pointer file ${HOME}/.freenet-backup-dir) until the new
    # binary is started, so a startup failure can roll back via
    # freenet-rollback; the backup is committed (deleted) only after a
    # successful start.
    local service_stopped=0
    local deploy_tmp=""
    fail_with_rollback() {
      # stop, restore previous binary+marker, restart on it
      if ! /usr/local/bin/freenet-rollback "$deploy_tmp"; then
        msg_error "Rollback restore failed; the preserved backup at ${deploy_tmp} was kept — rerun /usr/local/bin/freenet-rollback ${deploy_tmp} after fixing the write problem; run systemctl start freenet only after that rollback succeeds (freenet-rollback restores the files but does not restart the service)."
      fi
      systemctl start freenet 2>/dev/null || true
    }
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        if [[ -n "$deploy_tmp" && -x /usr/local/bin/freenet-rollback ]]; then
          fail_with_rollback
        else
          systemctl start freenet 2>/dev/null || true
        fi
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop freenet || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/freenet-deploy "$CHECK_UPDATE_RELEASE" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    deploy_tmp="$(cat "${HOME:-/root}/.freenet-backup-dir" 2>/dev/null)"

    msg_info "Starting Service"
    if ! systemctl start freenet; then
      msg_error "${APP} failed to start with the new binary; rolling back to the previous installation."
      # Exit only: the EXIT trap performs the rollback exactly once.
      # Calling fail_with_rollback here as well would consume the
      # backup, then run a second (backup-less) rollback from the trap.
      exit 1
    fi
    # Type=simple: `systemctl start` can return success before the
    # binary executes, so validate startup boundedly before committing:
    # the unit must stay active and the dashboard (ws-api, default
    # port 7509) must answer from the same MainPID twice — a binary
    # that dies during initialization, or crash-loops under
    # Restart=always (changing PID each cycle), must not pass. On
    # failure, exit 1 lets the EXIT trap roll back exactly once.
    local freenet_healthy=""
    local freenet_pid=""
    local freenet_probe_pid=""
    local freenet_deadline=$((SECONDS + 120))
    while ((SECONDS < freenet_deadline)); do
      if systemctl is-active --quiet freenet; then
        freenet_pid="$(systemctl show -p MainPID --value freenet 2>/dev/null || true)"
        if curl -fsS --max-time 2 --connect-timeout 2 "http://127.0.0.1:7509/" >/dev/null 2>&1; then
          if [[ -n "$freenet_probe_pid" && "$freenet_pid" == "$freenet_probe_pid" && "$freenet_pid" != "0" ]]; then
            freenet_healthy="yes"
            break
          fi
          freenet_probe_pid="$freenet_pid"
        else
          freenet_probe_pid=""
        fi
      else
        freenet_probe_pid=""
      fi
      sleep 2
    done
    if [[ -z "$freenet_healthy" ]]; then
      msg_error "${APP} did not become healthy with the new binary within 120 seconds; rolling back to the previous installation."
      exit 1
    fi
    # The new binary is validated running: commit the deploy and drop the backup.
    if [[ -n "$deploy_tmp" && -x /usr/local/bin/freenet-rollback ]]; then
      /usr/local/bin/freenet-rollback --commit "$deploy_tmp" || true
    fi
    service_stopped=0
    trap - EXIT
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
echo -e "${INFO}${YW} Open the Freenet dashboard using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:7509${CL}"
echo -e "${INFO}${YW} Node data and configuration (inside the container): /var/lib/freenet${CL}"
