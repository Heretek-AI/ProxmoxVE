#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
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

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/pulsarr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "pulsarr" "jamcalli/Pulsarr"; then
    local backup_store="${BACKUP_DIR:-/opt/pulsarr.backup}"
    local version_file="${HOME:-/root}/.pulsarr"
    local previous_version="" had_previous_version=0 new_version=""
    local entrypoint_sum=""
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
          # (restore_backup) before any restart, and keep the service
          # stopped if the restore cannot finish - the next retry will
          # redeploy and try again, with the backup still in place.
          if restore_backup; then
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
        restore_backup
        msg_error "Deployment was incomplete; previous ${APP} configuration and data were restored but the service was not started - fix the cause and retry the update"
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

    restore_backup

    msg_info "Configuring Pulsarr"
    mkdir -p /opt/pulsarr/data/db /opt/pulsarr/data/logs
    if [[ ! -f /opt/pulsarr/.env ]]; then
      cp /opt/pulsarr/.env.example /opt/pulsarr/.env
    fi
    chown -R pulsarr:pulsarr /opt/pulsarr/data
    chown root:pulsarr /opt/pulsarr/.env
    chmod 640 /opt/pulsarr/.env
    chmod +x /opt/pulsarr/start.sh
    if [[ -f /opt/pulsarr/bun ]]; then
      chmod +x /opt/pulsarr/bun
    fi
    msg_ok "Configured Pulsarr"

    msg_info "Starting Service"
    systemctl start pulsarr
    msg_ok "Started Service"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3003${CL}"
