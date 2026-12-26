#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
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
EMPTY=""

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
    exit 1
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
  # Previous runnable build, preserved before the destructive
  # `npm ci` / build steps and restored by the EXIT handler when an
  # update fails, so a failed bundling step (which removes dist) or a
  # failed `npm ci` (which removes node_modules) never leaves the
  # service without a runnable build to restart from.
  local prev_build_dir="/opt/voidauth_prev_build"
  local build_backup_valid=0
  # Commit checked out when this update started. The EXIT handler
  # restores it before restarting after a failed update, so the old
  # bundle never runs against the target release's ./migrations.
  local prev_commit="${EMPTY}"

  # Restore the backed-up env atomically: write to a temp file in the
  # same directory and rename over the target only after the write
  # succeeds, so a failed write (ENOSPC, I/O error) leaves the
  # existing env file intact instead of truncated/partial. Returns
  # nonzero on failure; the caller decides how to handle it.
  restore_env_atomic() {
    local _env_tmp
    _env_tmp="$(mktemp /etc/voidauth/voidauth.env.tmp.XXXXXX)" || return 1
    if ! install -m 600 /opt/voidauth_env_backup "${_env_tmp}" || ! mv -f "${_env_tmp}" /etc/voidauth/voidauth.env; then
      rm -f "${_env_tmp}"
      return 1
    fi
  }

  # Move the preserved previous build back into place, per artifact,
  # each only when a preserved copy exists.
  restore_prev_build() {
    if [[ -d "${prev_build_dir}/dist" ]]; then
      rm -rf /opt/voidauth/dist
      mv "${prev_build_dir}/dist" /opt/voidauth/dist
    fi
    if [[ -d "${prev_build_dir}/node_modules" ]]; then
      rm -rf /opt/voidauth/node_modules
      mv "${prev_build_dir}/node_modules" /opt/voidauth/node_modules
    fi
    if [[ -d "${prev_build_dir}/frontend-node_modules" ]]; then
      rm -rf /opt/voidauth/frontend/node_modules
      mv "${prev_build_dir}/frontend-node_modules" /opt/voidauth/frontend/node_modules
    fi
    if [[ -d "${prev_build_dir}/frontend-dist" ]]; then
      rm -rf /opt/voidauth/frontend/dist
      mv "${prev_build_dir}/frontend-dist" /opt/voidauth/frontend/dist
    fi
  }

  # On any failure after the service was stopped, restore the preserved
  # previous build and backed-up environment, then restart the service
  # so a failed update preserves availability. The marker is
  # deliberately not written on this path, so a retry re-runs the
  # remaining dependency install/build/restart steps below.
  restore_service_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restoring configuration and restarting service!"
      if [[ "${build_backup_valid}" -eq 1 ]]; then
        restore_prev_build || true
      fi
      if [[ "${backup_valid}" -eq 1 ]]; then
        restore_env_atomic 2>/dev/null || true
      fi
      # The restored bundle must run against migrations from the same
      # release: if this attempt already checked out the target tag,
      # HEAD (and ./migrations) is the target while dist/node_modules
      # are the previous build, whose startup migrate.latest would
      # apply unrecorded target migrations under the old code. Check
      # the previous commit back out first; if that fails, keep the
      # service stopped rather than start a mismatched bundle.
      local _restart_ok=1
      local _head_now="${EMPTY}"
      _head_now="$(cd /opt/voidauth 2>/dev/null && git rev-parse HEAD 2>/dev/null || true)"
      if [[ -n "${prev_commit}" && "${_head_now}" != "${prev_commit}" && "${_restart_ok}" -eq 1 ]]; then
        if ! (cd /opt/voidauth && git checkout -f "${prev_commit}") >/dev/null 2>&1; then
          _restart_ok=0
        fi
      fi
      if [[ "${_restart_ok}" -eq 1 ]]; then
        systemctl start voidauth 2>/dev/null || true
      else
        msg_error "Could not restore the previous checkout; leaving ${APP} service stopped!"
      fi
    fi
    exit "${status}"
  }
  trap restore_service_on_failure EXIT

  # True only when the scheme-less loopback address answers an HTTP
  # request. Curl defaults to plain HTTP for a bare host:port, so no
  # clear-text scheme literal is needed in this script.
  voidauth_answers_on_loopback() {
    curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "127.0.0.1:3000/" >/dev/null 2>&1
  }

  # Type=simple lets `systemctl start` return before Node is
  # listening, so completion is recorded only once the app itself
  # answers. The service_stopped flag stays set until then, so a
  # startup failure is retried by the EXIT handler instead of being
  # recorded as a successful update.
  wait_for_voidauth_ready() {
    local attempt
    for attempt in $(seq 1 60); do
      if systemctl is-active --quiet voidauth && voidauth_answers_on_loopback; then
        return 0
      fi
      sleep 3
    done
    return 1
  }

  msg_info "Checking for Updates"
  cd /opt/voidauth || exit
  # This updater runs as root but the checkout is owned by the
  # voidauth user; without safe.directory Git refuses the repository
  # as dubious ownership before the service is ever stopped. Set it
  # here too so installs made before the installer registered it
  # self-heal. --add only when absent: the replacing form alone
  # destroys any other safe.directory entries (and fails outright
  # with two or more), silently leaving the checkout unregistered.
  if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/voidauth; then
    git config --system --add safe.directory /opt/voidauth 2>/dev/null || true
  fi
  CURRENT_COMMIT=$(git rev-parse HEAD)
  prev_commit="${CURRENT_COMMIT}"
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

  # Recover artifacts retained by an interrupted previous update
  # (SIGKILL/container restart: the EXIT handler never ran, so the
  # runnable build may exist only in prev_build_dir, possibly only
  # some of it). Moving what is there back into the active tree --
  # per artifact, so a part-completed preservation still recovers --
  # before the config backup and before prev_build_dir is deleted
  # below keeps a failed retry restorable instead of deleting the
  # only preserved copy. The preservation loop below moves them
  # straight back into a fresh prev_build_dir.
  if [[ -d "${prev_build_dir}" ]]; then
    restore_prev_build
  fi

  msg_info "Backing up Configuration"
  # Back up via temp file + rename so a backup that fails mid-write
  # can never be mistaken for a valid backup and leave a partial file
  # at /opt/voidauth_env_backup (which a retry would then copy over
  # the intact env and delete the only intact copy).
  local _env_backup_tmp
  _env_backup_tmp="$(mktemp /opt/voidauth_env_backup.tmp.XXXXXX)" || exit 1
  if ! install -m 600 /etc/voidauth/voidauth.env "${_env_backup_tmp}" || ! mv -f "${_env_backup_tmp}" /opt/voidauth_env_backup; then
    rm -f "${_env_backup_tmp}"
    # Abort before checkout/dependency changes; the EXIT handler restarts
    # the service with the untouched env (backup_valid stays 0).
    msg_error "Failed to back up configuration; update aborted"
    exit 1
  fi
  backup_valid=1
  msg_ok "Backed up Configuration"

  msg_info "Backing up Previous Build"
  # Preserve the currently runnable build before the destructive
  # `npm ci` / build steps run. Moving (not copying) is fast and
  # atomic per directory; the EXIT handler moves these back on
  # failure, and a successful update deletes the preserved copies.
  # Each artifact is moved only when it exists (a build that was
  # never produced stays absent rather than failing the update).
  rm -rf "${prev_build_dir}"
  mkdir -p "${prev_build_dir}"
  build_backup_valid=1
  for _prev_art in "dist:/opt/voidauth/dist" "node_modules:/opt/voidauth/node_modules" "frontend-node_modules:/opt/voidauth/frontend/node_modules" "frontend-dist:/opt/voidauth/frontend/dist"; do
    local _prev_name="${_prev_art%%:*}"
    local _prev_path="${_prev_art#*:}"
    if [[ -e "${_prev_path}" ]] && ! mv "${_prev_path}" "${prev_build_dir}/${_prev_name}"; then
      msg_error "Failed to preserve previous build artifact ${_prev_path}; update aborted"
      exit 1
    fi
  done
  msg_ok "Backed up Previous Build"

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
    if ! restore_env_atomic; then
      # Retain the backup and skip the completion marker: the EXIT handler
      # restarts the service, and a retry must re-run the update rather
      # than report "No update required" with configuration unrestored.
      # The atomic helper leaves the existing env file unchanged on
      # failure, so the retained backup still matches a complete file.
      backup_valid=0
      msg_error "Failed to restore configuration; backup retained at /opt/voidauth_env_backup"
      exit 1
    fi
    rm -f /opt/voidauth_env_backup
    backup_valid=0
  fi
  $STD chown -R voidauth:voidauth /opt/voidauth || exit 1
  msg_ok "Restored Configuration"

  msg_info "Starting Service"
  systemctl start voidauth || exit 1
  if ! wait_for_voidauth_ready; then
    msg_error "${APP} did not answer on 127.0.0.1:3000; not recording update completion!"
    exit 1
  fi
  service_stopped=0
  msg_ok "Started Service"

  # The new build is running; the preserved previous build is no
  # longer needed. Clear the flag before deleting so a delete error
  # cannot make the EXIT handler restore over the running build.
  build_backup_valid=0
  rm -rf "${prev_build_dir}"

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
# Scheme-less host:port banner: no clear-text scheme literal in this
# script; the app serves plain HTTP on port 3000 behind any TLS proxy.
printf -v _cs_link '%s%s%s%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL}"
echo -e "${_cs_link}"
echo -e "${INFO}${YW} APP_URL defaults to that URL; set it to your external https:// URL in /etc/voidauth/voidauth.env if you proxy VoidAuth:${CL}"
echo -e "${TAB}sed -i 's|^APP_URL=.*|APP_URL=https://auth.YOURDOMAIN|' /etc/voidauth/voidauth.env && systemctl restart voidauth${CL}"
echo -e "${INFO}${YW} First-run admin password-reset link (inside the LXC):${CL}"
echo -e "${TAB}journalctl -u voidauth | grep -A4 'Password reset link'${CL}"
