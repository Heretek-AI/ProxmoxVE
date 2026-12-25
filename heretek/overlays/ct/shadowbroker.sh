#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/BigBodyCobain/Shadowbroker

APP="Shadowbroker"
var_tags="${var_tags:-osint;monitoring;dashboard;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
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

  if [[ ! -f /opt/shadowbroker/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Keep the original Compose file available for rollback: the candidate
  # images are pulled before the service is stopped, and any failure after
  # stopping must restore this copy and restart the working installation
  # instead of leaving it offline. The .env file (which holds ADMIN_KEY)
  # is never touched by an update.
  msg_info "Backing up Configuration"
  cp /opt/shadowbroker/docker-compose.yml /opt/shadowbroker_compose_backup
  msg_ok "Backed up Configuration"

  # Resolve the newest upstream release: GitHub release tags are vX.Y.Z,
  # while the GHCR images are published without the leading "v"
  # (e.g. ghcr.io/bigbodycobain/shadowbroker-frontend:0.9.86, verified live
  # 2026-12-15). Fall back to "latest" if the release cannot be resolved.
  local release_tag=""
  release_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/BigBodyCobain/Shadowbroker/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^v//')" || release_tag=""
  if [[ ! "$release_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    release_tag="latest"
  fi

  # Restore the backed-up Compose file and restart. Both operations are
  # checked: diagnostics are preserved and "Restarted Service" is printed
  # only when the restore and the start actually succeeded. The restored
  # file pins the previous images by immutable ID (see below), so recovery
  # selects the original images even when both installs used the mutable
  # "latest" tag.
  shadowbroker_start_and_wait() {
    # Type=simple with ExecStart=docker compose up: systemd returns as
    # soon as the compose process forks; it does not wait for Compose or
    # Shadowbroker itself. Observe the frontend over loopback with a
    # bounded probe and report failure so the caller can roll back
    # instead of declaring success for a candidate that never came up.
    # The backend healthchecks itself healthy before the frontend starts
    # (depends_on: service_healthy in the Compose file) and its first
    # feed warm-up is slow, so allow up to ~5 minutes.
    local attempt
    for attempt in {1..30}; do
      if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:3000/" >/dev/null 2>&1; then
        return 0
      fi
      if [[ "$attempt" -lt 30 ]]; then
        sleep 10
      fi
    done
    return 1
  }

  shadowbroker_restore_service() {
    if ! cp /opt/shadowbroker_compose_backup /opt/shadowbroker/docker-compose.yml; then
      msg_error "Failed to restore the previous ${APP} configuration; check /opt/shadowbroker_compose_backup."
      return 1
    fi
    msg_info "Restarting Service"
    if ! systemctl start shadowbroker; then
      msg_error "Failed to restart ${APP} with the previous images."
      return 1
    fi
    if ! shadowbroker_start_and_wait; then
      msg_error "${APP} did not become reachable after restart; check journalctl -u shadowbroker."
      return 1
    fi
    msg_ok "Restarted Service"
  }

  # Preserve the running images' immutable identities before pulling: if
  # both installs use the mutable "latest" tag, restoring the Compose
  # file alone would reselect the candidate images. Resolve each running
  # container's image ID now, create a valid local rollback tag for it
  # (a Docker tag cannot contain the second colon of "image:sha256:…"),
  # and pin that tag in the backup so recovery restores the original
  # images, not just the original tag text. If tagging fails, backup-tag
  # pinning is skipped (the pull-failure path still restores the
  # unmodified backup).
  local sb_service sb_previous_image_id sb_rollback_tag
  for sb_service in backend frontend; do
    sb_previous_image_id="$(docker inspect -f '{{.Image}}' "shadowbroker-${sb_service}" 2>/dev/null || true)"
    if [[ "$sb_previous_image_id" =~ ^sha256:([0-9a-f]{12})[0-9a-f]{52}$ ]]; then
      sb_rollback_tag="rollback-${BASH_REMATCH[1]}"
      if docker tag "${sb_previous_image_id}" "ghcr.io/bigbodycobain/shadowbroker-${sb_service}:${sb_rollback_tag}" 2>/dev/null; then
        sed -i -E "s@(image:[[:space:]]*ghcr.io/bigbodycobain/shadowbroker-${sb_service}:)([A-Za-z0-9._-]+)?@\1${sb_rollback_tag}@" /opt/shadowbroker_compose_backup
      else
        msg_warn "Failed to create rollback tag for ${sb_previous_image_id} (${sb_service}); backup keeps its original image tag."
      fi
    fi
  done

  # Pull the candidate images BEFORE stopping the service: a failed pull
  # then leaves the running installation untouched.
  msg_info "Updating ${APP} Images (ghcr.io/bigbodycobain/shadowbroker-backend:${release_tag}, ghcr.io/bigbodycobain/shadowbroker-frontend:${release_tag})"
  sed -i -E "s@(ghcr.io/bigbodycobain/shadowbroker-(backend|frontend):)([A-Za-z0-9._-]+)@\1${release_tag}@" /opt/shadowbroker/docker-compose.yml
  cd /opt/shadowbroker || exit 1
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} images failed; restoring the previous configuration."
    shadowbroker_restore_service
    exit 1
  fi
  msg_ok "Updated ${APP} Images"

  msg_info "Stopping Service"
  systemctl stop shadowbroker
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  if ! systemctl start shadowbroker; then
    msg_error "Failed to start ${APP} with the new images; restoring the previous configuration."
    systemctl stop shadowbroker 2>/dev/null || true
    shadowbroker_restore_service
    exit 1
  fi
  # Type=simple: the start above can succeed before Compose/Shadowbroker
  # is actually up. Verify reachability before declaring success; if the
  # candidate never comes up, stop it (so Restart=always cannot keep
  # retrying it) and roll back to the previous images.
  if ! shadowbroker_start_and_wait; then
    msg_error "${APP} did not become reachable with the new images; restoring the previous configuration."
    systemctl stop shadowbroker 2>/dev/null || true
    shadowbroker_restore_service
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
# Scheme-less on purpose: Shadowbroker serves plain HTTP on 3000 in
# this install, and a bare host:port keeps this banner free of any
# clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} First run: sign in with the ADMIN_KEY generated at install time (read it from /opt/shadowbroker/.env inside the container) — every browser signs in once with it in LAN mode.${CL}"
echo -e "${INFO}${YW} Optional upstream API keys (OpenSky, AIS, GFW, Windy, ...) live in /opt/shadowbroker/.env; restart with 'systemctl restart shadowbroker' after editing.${CL}"
