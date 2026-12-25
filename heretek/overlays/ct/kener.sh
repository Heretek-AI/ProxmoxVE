#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rajnandan1/kener | https://kener.ing

APP="Kener"
var_tags="${var_tags:-monitoring;status-page;uptime}"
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

  if [[ ! -d /opt/kener ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Completion marker: recorded only after dependencies, the build,
  # configuration restore, service (re)start, and a health check all
  # succeed. A checkout alone must never count as a completed update:
  # if the dep install or build fails after checkout, HEAD already
  # points at the new tag, so comparing HEAD alone would make a retry
  # wrongly report "No update required" and leave the service stopped.
  local version_marker="/opt/kener/.installed-version"
  local service_stopped=0
  # Only a backup copy that completed in this attempt may be restored
  # from; a failed/partial backup must never overwrite the intact .env.
  local backup_valid=0
  local backup_dir="/opt/kener_env_backup"

  # On any failure after the service was stopped, restore the backed-up
  # configuration and restart the service (with whatever code is on
  # disk) so a failed update preserves availability. The marker is
  # deliberately not written on this path, so a retry re-runs the
  # remaining dependency install/build/restart steps below.
  restore_service_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restoring configuration and restarting service!"
      if [[ "${backup_valid}" -eq 1 ]]; then
        cp "${backup_dir}/.env" /opt/kener/.env 2>/dev/null || true
      fi
      systemctl start kener redis-server 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_service_on_failure EXIT

  msg_info "Checking for Updates"
  cd /opt/kener || exit
  CURRENT_COMMIT=$(git rev-parse HEAD)
  $STD git fetch --tags --quiet origin
  LATEST_TAG=$(git tag --list 'v*' --sort=-v:refname | head -n 1)
  if [[ -z "${LATEST_TAG}" ]]; then
    msg_error "No release tag found for ${APP}!"
    exit 1
  fi
  LATEST_COMMIT=$(git rev-list -n 1 "${LATEST_TAG}")

  INSTALLED_VERSION="$(cat "${version_marker}" 2>/dev/null || true)"
  if [[ "${CURRENT_COMMIT}" == "${LATEST_COMMIT}" && "${INSTALLED_VERSION}" == "${LATEST_TAG}" ]]; then
    trap - EXIT
    msg_ok "No update required. Already at ${LATEST_TAG}."
    exit
  fi

  msg_info "Stopping Services"
  systemctl stop kener redis-server
  service_stopped=1
  msg_ok "Stopped Services"

  msg_info "Backing up Configuration"
  mkdir -p "${backup_dir}/database"
  if ! cp /opt/kener/.env "${backup_dir}/.env" || ! cp -r /opt/kener/database/. "${backup_dir}/database/"; then
    # Abort before checkout/dependency changes; the EXIT handler restarts
    # the services with the untouched config (backup_valid stays 0).
    msg_error "Failed to back up configuration; update aborted"
    exit 1
  fi
  backup_valid=1
  msg_ok "Backed up Configuration"

  if [[ "${CURRENT_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_info "Updating ${APP} to ${LATEST_TAG}"
    cd /opt/kener || exit
    $STD git checkout "${LATEST_TAG}" || exit 1
    UPDATED_COMMIT=$(git rev-parse HEAD)
    if [[ "${UPDATED_COMMIT}" != "${LATEST_COMMIT}" ]]; then
      msg_error "Checkout of ${LATEST_TAG} did not land on the expected commit!"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${LATEST_TAG}"
  else
    # HEAD is already at the target but the marker is missing/stale: a
    # previous attempt checked out the tag and then failed. Re-run the
    # remainder instead of reporting "No update required".
    msg_info "Resuming ${APP} update to ${LATEST_TAG}; previous attempt did not complete"
  fi

  msg_info "Installing Dependencies"
  cd /opt/kener || exit
  $STD npm ci || exit 1
  msg_ok "Installed Dependencies"

  msg_info "Building ${APP}"
  cd /opt/kener || exit
  $STD npm run build || exit 1
  $STD npm prune --omit=dev || exit 1
  msg_ok "Built ${APP}"

  msg_info "Restoring Configuration"
  if [[ "${backup_valid}" -eq 1 ]]; then
    if ! cp "${backup_dir}/.env" /opt/kener/.env || ! cp -r "${backup_dir}/database/." /opt/kener/database/; then
      # Retain the backup and skip the completion marker: the EXIT handler
      # restarts the services, and a retry must re-run the update rather
      # than report "No update required" with configuration unrestored.
      backup_valid=0
      msg_error "Failed to restore configuration; backup retained at ${backup_dir}"
      exit 1
    fi
    rm -rf "${backup_dir}"
    backup_valid=0
  fi
  chown -R kener:kener /opt/kener || exit 1
  msg_ok "Restored Configuration"

  msg_info "Starting Services"
  systemctl start redis-server kener || exit 1
  service_stopped=0
  msg_ok "Started Services"

  msg_info "Checking ${APP} health"
  local healthy=0
  for _ in $(seq 1 12); do
    if curl -fsS --max-time 5 http://127.0.0.1:3000/healthcheck >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 5
  done
  if [[ "${healthy}" -ne 1 ]]; then
    msg_error "${APP} did not become healthy on :3000/healthcheck; update not marked complete"
    exit 1
  fi
  msg_ok "${APP} is healthy"

  # Only a fully successful build + restart + health check counts as updated.
  printf '%s\n' "${LATEST_TAG}" >"${version_marker}" || exit 1
  trap - EXIT
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} Create the first admin account in the web UI, then set a strong KENER_SECRET_KEY and ORIGIN in /opt/kener/.env.${CL}"
