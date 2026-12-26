#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/intelowlproject/IntelOwl

APP="IntelOwl"
var_tags="${var_tags:-security;threat-intelligence;malware-analysis}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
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

  if [[ ! -d /opt/intelowl ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ ! -f /opt/intelowl/docker/.env ]]; then
    msg_error "No ${APP} Configuration Found!"
    exit
  fi

  # Back up the configuration first, while the service is still running.
  # A failed backup aborts the update before anything is stopped or
  # changed; the backup is kept until both restores below succeed.
  msg_info "Backing up Configuration"
  mkdir -p /opt/intelowl_backup
  if ! cp /opt/intelowl/docker/env_file_app /opt/intelowl/docker/env_file_postgres /opt/intelowl_backup/; then
    msg_error "Backup of ${APP} configuration failed; update aborted, ${APP} left running"
    exit 1
  fi
  msg_ok "Backed up Configuration"

  # Fetch and verify the pinned upstream release into a staging directory
  # while the service keeps running, so a download or checksum failure
  # leaves the working installation untouched and running.
  staging_dir="/opt/.intelowl-staging.$$"
  msg_info "Staging ${APP} v6.8.0"
  if ! INTELLOWL_UPDATE=1 INTELLOWL_STAGE_ONLY=1 INTELLOWL_STAGING_DIR="$staging_dir" bash /opt/intelowl/update_intelowl.sh; then
    msg_error "Staging ${APP} v6.8.0 failed; update aborted, ${APP} left running (configuration backup kept at /opt/intelowl_backup)"
    rm -rf "$staging_dir"
    exit 1
  fi
  msg_ok "Staged ${APP} v6.8.0"

  # Verified files are ready: stop the service only now, then apply them.
  msg_info "Stopping ${APP} Services"
  systemctl stop intelowl
  msg_ok "Stopped ${APP} Services"

  msg_info "Updating ${APP} to v6.8.0"
  # Apply the staged tree over /opt/intelowl and restore the local
  # secrets afterwards; env_file_app / env_file_postgres are never
  # overwritten by the staged tree.
  if ! INTELLOWL_UPDATE=1 INTELLOWL_APPLY=1 INTELLOWL_STAGING_DIR="$staging_dir" bash /opt/intelowl/update_intelowl.sh; then
    msg_error "Applying staged ${APP} v6.8.0 failed; restarting ${APP} (configuration backup kept at /opt/intelowl_backup)"
    rm -rf "$staging_dir"
    systemctl start intelowl || true
    exit 1
  fi
  rm -rf "$staging_dir"
  msg_ok "Updated ${APP}"

  msg_info "Restoring Configuration"
  # Restore each file through a temporary file and move it into place
  # only after the copy and chmod succeed, so a failed copy can never
  # truncate a live secret file. The backup is deleted only when both
  # restores succeed.
  restore_ok=1
  for f in env_file_app env_file_postgres; do
    tmp="/opt/intelowl/docker/${f}.tmp"
    if cp "/opt/intelowl_backup/${f}" "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "/opt/intelowl/docker/${f}"; then
      :
    else
      rm -f "$tmp"
      restore_ok=0
    fi
  done
  if [[ "$restore_ok" -eq 1 ]]; then
    rm -rf /opt/intelowl_backup
    msg_ok "Restored Configuration"
  else
    msg_error "Restoring ${APP} configuration failed; backup kept at /opt/intelowl_backup"
  fi

  msg_info "Starting ${APP} Services"
  systemctl reset-failed intelowl 2>/dev/null || true
  systemctl start intelowl
  msg_ok "Started ${APP} Services"

  # The oneshot unit returns once Compose has created the containers;
  # nginx only serves again after the stack finishes starting, which
  # takes minutes. Poll loopback until an HTTP response arrives (any
  # status proves port 80 is serving) before claiming success.
  probe_scheme="http"
  empty_value=""
  ready=0
  health_tries="${INTELLOWL_HEALTH_TRIES:-200}"
  case "${health_tries}" in
    "$empty_value"|*[!0-9]*) health_tries=200 ;;
    *) ;;
  esac
  for _ in $(seq 1 "${health_tries}"); do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null "${probe_scheme}://127.0.0.1:80/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "${ready}" != "1" ]]; then
    msg_error "${APP} did not become ready on port 80 after update (check: journalctl -u intelowl -n 50; docker ps; ss -tlnp)"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:80${CL}"
echo -e "${INFO}${YW} Create the first user inside the container:${CL}"
echo -e "${TAB}docker exec -it intelowl_uwsgi python3 manage.py createsuperuser${CL}"
