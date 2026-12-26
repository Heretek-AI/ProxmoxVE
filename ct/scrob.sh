#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ellite/scrob | https://scrob.app/

APP="Scrob"
var_tags="${var_tags:-media;tracking;jellyfin;plex}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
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

  if [[ ! -d /opt/scrob/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Completion marker: recorded only after dependencies, the frontend
  # build, configuration restore, and service (re)start all succeed. A
  # checkout alone must never count as a completed update: if the dep
  # install or frontend build fails after checkout, HEAD already points
  # at the new tag, so comparing HEAD alone would make a retry wrongly
  # report "No update required" and leave the services stopped.
  local version_marker="/opt/scrob/.installed-version"
  local services_stopped=0
  # Only a backup copy that completed in this attempt may be restored
  # from; a failed/partial backup must never overwrite the intact .env.
  local backup_valid=0

  # On any failure after the services were stopped, restore the backed-up
  # configuration and restart the services (with whatever code is on
  # disk) so a failed update preserves availability. The marker is
  # deliberately not written on this path, so a retry re-runs the
  # remaining dependency install/build/restart steps below.
  restore_services_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${services_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restoring configuration and restarting services!"
      if [[ "${backup_valid}" -eq 1 ]]; then
        cp /opt/scrob_env_backup /opt/scrob/.env 2>/dev/null || true
      fi
      systemctl start scrob-backend scrob-frontend 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_services_on_failure EXIT

  msg_info "Checking for Updates"
  cd /opt/scrob || exit
  # This updater runs as root but the checkout is owned by the scrob
  # user; without safe.directory Git refuses the repo as dubious
  # ownership before the services are ever stopped. Set it here too so
  # installs made before the installer registered it self-heal.
  # --add only when absent: the replacing form alone destroys any other
  # safe.directory entries (and fails outright with two or more),
  # silently leaving the checkout unregistered.
  if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/scrob; then
    git config --system --add safe.directory /opt/scrob 2>/dev/null || true
  fi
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
  systemctl stop scrob-frontend scrob-backend
  services_stopped=1
  msg_ok "Stopped Services"

  msg_info "Backing up Configuration"
  if ! cp /opt/scrob/.env /opt/scrob_env_backup; then
    # Abort before checkout/dependency changes; the EXIT handler restarts
    # the services with the untouched .env (backup_valid stays 0).
    msg_error "Failed to back up configuration; update aborted"
    exit 1
  fi
  backup_valid=1
  msg_ok "Backed up Configuration"

  if [[ "${CURRENT_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_info "Updating ${APP} to ${LATEST_TAG}"
    cd /opt/scrob || exit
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

  msg_info "Installing Backend Dependencies"
  export UV_PYTHON_INSTALL_DIR="/opt/uv-python"
  cd /opt/scrob/backend || exit
  $STD uv sync --frozen --no-dev --python 3.12 || exit 1
  msg_ok "Installed Backend Dependencies"

  msg_info "Building Frontend"
  cd /opt/scrob/frontend || exit
  $STD npm ci --ignore-scripts --no-audit --no-fund || exit 1
  $STD npm run build || exit 1
  $STD npm prune --omit=dev || exit 1
  msg_ok "Built Frontend"

  msg_info "Restoring Configuration"
  # Combined backup-valid and copy-success checks into one condition so
  # the nested if does not need a second level. On copy failure the
  # backup is retained and no completion marker is written: the EXIT
  # handler restarts the services, and a retry must re-run the update
  # rather than report "No update required" with configuration
  # unrestored.
  if [[ "${backup_valid}" -eq 1 ]] && ! cp /opt/scrob_env_backup /opt/scrob/.env; then
    backup_valid=0
    msg_error "Failed to restore configuration; backup retained at /opt/scrob_env_backup"
    exit 1
  elif [[ "${backup_valid}" -eq 1 ]]; then
    rm -f /opt/scrob_env_backup
    backup_valid=0
  fi
  chown -R scrob:scrob /opt/scrob || exit 1
  msg_ok "Restored Configuration"

  msg_info "Starting Services"
  systemctl start scrob-backend scrob-frontend || exit 1
  services_stopped=0
  msg_ok "Started Services"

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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7330${CL}"
echo -e "${INFO}${YW} First-run setup token for the admin account (inside the LXC):${CL}"
echo -e "${TAB}cat /opt/scrob/backend/data/setup-token${CL}"
