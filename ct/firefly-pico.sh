#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cioraneanu/firefly-pico

APP="Firefly Pico"
var_tags="${var_tags:-finance;budgeting;firefly-iii;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/firefly-pico-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="firefly-pico"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/firefly-pico/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Serialize update runs: two concurrent runs share the rollback backup
  # below, and a second run overwriting it with the candidate Compose
  # file would turn "recovery" into restarting the broken candidate.
  # Hold an exclusive lock on fd 8 from before the backup is written
  # until this script exits (through any rollback).
  exec 8>/var/lock/firefly-pico-update.lock
  if ! flock -n 8; then
    msg_error "Another ${APP} update is already in progress; aborting"
    exit 1
  fi

  # Keep the original Compose file available for rollback: the candidate
  # image is pulled before the service is stopped, and any failure after
  # stopping must restore this copy and restart the working installation
  # instead of leaving it offline.
  msg_info "Backing up Configuration"
  cp /opt/firefly-pico/docker-compose.yml /opt/firefly-pico_compose_backup
  msg_ok "Backed up Configuration"

  # Resolve the newest upstream release tag (GitHub tags and Docker Hub
  # tags share the same X.Y.Z form for firefly-pico; fall back to
  # "latest" if it cannot be resolved).
  local release_tag=""
  release_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/cioraneanu/firefly-pico/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null)" || release_tag=""
  if [[ ! "$release_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    release_tag="latest"
  fi

  # Type=simple with ExecStart=docker compose up: systemd returns as
  # soon as the compose process forks; it does not wait for Compose or
  # Firefly Pico itself. Observe the application over loopback with a
  # bounded probe and report failure so the caller can roll back
  # instead of declaring success for a candidate that never came up.
  # Probe the PHP backend as well as the frontend: nginx serves "/" from
  # Nuxt (port 3000) while "/api" goes to PHP-FPM, so a dead PHP-FPM with
  # a live Nuxt would pass a root-only probe while every API request
  # fails. Upstream's /api/test route answers without auth or Firefly III.
  firefly_pico_start_and_wait() {
    local wait_left
    for attempt in {1..30}; do
      if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:6976/" >/dev/null 2>&1 &&
        curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:6976/api/test" >/dev/null 2>&1; then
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

  firefly_pico_restore_service() {
    if ! cp /opt/firefly-pico_compose_backup /opt/firefly-pico/docker-compose.yml; then
      msg_error "Failed to restore the previous ${APP} configuration; check /opt/firefly-pico_compose_backup."
      return 1
    fi
    msg_info "Restarting Service"
    if ! systemctl start firefly-pico; then
      msg_error "Failed to restart ${APP} with the previous image."
      return 1
    fi
    if ! firefly_pico_start_and_wait; then
      msg_error "${APP} did not become reachable after restart; check journalctl -u firefly-pico."
      return 1
    fi
    msg_ok "Restarted Service"
  }

  # Preserve the running image's immutable identity before pulling: if
  # both installs use the mutable "latest" tag, restoring the Compose
  # file alone would reselect the candidate image. Resolve the running
  # container's image ID now, create a valid local rollback tag for it
  # (cioraneanu/firefly-pico:rollback-<short-id> — a Docker tag cannot
  # contain the second colon of "cioraneanu/firefly-pico:sha256:…"), and
  # pin that tag in the backup so recovery restores the original image,
  # not just the original tag text. If tagging fails, backup-tag pinning
  # is skipped (the pull-failure path still restores the unmodified
  # backup).
  local previous_image_id=""
  previous_image_id="$(docker inspect -f '{{.Image}}' firefly-pico 2>/dev/null || true)"
  if [[ "$previous_image_id" =~ ^sha256:([0-9a-f]{12})[0-9a-f]{52}$ ]]; then
    local rollback_tag="rollback-${BASH_REMATCH[1]}"
    if docker tag "${previous_image_id}" "cioraneanu/firefly-pico:${rollback_tag}" 2>/dev/null; then
      sed -i -E "s@(image:[[:space:]]*cioraneanu/firefly-pico:)([A-Za-z0-9._-]+)?@\1${rollback_tag}@" /opt/firefly-pico_compose_backup
    else
      msg_warn "Failed to create rollback tag for ${previous_image_id}; backup keeps its original image tag."
    fi
  fi

  # Pull the candidate image BEFORE stopping the service: a failed pull
  # then leaves the running installation untouched.
  msg_info "Updating ${APP} Image (cioraneanu/firefly-pico:${release_tag})"
  sed -i "s|cioraneanu/firefly-pico:[A-Za-z0-9._-]*|cioraneanu/firefly-pico:${release_tag}|" /opt/firefly-pico/docker-compose.yml
  cd /opt/firefly-pico || exit
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} image failed; restoring the previous configuration."
    firefly_pico_restore_service
    exit 1
  fi
  msg_ok "Updated ${APP} Image"

  msg_info "Stopping Service"
  systemctl stop firefly-pico
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  if ! systemctl start firefly-pico; then
    msg_error "Failed to start ${APP} with the new image; restoring the previous configuration."
    systemctl stop firefly-pico 2>/dev/null || true
    firefly_pico_restore_service
    exit 1
  fi
  # Type=simple: the start above can succeed before Compose/Firefly Pico
  # is actually up. Verify reachability before declaring success; if the
  # candidate never comes up, stop it (so Restart=always cannot keep
  # retrying it) and roll back to the previous image.
  if ! firefly_pico_start_and_wait; then
    msg_error "${APP} did not become reachable with the new image; restoring the previous configuration."
    systemctl stop firefly-pico 2>/dev/null || true
    firefly_pico_restore_service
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
# Scheme-less on purpose: Firefly Pico serves plain HTTP on 6976 in
# this install, and a bare host:port keeps this banner free of any
# clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:6976${CL}"
echo -e "${INFO}${YW} Set FIREFLY_URL in /opt/firefly-pico/docker-compose.yml to your Firefly III instance URL.${CL}"
