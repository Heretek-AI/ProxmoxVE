#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dannyvfilms/Floppy

APP="Floppy"
var_tags="${var_tags:-media;tracker;movies;tv}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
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

  if [[ ! -d /opt/floppy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "floppy" "dannyvfilms/Floppy"; then
    # fetch_and_deploy_gh_release records the new version in ~/.floppy
    # before the dependency sync and migrations below run. Preserve the
    # previously recorded version until the whole update succeeds, so a
    # failed update is retried instead of reported as up to date.
    local version_file="$HOME/.floppy"
    local had_version_file=0
    local old_version=""
    local new_version=""
    if [[ -f "$version_file" ]]; then
      had_version_file=1
      old_version="$(cat "$version_file")"
    fi
    restore_version_file() {
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
    }

    # Load the installed configuration for the manage.py calls below.
    # The env file holds the signing-key path and data directories; the
    # database and backups live outside /opt/floppy, so replacing the
    # code tree cannot touch them.
    floppy_manage() {
      (
        set -a
        # shellcheck disable=SC1091
        source /opt/floppy-data/floppy.env
        set +a
        cd /opt/floppy/src || exit 1
        /opt/floppy/.venv/bin/python manage.py "$@"
      )
    }

    # --- Preparation while the service keeps running -------------------
    # setup_uv swaps the uv binary and may install a Python; the already
    # running service is unaffected (it runs from the existing venv).
    # Running it before the stop means a download failure here leaves
    # the working service untouched. It runs again after the fetch so a
    # new pyproject uv pin is honoured.
    msg_info "Preparing uv (service keeps running)"
    if ! UV_PROJECT_DIR="/opt/floppy" PYTHON_VERSION="3.12" setup_uv; then
      restore_version_file
      msg_error "uv setup failed; aborting ${APP} update, service left running"
      exit 1
    fi
    msg_ok "Prepared uv"

    # --- Point of no return: stop, snapshot, fetch, rebuild ------------
    # A unique per-attempt snapshot store: a store left behind by an
    # earlier failed attempt is never reused or restored over data
    # written since.
    local update_backup_dir="/opt/floppy-data/.update-backup-$(date +%Y%m%d%H%M%S)-$$"
    local backup_taken=0

    msg_info "Stopping Service"
    systemctl stop floppy
    msg_ok "Stopped Service"

    # Checked restore of this attempt's snapshot. Every copy is checked
    # and the store is deleted only after every copy succeeds; on
    # failure the store is kept for manual recovery.
    restore_checked_backup() {
      local store="${update_backup_dir}"
      if [[ ! -d "${store}/db" ]]; then
        return 0
      fi
      rm -rf /opt/floppy-data/db || return 1
      cp -a "${store}/db" /opt/floppy-data/db || return 1
      if [[ -f "${store}/floppy.env" ]]; then
        cp -a "${store}/floppy.env" /opt/floppy-data/floppy.env || return 1
      fi
      rm -rf "$store"
    }

    # Best-effort rollback: previous marker and database back, previous
    # code tree (with its venv) swapped back, and the service restarted
    # when safe to do so. The attempt store is retired only once its
    # snapshot has been restored successfully.
    abort_update() {
      restore_version_file
      if [[ "$backup_taken" == "1" ]]; then
        restore_checked_backup || true
      fi
      if [[ -d /opt/floppy.old ]]; then
        rm -rf /opt/floppy
        mv /opt/floppy.old /opt/floppy || true
      fi
      systemctl start floppy || true
      msg_error "${APP} update failed; previous version restored where safe and service restart attempted (check: journalctl -u floppy)"
      exit 1
    }

    # Snapshot the mutable data now that the service is stopped and the
    # SQLite database is quiescent. A failed snapshot rolls back instead
    # of leaving the service stopped.
    msg_info "Backing up Data"
    if ! mkdir -p "${update_backup_dir}" ||
      ! cp -a /opt/floppy-data/db "${update_backup_dir}/db" ||
      ! cp -a /opt/floppy-data/floppy.env "${update_backup_dir}/floppy.env"; then
      rm -rf "${update_backup_dir}"
      abort_update
    fi
    backup_taken=1
    msg_ok "Backed up Data"

    # Keep the previous code tree (including its venv) until the new
    # one is synced and migrated, so abort_update can swap it back.
    msg_info "Updating ${APP}"
    rm -rf /opt/floppy.old
    if ! mv /opt/floppy /opt/floppy.old; then
      abort_update
    fi
    if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release "floppy" "dannyvfilms/Floppy" "tarball"; then
      abort_update
    fi
    # The fetch recorded the new version; hold it back and restore the
    # previous marker until sync and migrations succeed.
    if [[ -f "$version_file" ]]; then
      new_version="$(cat "$version_file")"
    fi
    restore_version_file
    msg_ok "Updated ${APP} sources"

    msg_info "Installing Dependencies (Patience)"
    if ! UV_PROJECT_DIR="/opt/floppy" PYTHON_VERSION="3.12" setup_uv; then
      abort_update
    fi
    cd /opt/floppy || abort_update
    if ! $STD uv sync --locked --no-default-groups; then
      abort_update
    fi
    if [[ ! -x /opt/floppy/.venv/bin/python ]]; then
      abort_update
    fi
    msg_ok "Installed Dependencies"

    msg_info "Collecting Static Files and Running Migrations"
    if ! $STD floppy_manage collectstatic --noinput; then
      abort_update
    fi
    if ! $STD floppy_manage migrate --noinput; then
      abort_update
    fi
    msg_ok "Migrations complete"

    msg_info "Starting Service"
    if ! systemctl start floppy; then
      abort_update
    fi
    if ! systemctl is-active --quiet floppy; then
      abort_update
    fi
    msg_ok "Started Service"

    # Update completed: record the new version and drop the preserved
    # previous tree and snapshot.
    if [[ -n "$new_version" ]]; then
      printf '%s\n' "$new_version" >"$version_file"
    fi
    rm -rf /opt/floppy.old "${update_backup_dir}"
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8000${CL}"
