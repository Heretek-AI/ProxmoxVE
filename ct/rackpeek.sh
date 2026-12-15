#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Timmoth/RackPeek

APP="RackPeek"
var_tags="${var_tags:-inventory;homelab;documentation;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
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

  if [[ ! -f /opt/rackpeek/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Keep the original Compose file available for rollback: the candidate
  # image is pulled before the service is stopped, and any failure after
  # stopping must restore this copy and restart the working installation
  # instead of leaving it offline.
  msg_info "Backing up Configuration"
  cp /opt/rackpeek/docker-compose.yml /opt/rackpeek_compose_backup
  msg_ok "Backed up Configuration"

  # Resolve the newest upstream release tag (GitHub "RackPeek-X.Y.Z" maps to
  # Docker Hub "vX.Y.Z"); fall back to "latest" if it cannot be resolved.
  local release_tag=""
  release_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/Timmoth/RackPeek/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null | sed 's/^RackPeek-v\{0,1\}/v/')" || release_tag=""
  if [[ ! "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    release_tag="latest"
  fi

  # Restore the backed-up Compose file and restart. Both operations are
  # checked: diagnostics are preserved and "Restarted Service" is printed
  # only when the restore and the start actually succeeded. The restored
  # file pins the previous image by immutable ID (see below), so recovery
  # selects the original image even when both installs used the mutable
  # "latest" tag.
  rackpeek_start_and_wait() {
    # Type=simple with ExecStart=docker compose up: systemd returns as
    # soon as the compose process forks; it does not wait for Compose or
    # RackPeek itself. Observe the application over loopback with a
    # bounded probe and report failure so the caller can roll back
    # instead of declaring success for a candidate that never came up.
    local wait_left
    for attempt in {1..30}; do
      if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:8080/" >/dev/null 2>&1; then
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

  rackpeek_restore_service() {
    if ! cp /opt/rackpeek_compose_backup /opt/rackpeek/docker-compose.yml; then
      msg_error "Failed to restore the previous ${APP} configuration; check /opt/rackpeek_compose_backup."
      return 1
    fi
    msg_info "Restarting Service"
    if ! systemctl start rackpeek; then
      msg_error "Failed to restart ${APP} with the previous image."
      return 1
    fi
    if ! rackpeek_start_and_wait; then
      msg_error "${APP} did not become reachable after restart; check journalctl -u rackpeek."
      return 1
    fi
    msg_ok "Restarted Service"
  }

  # Preserve the running image's immutable identity before pulling: if
  # both installs use the mutable "latest" tag, restoring the Compose
  # file alone would reselect the candidate image. Resolve the running
  # container's image ID now, create a valid local rollback tag for it
  # (aptacode/rackpeek:rollback-<short-id> — a Docker tag cannot contain
  # the second colon of "aptacode/rackpeek:sha256:…"), and pin that tag
  # in the backup so recovery restores the original image, not just the
  # original tag text. If tagging fails, backup-tag pinning is skipped
  # (the pull-failure path still restores the unmodified backup).
  local previous_image_id=""
  previous_image_id="$(docker inspect -f '{{.Image}}' rackpeek 2>/dev/null || true)"
  if [[ "$previous_image_id" =~ ^sha256:([0-9a-f]{12})[0-9a-f]{52}$ ]]; then
    local rollback_tag="rollback-${BASH_REMATCH[1]}"
    if docker tag "${previous_image_id}" "aptacode/rackpeek:${rollback_tag}" 2>/dev/null; then
      sed -i -E "s@(image:[[:space:]]*aptacode/rackpeek:)([A-Za-z0-9._-]+)?@\1${rollback_tag}@" /opt/rackpeek_compose_backup
    else
      msg_warn "Failed to create rollback tag for ${previous_image_id}; backup keeps its original image tag."
    fi
  fi

  # Pull the candidate image BEFORE stopping the service: a failed pull
  # then leaves the running installation untouched.
  msg_info "Updating ${APP} Image (aptacode/rackpeek:${release_tag})"
  sed -i "s|aptacode/rackpeek:[A-Za-z0-9._-]*|aptacode/rackpeek:${release_tag}|" /opt/rackpeek/docker-compose.yml
  cd /opt/rackpeek || exit
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} image failed; restoring the previous configuration."
    rackpeek_restore_service
    exit 1
  fi
  msg_ok "Updated ${APP} Image"

  msg_info "Stopping Service"
  systemctl stop rackpeek
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  if ! systemctl start rackpeek; then
    msg_error "Failed to start ${APP} with the new image; restoring the previous configuration."
    systemctl stop rackpeek 2>/dev/null || true
    rackpeek_restore_service
    exit 1
  fi
  # Type=simple: the start above can succeed before Compose/RackPeek is
  # actually up. Verify reachability before declaring success; if the
  # candidate never comes up, stop it (so Restart=always cannot keep
  # retrying it) and roll back to the previous image.
  if ! rackpeek_start_and_wait; then
    msg_error "${APP} did not become reachable with the new image; restoring the previous configuration."
    systemctl stop rackpeek 2>/dev/null || true
    rackpeek_restore_service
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Inventory is stored in /opt/rackpeek/config/config.yaml${CL}"
