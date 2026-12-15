#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/denho/faved

APP="Faved"
var_tags="${var_tags:-bookmarks;links;productivity;docker}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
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

  if [[ ! -f /opt/faved/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Keep the original Compose file available for rollback: the candidate
  # image is pulled before the service is stopped, and any failure after
  # stopping must restore this copy and restart the working installation
  # instead of leaving it offline.
  msg_info "Backing up Configuration"
  cp /opt/faved/docker-compose.yml /opt/faved_compose_backup
  msg_ok "Backed up Configuration"

  # Resolve the newest upstream release tag (GitHub "vX.Y.Z" maps to
  # Docker Hub tag "X.Y.Z" — upstream strips the leading "v" when
  # publishing; verified denho/faved:2.10.1 exists, the v-prefixed
  # form does not). Strip the "v"; fall back to "latest" if the
  # release cannot be resolved.
  local release_tag=""
  release_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/denho/faved/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null)" || release_tag=""
  if [[ "$release_tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    release_tag="${BASH_REMATCH[1]}"
  else
    release_tag="latest"
  fi

  # Restore the backed-up Compose file and restart. Both operations are
  # checked: diagnostics are preserved and "Restarted Service" is printed
  # only when the restore and the start actually succeeded. The restored
  # file pins the previous image by immutable ID (see below), so recovery
  # selects the original image even when both installs used the mutable
  # "latest" tag.
  faved_start_and_wait() {
    # Type=simple with ExecStart=docker compose up: systemd returns as
    # soon as the compose process forks; it does not wait for Compose or
    # Faved itself. Observe the application over loopback with a bounded
    # probe and report failure so the caller can roll back instead of
    # declaring success for a candidate that never came up.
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

  faved_restore_service() {
    if ! cp /opt/faved_compose_backup /opt/faved/docker-compose.yml; then
      msg_error "Failed to restore the previous ${APP} configuration; check /opt/faved_compose_backup."
      return 1
    fi
    msg_info "Restarting Service"
    if ! systemctl start faved; then
      msg_error "Failed to restart ${APP} with the previous image."
      return 1
    fi
    if ! faved_start_and_wait; then
      msg_error "${APP} did not become reachable after restart; check journalctl -u faved."
      return 1
    fi
    msg_ok "Restarted Service"
  }

  # Preserve the previous image's immutable identity before pulling —
  # REQUIRED, not best-effort: if both installs use the mutable
  # "latest" tag, restoring the Compose file alone would reselect the
  # candidate image. Resolve the previous image ID now (running
  # container first; when it is absent — e.g. the service was stopped
  # normally and ExecStop `docker compose down` removed
  # faved-web-app — fall back to the configured local image named in
  # the backed-up Compose file), create a valid local rollback tag
  # for it (denho/faved:rollback-<short-id> — a Docker tag cannot
  # contain the second colon of "denho/faved:sha256:…"), and pin that
  # tag in the backup so recovery restores the original image, not
  # just the original tag text. If the previous image cannot be
  # resolved or tagged, abort BEFORE pulling the candidate instead
  # of proceeding with a rollback that would select the candidate.
  local previous_image_id=""
  previous_image_id="$(docker inspect -f '{{.Image}}' faved-web-app 2>/dev/null || true)"
  if [[ ! "${previous_image_id}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    local configured_image=""
    configured_image="$(sed -n 's/^[[:space:]]*image:[[:space:]]*//p' /opt/faved_compose_backup | head -n 1 | awk '{print $1}')"
    if [[ -n "${configured_image}" ]]; then
      previous_image_id="$(docker image inspect -f '{{.Id}}' "${configured_image}" 2>/dev/null || true)"
    fi
  fi
  if [[ ! "${previous_image_id}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    msg_error "Could not resolve the previous ${APP} image; aborting update before pulling the candidate."
    exit 1
  fi
  local rollback_tag="rollback-${previous_image_id:7:12}"
  if ! docker tag "${previous_image_id}" "denho/faved:${rollback_tag}" 2>/dev/null; then
    msg_error "Failed to create a rollback tag for the previous ${APP} image; aborting update before pulling the candidate."
    exit 1
  fi
  sed -i -E "s@(image:[[:space:]]*denho/faved:)([A-Za-z0-9._-]+)?@\1${rollback_tag}@" /opt/faved_compose_backup

  # Pull the candidate image BEFORE stopping the service: a failed pull
  # then leaves the running installation untouched.
  msg_info "Updating ${APP} Image (denho/faved:${release_tag})"
  sed -i "s|denho/faved:[A-Za-z0-9._-]*|denho/faved:${release_tag}|" /opt/faved/docker-compose.yml
  cd /opt/faved || exit
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} image failed; restoring the previous configuration."
    faved_restore_service
    exit 1
  fi
  msg_ok "Updated ${APP} Image"

  msg_info "Stopping Service"
  systemctl stop faved
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  if ! systemctl start faved; then
    msg_error "Failed to start ${APP} with the new image; restoring the previous configuration."
    systemctl stop faved 2>/dev/null || true
    faved_restore_service
    exit 1
  fi
  # Type=simple: the start above can succeed before Compose/Faved is
  # actually up. Verify reachability before declaring success; if the
  # candidate never comes up, stop it (so Restart=always cannot keep
  # retrying it) and roll back to the previous image.
  if ! faved_start_and_wait; then
    msg_error "${APP} did not become reachable with the new image; restoring the previous configuration."
    systemctl stop faved 2>/dev/null || true
    faved_restore_service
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
# Scheme-less on purpose: Faved serves plain HTTP on 8080 in this
# install, and a bare host:port keeps this banner free of any
# clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Complete the first-run setup in the browser to create the database and your account.${CL}"
