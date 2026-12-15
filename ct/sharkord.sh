#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Sharkord/sharkord

APP="Sharkord"
var_tags="${var_tags:-chat;messaging;webrtc}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/sharkord/sharkord ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local update_rc=0
  check_for_gh_release "sharkord" "Sharkord/sharkord" || update_rc=$?
  if [[ "${update_rc}" -eq 0 ]]; then
    msg_info "Stopping Service"
    systemctl stop sharkord
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/sharkord-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "Updating ${APP} failed; restarting the service with the previous binary."
      if ! systemctl start sharkord; then
        msg_error "Failed to restart ${APP} with the previous binary; check journalctl -u sharkord."
      fi
      exit 1
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    if ! systemctl start sharkord; then
      msg_error "Failed to start ${APP} with the new release (version marker already records ${CHECK_UPDATE_RELEASE}); fix the failure (journalctl -u sharkord), then start the service or re-run update."
      exit 1
    fi
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  elif [[ "${update_rc}" -eq 1 ]] && ! systemctl is-active --quiet sharkord; then
    # No update is available, but a previous attempt may have deployed the
    # current release and then failed to start it: sharkord-update records
    # the tag in the version marker before this script starts the binary,
    # so a plain retry would see "no update" and leave the service stopped.
    # Recover by starting the current binary.
    msg_info "No update available; starting ${APP} service"
    if ! systemctl start sharkord; then
      msg_error "Failed to start ${APP}; check journalctl -u sharkord."
      exit 1
    fi
    msg_ok "Started ${APP} service"
  elif [[ "${update_rc}" -ne 0 && "${update_rc}" -ne 1 ]]; then
    # check_for_gh_release failed (e.g. curl 6 = DNS resolution failure):
    # the update check did not complete, so report failure instead of
    # falling through to the bare exit 0 below. No-update (rc=1) keeps
    # the stopped-service recovery above.
    msg_error "Release check for ${APP} failed (exit ${update_rc}); no update was performed."
    exit "${update_rc}"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${IP}:4991${CL}"
echo -e "${INFO}${YW} First-launch owner token (inside the container):${CL}"
echo -e "${TAB}cat /root/sharkord.creds${CL}"
echo -e "${TAB}If that file does not exist, get the token from the journal instead: journalctl -u sharkord${CL}"
echo -e "${INFO}${YW} Voice and video also need port 40000 (TCP+UDP) reachable.${CL}"
