#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/prosthetichead/printBed

APP="PrintBed"
var_tags="${var_tags:-3d-printing;models;assets;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl,
# the same requirement other Docker-in-LXC apps in this catalogue carry.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/printbed/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Keep the original Compose file available for rollback: the candidate
  # image is pulled before the service is stopped, and any failure after
  # stopping restores this copy and restarts the working installation
  # instead of leaving it offline.
  msg_info "Backing up Configuration"
  cp /opt/printbed/docker-compose.yml /opt/printbed_compose_backup
  msg_ok "Backed up Configuration"

  printbed_start_and_wait() {
    # Type=simple with ExecStart=docker compose up: systemd returns as
    # soon as the compose process forks; it does not wait for Compose or
    # PrintBed itself. Observe the application over loopback with a
    # bounded probe and report failure so the caller can roll back
    # instead of declaring success for a candidate that never came up.
    local wait_left
    for attempt in {1..30}; do
      if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:4040/" >/dev/null 2>&1; then
        return 0
      fi
      wait_left=$((30 - attempt))
      if ((wait_left > 1)); then
        wait_left=1
      fi
      if ((wait_left > 0)); then
        sleep "${wait_left}"
      fi
    done
    return 1
  }

  printbed_restore_service() {
    if ! cp /opt/printbed_compose_backup /opt/printbed/docker-compose.yml; then
      msg_error "Failed to restore the previous ${APP} configuration; check /opt/printbed_compose_backup."
      return 1
    fi
    msg_info "Restarting Service"
    if ! systemctl start printbed; then
      msg_error "Failed to restart ${APP} with the previous image."
      return 1
    fi
    if ! printbed_start_and_wait; then
      msg_error "${APP} did not become reachable after restart; check journalctl -u printbed."
      return 1
    fi
    msg_ok "Restarted Service"
  }

  # Preserve the running image's immutable identity before pulling: the
  # Compose file uses the mutable "latest" tag, so restoring the file
  # alone would reselect the candidate image. Resolve the running
  # container's image ID now, create a valid local rollback tag for it
  # (prosthetichead/printbed:rollback-<short-id> — a Docker tag cannot
  # contain the second colon of "prosthetichead/printbed:sha256:..."),
  # and pin that tag in the backup so recovery restores the original
  # image, not just the original tag text. If tagging fails, backup-tag
  # pinning is skipped (the pull-failure path below never stops the
  # running service, so it still leaves the working installation up).
  local previous_image_id=""
  previous_image_id="$(docker inspect -f '{{.Image}}' printbed 2>/dev/null || true)"
  if [[ "$previous_image_id" =~ ^sha256:([0-9a-f]{12})[0-9a-f]{52}$ ]]; then
    local rollback_tag="rollback-${BASH_REMATCH[1]}"
    if docker tag "${previous_image_id}" "prosthetichead/printbed:${rollback_tag}" 2>/dev/null; then
      sed -i -E "s@(image:[[:space:]]*prosthetichead/printbed:)([A-Za-z0-9._-]+)?@\1${rollback_tag}@" /opt/printbed_compose_backup
    else
      msg_warn "Failed to create rollback tag for ${previous_image_id}; backup keeps its original image tag."
    fi
  fi

  # Pull the candidate image BEFORE stopping the service: a failed pull
  # then leaves the running installation untouched. The Compose file is
  # not modified before this point, so no restore is needed on this path.
  msg_info "Updating ${APP} Image (prosthetichead/printbed:latest)"
  cd /opt/printbed || exit 1
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} image failed; the running installation was not stopped."
    exit 1
  fi
  msg_ok "Updated ${APP} Image"

  msg_info "Stopping Service"
  systemctl stop printbed
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  if ! systemctl start printbed; then
    msg_error "Failed to start ${APP} with the new image; restoring the previous configuration."
    systemctl stop printbed 2>/dev/null || true
    printbed_restore_service
    exit 1
  fi
  # Type=simple: the start above can succeed before Compose/PrintBed is
  # actually up. Verify reachability before declaring success; if the
  # candidate never comes up, stop it (so Restart=on-failure cannot keep
  # retrying it) and roll back to the previous image.
  if ! printbed_start_and_wait; then
    msg_error "${APP} did not become reachable with the new image; restoring the previous configuration."
    systemctl stop printbed 2>/dev/null || true
    printbed_restore_service
    exit 1
  fi
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4040${CL}"
echo -e "${INFO}${YW} Database and images are stored in /opt/printbed/appdata, model files in /opt/printbed/print-files.${CL}"
