#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/leepeuker/movary

APP="Movary"
var_tags="${var_tags:-media;movies;tracking}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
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

  if [[ ! -d /opt/movary/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Completion marker: recorded only after dependencies, migrations and
  # service restarts succeed. A checkout alone must never count as a
  # completed update: if composer install or a migration fails after
  # checkout, HEAD already points at the new tag, so comparing HEAD alone
  # would make a retry wrongly report "No update required" and leave the
  # services stopped.
  local version_marker="/opt/movary/.installed-version"
  local services_stopped=0
  # Only a backup whose copy completed in this attempt may be restored
  # from; a failed copy must never overwrite the intact .env/storage.
  local backup_valid=0

  # On any failure after the services were stopped, restore the backed-up
  # configuration and restart the services (with whatever code is on
  # disk) so a failed update preserves availability. The marker is
  # deliberately not written on this path, so a retry re-runs the
  # remaining steps below.
  restore_services_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${services_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restoring configuration and restarting services!"
      if [[ "${backup_valid}" -eq 1 ]]; then
        cp /opt/movary_env_backup /opt/movary/.env 2>/dev/null || true
        rm -rf /opt/movary/storage
        cp -r /opt/movary_storage_backup /opt/movary/storage 2>/dev/null || true
      fi
      systemctl start movary 2>/dev/null || true
      systemctl restart nginx php8.6-fpm 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_services_on_failure EXIT

  msg_info "Checking for Updates"
  cd /opt/movary || exit
  CURRENT_COMMIT=$(git rev-parse HEAD)
  $STD git fetch --tags --quiet origin
  LATEST_TAG=$(git tag --list '[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -n 1)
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
  systemctl stop movary
  services_stopped=1
  systemctl stop nginx
  msg_ok "Stopped Services"

  msg_info "Backing up Data"
  # Upstream: back up the database and storage before updating. .env
  # carries the stable APPLICATION_SECRET, which must never change.
  cp /opt/movary/.env /opt/movary_env_backup && cp -r /opt/movary/storage /opt/movary_storage_backup && backup_valid=1
  msg_ok "Backed up Data"

  msg_info "Updating ${APP} to ${LATEST_TAG}"
  # A shallow --depth 1 clone cannot checkout an older tag; fetch it fully.
  $STD git fetch --quiet origin "refs/tags/${LATEST_TAG}:refs/tags/${LATEST_TAG}"
  $STD git checkout --quiet "${LATEST_TAG}"
  msg_ok "Updated ${APP} to ${LATEST_TAG}"

  msg_info "Restoring Data"
  if [[ "${backup_valid}" -eq 1 ]]; then
    cp /opt/movary_env_backup /opt/movary/.env
    rm -rf /opt/movary/storage
    cp -r /opt/movary_storage_backup /opt/movary/storage
  fi
  rm -rf /opt/movary_storage_backup /opt/movary_env_backup
  msg_ok "Restored Data"

  msg_info "Installing Dependencies"
  cd /opt/movary || exit
  $STD composer install --no-dev --no-interaction --no-progress --prefer-dist
  msg_ok "Installed Dependencies"

  msg_info "Running Database Migrations"
  $STD php bin/console.php database:migration:migrate
  $STD php bin/console.php storage:link
  $STD chown -R www-data:www-data /opt/movary/storage
  msg_ok "Ran Database Migrations"

  msg_info "Starting Services"
  systemctl start movary
  systemctl restart nginx php8.6-fpm
  msg_ok "Started Services"

  # Record completion only now that every step above succeeded.
  printf '%s\n' "${LATEST_TAG}" >/opt/movary/.installed-version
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
echo -e "${INFO}${YW} The first account becomes the administrator. Add your TMDB API key under Settings after sign-in.${CL}"
