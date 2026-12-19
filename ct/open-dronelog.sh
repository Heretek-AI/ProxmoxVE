#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/arpanghosh8453/open-dronelog | https://www.opendronelog.com

APP="Open DroneLog"
var_tags="${var_tags:-drones;flight-logs;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/open-dronelog-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="open-dronelog"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/open-dronelog ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ ! -f /opt/open-dronelog/docker-compose.yml || ! -f /opt/open-dronelog/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "open-dronelog" "arpanghosh8453/open-dronelog"; then
    # check_for_gh_release exposes the selected tag as CHECK_UPDATE_RELEASE
    # (e.g. v4.1.0); the compose image tag is the bare version. Normalize
    # once and use it for .env, the pull and the version marker.
    local new_version="${CHECK_UPDATE_RELEASE#v}"
    if [[ -z "${new_version}" ]]; then
      msg_error "Could not determine the ${APP} release to update to."
      exit 1
    fi

    # Pull the candidate image BEFORE stopping the service or touching
    # .env: a failed pull must never leave the running installation
    # stopped or pointing at an image that does not exist locally.
    local env_bak
    env_bak="$(mktemp)"
    cp /opt/open-dronelog/.env "${env_bak}" || {
      msg_error "Failed to back up ${APP} configuration; aborting update."
      rm -f "${env_bak}"
      exit 1
    }

    msg_info "Pulling ${APP} ${new_version} Image"
    if ! (
      cd /opt/open-dronelog || exit 1
      OPEN_DRONELOG_VERSION="${new_version}" $STD docker compose pull
    ); then
      msg_error "Failed to pull ${APP} ${new_version}; the running installation was not changed."
      rm -f "${env_bak}"
      exit 1
    fi
    msg_ok "Pulled ${APP} ${new_version} Image"

    msg_info "Stopping ${APP} Service"
    if ! systemctl stop open-dronelog; then
      msg_error "Failed to stop ${APP}; aborting update (previous configuration kept)."
      rm -f "${env_bak}"
      exit 1
    fi
    msg_ok "Stopped ${APP} Service"

    msg_info "Updating ${APP} Release"
    if ! sed -i "s/^OPEN_DRONELOG_VERSION=.*/OPEN_DRONELOG_VERSION=${new_version}/" /opt/open-dronelog/.env; then
      msg_error "Failed to update ${APP} configuration; restoring previous configuration and restarting."
      cp "${env_bak}" /opt/open-dronelog/.env || true
      systemctl start open-dronelog 2>/dev/null || true
      rm -f "${env_bak}"
      exit 1
    fi
    msg_ok "Updated ${APP} Release"

    msg_info "Starting ${APP} Service"
    if ! systemctl start open-dronelog; then
      msg_error "Failed to start ${APP}; restoring previous configuration."
      cp "${env_bak}" /opt/open-dronelog/.env || true
      systemctl start open-dronelog 2>/dev/null || true
      rm -f "${env_bak}"
      exit 1
    fi
    msg_ok "Started ${APP} Service"

    # systemctl start only proves docker compose up was spawned: with
    # Type=simple it returns before the containers run, so a port
    # conflict or container startup error would pass this point while
    # Restart=always keeps retrying a dead stack. Confirm the container
    # is actually running before recording the release as installed;
    # otherwise the marker would claim a failed deployment succeeded
    # and /usr/bin/update would never retry it.
    local started=0
    local attempt
    for attempt in $(seq 1 12); do
      if docker inspect -f '{{.State.Running}}' open-dronelog 2>/dev/null | grep -qx true; then
        started=1
        break
      fi
      sleep 5
    done
    if [[ "${started}" -ne 1 ]]; then
      msg_error "Failed to confirm ${APP} containers are running after start; restoring previous configuration and restarting."
      cp "${env_bak}" /opt/open-dronelog/.env || true
      systemctl restart open-dronelog 2>/dev/null || systemctl start open-dronelog 2>/dev/null || true
      rm -f "${env_bak}"
      exit 1
    fi

    # Record the installed release only after a successful update:
    # check_for_gh_release reads ~/.open-dronelog, and without the
    # marker every later /usr/bin/update re-runs the whole sequence.
    printf '%s\n' "${new_version}" >"${HOME:-/root}/.open-dronelog"
    rm -f "${env_bak}"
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${var_open_dronelog_port:-8080}${CL}"
echo -e "${INFO}${YW} No TLS is built in and profiles are unprotected by default: set profile passwords (or PROFILE_CREATION_PASS in /opt/open-dronelog/.env) before exposing it beyond a trusted LAN.${CL}"
