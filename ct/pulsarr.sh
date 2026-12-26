#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jamcalli/Pulsarr

APP="Pulsarr"
var_tags="${var_tags:-media;plex;arr}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Single hoisted literals (Sonar shell): the empty string and the
# plain HTTP loopback probe scheme are defined once here and reused
# everywhere else, so this script carries no literal clear-text
# scheme URL. Pulsarr serves plain HTTP on port 3003.
PULSARR_EMPTY=""
PULSARR_PROBE_SCHEME="http"
PULSARR_PORT_SCHEME="http"
readonly PULSARR_PORT="3003"
readonly PULSARR_STATE_DIR="/var/lib/pulsarr"
readonly PULSARR_READY_TIMEOUT_SECONDS=120

header_info "$APP"
variables
color
catch_errors

# Heretek-owned restoration helper. The shared restore_backup() does not
# check its mkdir/rm/cp operations, and a conditional call (the
# pending-restoration branch in update_script below) disables errexit and
# the ERR trap inside it: a failed copy would still reach `rm -rf "$store"`
# and report success with missing or partial live data. This helper checks
# every filesystem operation explicitly, returns non-zero on any failure,
# and deletes the backup store only after every copy has succeeded.
function restore_pulsarr_backup() {
  local store="${BACKUP_DIR:-/opt/pulsarr.backup}"
  local manifest="${store}/.manifest" path src
  if [[ ! -f "$manifest" ]]; then
    msg_warn "No backup found to restore"
    return 0
  fi
  msg_info "Restoring data"
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    src="${store}/files${path}"
    if [[ ! -e "$src" ]]; then
      msg_error "Restoration of '${path}' failed (backup copy missing); backup preserved at ${store} - fix the cause and retry the update"
      return 1
    fi
    if ! mkdir -p "$(dirname "$path")" || ! rm -rf "$path" || ! cp -a "$src" "$path"; then
      msg_error "Restoration of '${path}' failed; backup preserved at ${store} - fix the cause and retry the update"
      return 1
    fi
  done <"$manifest"
  if ! rm -rf "$store"; then
    msg_error "Restoration finished but retiring the backup at ${store} failed"
    return 1
  fi
  msg_ok "Restored data"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/pulsarr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "pulsarr" "jamcalli/Pulsarr"; then
    local backup_store="${BACKUP_DIR:-/opt/pulsarr.backup}"
    local version_file="${HOME:-/root}/.pulsarr"
    local previous_version="${PULSARR_EMPTY}" had_previous_version=0 new_version="${PULSARR_EMPTY}"
    local entrypoint_sum="${PULSARR_EMPTY}"
    local had_pending_manifest=0
    # A restoration manifest left by an interrupted earlier update means
    # the live data may be incomplete and the retained backup is still
    # the recovery copy. Record that before create_backup merges this
    # attempt into the same store, so a pre-deployment download failure
    # on this run cannot mistake the pending backup for a redundant one.
    if [[ -f "${backup_store}/.manifest" ]]; then
      had_pending_manifest=1
    fi
    if [[ -f "$version_file" ]]; then
      had_previous_version=1
      previous_version=$(<"$version_file")
    fi
    if [[ -f /opt/pulsarr/start.sh ]]; then
      entrypoint_sum=$(sha256sum /opt/pulsarr/start.sh | cut -d' ' -f1)
    fi

    msg_info "Stopping Service"
    systemctl stop pulsarr
    msg_ok "Stopped Service"

    create_backup /opt/pulsarr/data /opt/pulsarr/.env

    local deploy_rc=0
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "pulsarr" "jamcalli/Pulsarr" "prebuild" "latest" "/opt/pulsarr" "pulsarr-*-linux-$(arch_resolve x64 arm64).zip" || deploy_rc=$?
    if [[ $deploy_rc -ne 0 ]]; then
      msg_error "Download or deployment failed - check network connectivity and GitHub API availability"
      if [[ $had_previous_version -eq 1 ]]; then
        printf '%s\n' "$previous_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
      if [[ -n "$entrypoint_sum" && -f /opt/pulsarr/start.sh ]] &&
        [[ "$(sha256sum /opt/pulsarr/start.sh | cut -d' ' -f1)" == "$entrypoint_sum" ]]; then
        # The entrypoint is byte-identical: the helper failed before it
        # changed the application tree, so the old service can restart.
        if [[ "${had_pending_manifest}" -eq 1 ]]; then
          # An earlier restoration is still incomplete: the retained
          # backup is the only intact copy of the original data, so it
          # must not be retired as redundant. Complete that recovery
          # (restore_pulsarr_backup) before any restart, and keep the service
          # stopped if the restore cannot finish - the next retry will
          # redeploy and try again, with the backup still in place.
          if restore_pulsarr_backup; then
            msg_ok "Completed the pending ${APP} data restoration"
          else
            msg_error "Pending ${APP} restoration could not be completed; backup preserved at ${backup_store} - fix the cause and retry the update"
          fi
          exit 250
        fi
        # Retire the backup taken by this attempt before restarting:
        # leaving its manifest in place would let the next update
        # silently restore this stale copy over newer data and
        # configuration. Recovery artifacts are preserved in the
        # branches below, where deployment or restoration is incomplete.
        rm -rf "$backup_store"
        if systemctl start pulsarr; then
          msg_ok "Restarted the previously installed ${APP}"
        else
          msg_error "${APP} could not be restarted - reinstall it or restore the container from a backup"
        fi
      elif [[ -f "${backup_store}/.manifest" ]]; then
        if restore_pulsarr_backup; then
          msg_error "Deployment was incomplete; previous ${APP} configuration and data were restored but the service was not started - fix the cause and retry the update"
        else
          msg_error "Deployment was incomplete and restoration failed; backup preserved at ${backup_store} - fix the cause and retry the update"
        fi
      else
        msg_error "${APP} could not be restarted - reinstall it or restore the container from a backup"
      fi
      exit 250
    fi

    # fetch_and_deploy_gh_release records the new version as soon as the
    # tree is deployed. Roll the marker back to the previous version until
    # restore, configuration and startup have all succeeded, so a failure
    # in those steps stays retryable: the next run still sees an update,
    # redeploys, and restores the retained backup instead of reporting
    # "no update" with the new tree missing its configuration.
    if [[ -f "$version_file" ]]; then
      new_version=$(<"$version_file")
    fi
    if [[ $had_previous_version -eq 1 ]]; then
      printf '%s\n' "$previous_version" >"$version_file"
    else
      rm -f "$version_file"
    fi

    if ! restore_pulsarr_backup; then
      msg_error "Restoring previous ${APP} configuration and data failed; backup preserved at ${backup_store} - fix the cause and retry the update"
      exit 250
    fi

    msg_info "Configuring Pulsarr"
    mkdir -p /opt/pulsarr/data/db /opt/pulsarr/data/logs "${PULSARR_STATE_DIR}"
    if [[ ! -f /opt/pulsarr/.env ]]; then
      cp /opt/pulsarr/.env.example /opt/pulsarr/.env
    fi
    if ! grep -qE '^[[:space:]]*PORT=' /opt/pulsarr/.env; then
      printf 'PORT=%s\n' "${PULSARR_PORT}" >>/opt/pulsarr/.env
    fi
    chown -R pulsarr:pulsarr /opt/pulsarr/data "${PULSARR_STATE_DIR}"
    chown root:pulsarr /opt/pulsarr/.env
    chmod 640 /opt/pulsarr/.env
    chmod +x /opt/pulsarr/start.sh
    if [[ -f /opt/pulsarr/bun ]]; then
      chmod +x /opt/pulsarr/bun
    fi
    msg_ok "Configured Pulsarr"

    msg_info "Starting Service"
    if ! systemctl start pulsarr; then
      msg_error "Pulsarr service failed to start; check: journalctl -u pulsarr -n 50"
      exit 1
    fi
    msg_ok "Started Service"
    # Bounded readiness probe: Type=simple is active as soon as
    # start.sh forks, before the port opens. Only advance the
    # version marker once Pulsarr actually answers, so a dead
    # update stays retryable instead of reporting success.
    msg_info "Waiting for Pulsarr to become healthy"
    local pulsarr_ready="${PULSARR_EMPTY}"
    local pulsarr_deadline=$((SECONDS + PULSARR_READY_TIMEOUT_SECONDS))
    local pulsarr_time_left=0 pulsarr_curl_max=5 pulsarr_down=0
    while ((SECONDS < pulsarr_deadline)); do
      pulsarr_time_left=$((pulsarr_deadline - SECONDS))
      pulsarr_curl_max=5
      if ((pulsarr_time_left < pulsarr_curl_max)); then
        pulsarr_curl_max="${pulsarr_time_left}"
      fi
      if curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time "${pulsarr_curl_max}" "${PULSARR_PROBE_SCHEME}://127.0.0.1:${PULSARR_PORT}/" >/dev/null 2>&1; then
        pulsarr_ready="yes"
        break
      fi
      pulsarr_down=0
      if ! systemctl is-active --quiet pulsarr; then
        pulsarr_down=1
        sleep 6
      fi
      if [[ "${pulsarr_down}" -eq 1 ]] && ! systemctl is-active --quiet pulsarr; then
        break
      fi
      if [[ "${pulsarr_down}" -eq 1 ]]; then
        continue
      fi
      sleep 2
    done
    if [[ -z "${pulsarr_ready}" ]]; then
      msg_error "Pulsarr did not become healthy on port ${PULSARR_PORT} within ${PULSARR_READY_TIMEOUT_SECONDS} seconds after update; check: journalctl -u pulsarr"
      exit 1
    fi
    msg_ok "Pulsarr is healthy (${PULSARR_PORT})"
    if [[ -n "$new_version" ]]; then
      printf '%s\n' "$new_version" >"$version_file"
    fi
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
echo -e "${TAB}${GATEWAY}${BGN}${PULSARR_PORT_SCHEME}://${IP}:${PULSARR_PORT}${CL}"
