#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://voidauth.app | https://github.com/voidauth/voidauth

APP="VoidAuth"
var_tags="${var_tags:-oidc;sso;authentication}"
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

  if [[ ! -d /opt/voidauth/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Completion marker: recorded only after dependencies, both builds,
  # configuration restore, and the service restart all succeed. A
  # checkout alone must never count as a completed update: if a build
  # fails after checkout, HEAD already points at the new tag, so
  # comparing HEAD alone would make a retry wrongly report
  # "No update required" and leave the service stopped.
  local version_marker="/opt/voidauth/.installed-version"
  local service_stopped=0
  # Only a backup copy that completed in this attempt may be restored
  # from; a failed/partial backup must never overwrite the intact env.
  local backup_valid=0

  # On any failure after the service was stopped, restore the backed-up
  # environment and restart the service (with whatever code is on disk)
  # so a failed update preserves availability. The marker is
  # deliberately not written on this path, so a retry re-runs the
  # remaining dependency install/build/restart steps below.
  restore_service_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restoring configuration and restarting service!"
      if [[ "${backup_valid}" -eq 1 ]]; then
        cp /opt/voidauth_env_backup /etc/voidauth/voidauth.env 2>/dev/null || true
        chmod 600 /etc/voidauth/voidauth.env 2>/dev/null || true
      fi
      systemctl start voidauth 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_service_on_failure EXIT

  msg_info "Checking for Updates"
  cd /opt/voidauth || exit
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

  msg_info "Stopping Service"
  systemctl stop voidauth
  service_stopped=1
  msg_ok "Stopped Service"

  msg_info "Backing up Configuration"
  if ! cp /etc/voidauth/voidauth.env /opt/voidauth_env_backup; then
    # Abort before checkout/dependency changes; the EXIT handler restarts
    # the service with the untouched env (backup_valid stays 0).
    msg_error "Failed to back up configuration; update aborted"
    exit 1
  fi
  backup_valid=1
  msg_ok "Backed up Configuration"

  if [[ "${CURRENT_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_info "Updating ${APP} to ${LATEST_TAG}"
    cd /opt/voidauth || exit
    # -f discards tracked files the runtime regenerates in place (theme);
    # untracked/ignored state (config/, db/, node_modules/, dist/) is kept.
    $STD git checkout -f "${LATEST_TAG}" || exit 1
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
  cd /opt/voidauth || exit
  $STD npm ci --no-audit --no-fund || exit 1
  cd /opt/voidauth/frontend || exit
  $STD npm ci --no-audit --no-fund || exit 1
  msg_ok "Installed Dependencies"

  msg_info "Building Backend"
  cd /opt/voidauth || exit
  $STD npm run server:build || exit 1
  msg_ok "Built Backend"

  msg_info "Building Frontend"
  cd /opt/voidauth/frontend || exit
  $STD npm run build || exit 1
  msg_ok "Built Frontend"

  msg_info "Restoring Configuration"
  if [[ "${backup_valid}" -eq 1 ]]; then
    if ! cp /opt/voidauth_env_backup /etc/voidauth/voidauth.env; then
      # Retain the backup and skip the completion marker: the EXIT handler
      # restarts the service, and a retry must re-run the update rather
      # than report "No update required" with configuration unrestored.
      backup_valid=0
      msg_error "Failed to restore configuration; backup retained at /opt/voidauth_env_backup"
      exit 1
    fi
    chmod 600 /etc/voidauth/voidauth.env
    rm -f /opt/voidauth_env_backup
    backup_valid=0
  fi
  $STD chown -R voidauth:voidauth /opt/voidauth || exit 1
  msg_ok "Restored Configuration"

  msg_info "Starting Service"
  systemctl start voidauth || exit 1
  service_stopped=0
  msg_ok "Started Service"

  # Only a fully successful build + restart counts as updated.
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
echo -e "${INFO}${YW} APP_URL defaults to that URL; set it to your external https:// URL in /etc/voidauth/voidauth.env if you proxy VoidAuth:${CL}"
echo -e "${TAB}sed -i 's|^APP_URL=.*|APP_URL=https://auth.YOURDOMAIN|' /etc/voidauth/voidauth.env && systemctl restart voidauth${CL}"
echo -e "${INFO}${YW} First-run admin password-reset link (inside the LXC):${CL}"
echo -e "${TAB}journalctl -u voidauth | grep -A4 'Password reset link'${CL}"
