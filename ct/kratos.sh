#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ory.com/kratos | https://github.com/ory/kratos

APP="Kratos"
var_tags="${var_tags:-identity;authentication;ory}"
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

function kratos_restore_version_stamp() {
  # $1 = whether $HOME/.kratos existed before the attempt, $2 = its content.
  if [[ "$1" == 1 ]]; then
    printf '%s\n' "$2" >"${HOME}/.kratos"
  else
    rm -f "${HOME}/.kratos"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/kratos/kratos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # tools.func check_for_gh_release/fetch_and_deploy_gh_release track the
  # installed version in $HOME/.kratos. fetch_and_deploy_gh_release writes
  # the new stamp as soon as it deploys to the staging dir, so save the
  # previous stamp and restore it on any post-stage failure: otherwise the
  # checker would report "no update" on retry and skip the migration.
  local _kratos_prev_stamp="" _kratos_stamp_existed=0
  local _kratos_backup_prefix="/opt/${NSAPP:-kratos}.backup"
  local _kratos_backup_store=""
  if [[ -f "${HOME}/.kratos" ]]; then
    _kratos_prev_stamp="$(<"${HOME}/.kratos")"
    _kratos_stamp_existed=1
  fi
  # Fresh snapshot per attempt, kept separate from any previous failed
  # attempt's snapshot: do NOT delete an earlier recovery snapshot here.
  # If this attempt then fails while downloading (before a new snapshot
  # is taken), the earlier snapshot must still exist for manual recovery.
  # The attempt store below is created with mktemp after the service
  # stops, and only that store is discarded on success.

  if check_for_gh_release "kratos" "ory/kratos"; then
    # Stage BEFORE stopping the service: deploy into a temp dir and
    # smoke-test the staged binary while the old version keeps serving,
    # so a transient download failure leaves Kratos running untouched.
    local _kratos_stage
    _kratos_stage="$(mktemp -d)"
    msg_info "Updating Kratos to ${CHECK_UPDATE_RELEASE}"
    if ! fetch_and_deploy_gh_release "kratos" "ory/kratos" "prebuild" "${CHECK_UPDATE_RELEASE}" "${_kratos_stage}" "kratos_*_linux_sqlite_$(arch_resolve "64bit" "arm64").tar.gz"; then
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      rm -rf "${_kratos_stage}"
      msg_error "Failed to download/deploy Kratos ${CHECK_UPDATE_RELEASE}; service left running on previous version"
      exit 1
    fi
    if [[ ! -x "${_kratos_stage}/kratos" ]] || ! "${_kratos_stage}/kratos" --help >/dev/null 2>&1; then
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      rm -rf "${_kratos_stage}"
      msg_error "Staged Kratos binary does not run; service left running on previous version"
      exit 1
    fi
    msg_ok "Staged Kratos binary"

    msg_info "Stopping Service"
    if ! systemctl stop kratos; then
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      rm -rf "${_kratos_stage}"
      msg_error "Failed to stop Kratos before update; aborting"
      exit 1
    fi
    msg_ok "Stopped Service"

    # Fresh snapshot with the service stopped (consistent DB copy), in a
    # new mktemp store separate from any previous failed attempt's
    # snapshot. The binary-only deployment never replaces /etc/kratos or
    # /var/lib/kratos, so this backup is a safety net only: this attempt's
    # store is discarded after a successful update, never restored over
    # current data on the success path, and earlier failed snapshots are
    # left in place for manual recovery.
    msg_info "Backing up Configuration and Data"
    # Guard the mktemp: under errexit a bare failing assignment would exit
    # right here with Kratos stopped and the new version stamp already
    # written by staging, so the retry would report "no update" and never
    # restart the service. Allocation failure must take the same recovery
    # branch as the copy failures below.
    if ! _kratos_backup_store="$(mktemp -d "${_kratos_backup_prefix}.XXXXXXXX")"; then
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      msg_error "Failed to allocate Kratos backup directory; restarting Kratos on the previous version"
      systemctl start kratos || true
      rm -rf "${_kratos_stage}"
      exit 1
    fi
    if ! mkdir -p "${_kratos_backup_store}/etc" "${_kratos_backup_store}/var" ||
      ! cp -a /etc/kratos "${_kratos_backup_store}/etc/kratos" ||
      ! cp -a /var/lib/kratos "${_kratos_backup_store}/var/kratos"; then
      # Staging already wrote the new version stamp: restore the previous
      # stamp so a retry re-runs the update instead of reporting no update.
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      msg_error "Backup failed; restarting Kratos on the previous version"
      systemctl start kratos || true
      rm -rf "${_kratos_stage}" "${_kratos_backup_store}"
      exit 1
    fi
    msg_ok "Backed up Configuration and Data"

    if ! install -m 0755 "${_kratos_stage}/kratos" /opt/kratos/kratos.new ||
      ! mv -f /opt/kratos/kratos.new /opt/kratos/kratos; then
      # Staging already wrote the new version stamp: restore the previous
      # stamp so a retry re-runs the update instead of reporting no update.
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      msg_error "Failed to install updated Kratos binary; restarting previous version (backup kept at ${_kratos_backup_store})"
      systemctl start kratos || true
      rm -rf "${_kratos_stage}"
      exit 1
    fi
    rm -rf "${_kratos_stage}"
    msg_ok "Updated Kratos binary"

    msg_info "Migrating Database"
    if ! runuser -u kratos -- /opt/kratos/kratos migrate sql -e --yes -c /etc/kratos/kratos.yaml; then
      # Migration failure is NOT the safe-restart case (the new binary is
      # already in place): stay stopped, restore the version stamp so a
      # retry re-runs the update, and keep the fresh pre-update backup.
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      msg_error "Kratos database migration failed; backup kept at ${_kratos_backup_store} - rerun the update to retry"
      exit 1
    fi
    msg_ok "Migrated Database"

    msg_info "Starting Service"
    if ! systemctl start kratos; then
      kratos_restore_version_stamp "${_kratos_stamp_existed}" "${_kratos_prev_stamp}"
      msg_error "Failed to start Kratos after update (backup kept at ${_kratos_backup_store}); check: journalctl -u kratos"
      exit 1
    fi
    msg_ok "Started Service"

    rm -rf "${_kratos_backup_store}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URLs:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Public API: http://${IP}:4433/health/ready${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Admin API:  loopback only inside the container (127.0.0.1:4434; reach via ssh -L)${CL}"
