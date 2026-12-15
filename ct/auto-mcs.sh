#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/macarooni-man/auto-mcs

APP="auto-mcs"
var_tags="${var_tags:-gaming;minecraft}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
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

  if [[ ! -f /opt/auto-mcs/auto-mcs ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "auto-mcs" "macarooni-man/auto-mcs"; then
    msg_info "Stopping Service"
    systemctl stop auto-mcs
    msg_ok "Stopped Service"

    msg_info "Backing up Data"
    # Check the copy instead of suppressing it with || true: a backup
    # failure must abort before the binary swap rather than report
    # success and leave no recovery snapshot. The live data directory
    # is outside the deployment target (/opt/auto-mcs), so it survives
    # a failed update — but a silently failed backup followed by a
    # failed restore would still lose the only recovery copy.
    # Fresh mktemp directory per attempt: reusing a fixed backup path
    # would nest the current data inside a previous attempt's stale
    # snapshot (cp -r into an existing directory), and a later restore
    # would then overwrite current data with the stale files at the
    # backup root. Only this attempt's snapshot is restored/removed;
    # earlier snapshots are left for manual recovery.
    if ! AUTO_MCS_BACKUP_DIR="$(mktemp -d /opt/auto-mcs_data_backup.XXXXXXXX)"; then
      msg_error "Failed to allocate auto-mcs backup directory; aborting update, restarting previous version"
      systemctl start auto-mcs || true
      exit 1
    fi
    if ! cp -r /var/lib/auto-mcs/.auto-mcs/. "${AUTO_MCS_BACKUP_DIR}/"; then
      msg_error "Failed to back up auto-mcs data to ${AUTO_MCS_BACKUP_DIR}; aborting update, restarting previous version"
      systemctl start auto-mcs || true
      exit 1
    fi
    msg_ok "Backed up Data"

    # Full explicit asset patterns per architecture: upstream ships
    # auto-mcs-linux-<ver>.zip (amd64) and auto-mcs-linux-arm64-<ver>.zip,
    # and arch_resolve "" "-arm64" yields "amd64" on amd64 (empty first
    # argument falls back to the amd64 default), producing
    # auto-mcs-linuxamd64-*.zip, which matches nothing. The amd64
    # pattern anchors on a digit so it cannot also match the arm64
    # archive (auto-mcs-linux-*.zip would match both).
    case "$(dpkg --print-architecture)" in
    amd64) AUTO_MCS_ASSET_PATTERN="auto-mcs-linux-[0-9]*.zip" ;;
    arm64) AUTO_MCS_ASSET_PATTERN="auto-mcs-linux-arm64-*.zip" ;;
    *)
      msg_error "Unsupported architecture: $(dpkg --print-architecture)"
      exit 1
      ;;
    esac
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "auto-mcs" "macarooni-man/auto-mcs" "prebuild" "latest" "/opt/auto-mcs" "${AUTO_MCS_ASSET_PATTERN}"
    chmod 755 /opt/auto-mcs/auto-mcs

    msg_info "Restoring Data"
    mkdir -p /var/lib/auto-mcs/.auto-mcs
    if ! cp -r "${AUTO_MCS_BACKUP_DIR}/." /var/lib/auto-mcs/.auto-mcs; then
      # Retain this attempt's recovery snapshot: deleting it would
      # destroy the only verified copy of the pre-update data.
      msg_error "Failed to restore auto-mcs data; recovery snapshot retained at ${AUTO_MCS_BACKUP_DIR}"
      exit 1
    fi
    rm -rf "${AUTO_MCS_BACKUP_DIR}"
    chown -R automcs:automcs /var/lib/auto-mcs
    msg_ok "Restored Data"

    msg_info "Starting Service"
    systemctl start auto-mcs
    msg_ok "Started Service"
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
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8080${CL}"
echo -e "${INFO}${YW} Web UI credentials (generated at install) are in /root/auto-mcs.creds inside the container; the certificate is self-signed, so expect a browser warning.${CL}"
