#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://kopia.io/ | Github: https://github.com/kopia/kopia

APP="Kopia"
var_tags="${var_tags:-backup}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/kopia/kopia ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # check_for_gh_release returns 0 when an update is available and 1 when
  # the installed release is current; capture the code instead of using it
  # as a bare condition so both paths below can recover a stopped service.
  local check_rc=0
  check_for_gh_release "kopia" "kopia/kopia" || check_rc=$?
  if [[ "${check_rc}" -eq 0 ]]; then
    # Record the pre-update running state before stopping the service. If
    # the deploy fails, catch_errors (set -E) exits before the success-path
    # restart below, so the failure branches restart the still-intact old
    # binary themselves. was_active=1 is also persisted: if even that
    # restart fails, a retry must restore the original state instead of
    # re-detecting "inactive" (the service is stopped at that point) and
    # leaving Kopia stopped after a successful retry. The state file is
    # cleared as soon as the service is confirmed running again, and an
    # intentionally inactive service (was_active=0) is never started.
    local was_active=0
    local update_state_file="/var/lib/kopia/update-was-active"
    if [[ "$(cat "$update_state_file" 2>/dev/null || true)" == "1" ]] ||
      systemctl is-active --quiet kopia; then
      was_active=1
      mkdir -p "$(dirname "$update_state_file")" 2>/dev/null || true
      printf '1\n' >"$update_state_file" 2>/dev/null || true
    fi

    kopia_restore_service() {
      if [[ "$was_active" == "1" && -x /opt/kopia/kopia ]]; then
        msg_info "Restarting Service"
        if systemctl start kopia; then
          msg_ok "Restarted Service"
          rm -f "$update_state_file" 2>/dev/null || true
          return 0
        fi
        msg_error "Failed to restart ${APP} after a failed update; its pre-update active state is preserved for a retry."
      fi
      return 0
    }

    msg_info "Stopping Service"
    systemctl stop kopia 2>/dev/null || true
    msg_ok "Stopped Service"

    if ! fetch_and_deploy_gh_release "kopia" "kopia/kopia" "prebuild" "latest" "/opt/kopia" "kopia-*-linux-$(arch_resolve x64 arm64).tar.gz"; then
      msg_error "Updating ${APP} failed; the previous binary was kept."
      kopia_restore_service
      exit 1
    fi
    if ! chmod +x /opt/kopia/kopia; then
      msg_error "Updating ${APP} failed; could not make the new binary executable."
      kopia_restore_service
      exit 1
    fi

    if [[ "$was_active" == "1" ]]; then
      msg_info "Starting Service"
      if ! systemctl start kopia; then
        # The new binary is deployed and its version marker already
        # records this release, so a retry would report "no update" and
        # never restart Kopia. Keep was_active=1 in the state file so the
        # retry's no-update path starts the service instead.
        msg_error "Failed to start ${APP} with the new binary; its pre-update active state is preserved for a retry. Fix the failure (journalctl -u kopia), then re-run update."
        exit 1
      fi
      msg_ok "Started Service"
      rm -f "$update_state_file" 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
  elif [[ "${check_rc}" -eq 1 &&
    "$(cat "/var/lib/kopia/update-was-active" 2>/dev/null || true)" == "1" ]]; then
    # No update is available, but a previous attempt deployed (and marked)
    # this release and then failed to start it. fetch_and_deploy_gh_release
    # advances the version marker, so this retry would otherwise leave a
    # previously running Kopia stopped. Start the current binary and clear
    # the preserved state once it is running again.
    msg_info "No update available; starting ${APP} service"
    if systemctl start kopia; then
      msg_ok "Started ${APP} service"
      rm -f "/var/lib/kopia/update-was-active" 2>/dev/null || true
    else
      msg_error "Failed to start ${APP}; check journalctl -u kopia."
      exit 1
    fi
  elif [[ "${check_rc}" -ne 1 ]]; then
    # Codes other than 0 (update available) and 1 (no update) are real
    # failures - e.g. 6 when DNS resolution fails inside
    # check_for_gh_release. Propagate them instead of falling through
    # to the bare exit below, which would report success (0) to the
    # caller after a failed release check.
    msg_error "Release check for ${APP} failed (exit ${check_rc}); aborting update."
    exit "${check_rc}"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} The kopia server service is installed but disabled until a repository is configured:${CL}"
echo -e "${TAB}${YW}1. su - kopia -c 'kopia repository create filesystem --path /srv/kopia/repository'${CL}"
echo -e "${TAB}${YW}2. Set KOPIA_SERVER_PASSWORD in /etc/kopia/kopia.env${CL}"
echo -e "${TAB}${YW}3. systemctl enable --now kopia${CL}"
echo -e "${INFO}${YW} Access it using the following URL (once enabled):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:51515${CL}"
