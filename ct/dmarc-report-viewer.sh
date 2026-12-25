#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cry-inc/dmarc-report-viewer

APP="DMARC Report Viewer"
var_tags="${var_tags:-mail;monitoring;security}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/dmarc-report-viewer-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="dmarc-report-viewer"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/systemd/system/dmarc-report-viewer.service ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Restore the retained configuration onto the installed env file
  # without ever truncating it in place: an in-place 'cp' that fails
  # mid-write (disk full, file-size limit) leaves a partial file, and
  # the previous '|| true' then started the service with incomplete
  # IMAP/auth settings. Semantics by installed-file state:
  #   * matches the backup (early-fetch-failure case, nothing wiped
  #     it): leave untouched, just enforce 0600;
  #   * missing (a failed restore is the only copy left): write a temp
  #     file in the same directory, verify contents and 0600 mode, and
  #     rename it into place only after verification succeeds;
  #   * exists but DIFFERS from the backup: refuse. The operator may
  #     have edited the installed file after the backup was retained;
  #     silently replacing newer settings with the retained copy would
  #     lose them irrecoverably (the fresh backup below would then
  #     record the old contents). The caller keeps both copies for
  #     manual reconciliation. On the fresh-update path the installed
  #     file was just wiped by CLEAN_INSTALL, so this case never fires
  #     there — the backup being restored is the config just taken.
  # Returns non-zero on any failure/conflict, leaving the backup and
  # the installed file intact.
  dmarc_restore_env_backup() {
    local backup="/opt/dmarc-report-viewer_env_backup"
    local env_file="/opt/dmarc-report-viewer/dmarc-report-viewer.env"
    local tmp_file
    if [[ ! -f "$backup" ]]; then
      return 1
    fi
    if cmp -s "$backup" "$env_file"; then
      chmod 600 "$env_file" || return 1
      [[ "$(stat -c %a "$env_file")" == "600" ]] || return 1
      return 0
    fi
    if [[ -e "$env_file" ]]; then
      return 2
    fi
    tmp_file="$(mktemp "$(dirname "$env_file")/.dmarc-env.XXXXXX")" || return 1
    if ! cp "$backup" "$tmp_file" || ! cmp -s "$backup" "$tmp_file"; then
      rm -f "$tmp_file"
      return 1
    fi
    chmod 600 "$tmp_file" || {
      rm -f "$tmp_file"
      return 1
    }
    if [[ "$(stat -c %a "$tmp_file")" != "600" ]]; then
      rm -f "$tmp_file"
      return 1
    fi
    mv -f "$tmp_file" "$env_file" || {
      rm -f "$tmp_file"
      return 1
    }
  }

  if check_for_gh_release "dmarc-report-viewer" "cry-inc/dmarc-report-viewer"; then
    # Pending recovery first: a backup retained by an earlier failed
    # update may be the ONLY copy of the operator's configuration
    # (the installed env file can be missing after a failed restore).
    # Never delete or overwrite it while creating a new backup —
    # restore and verify it, or abort without touching it. If the
    # installed env file exists and DIFFERS from the retained backup,
    # the operator edited it after the backup was taken: abort and
    # preserve BOTH copies for manual reconciliation instead of
    # silently reverting the newer settings (restore returns 2).
    if [[ -f /opt/dmarc-report-viewer_env_backup ]]; then
      dmarc_rc=0
      dmarc_restore_env_backup || dmarc_rc=$?
      if [[ "$dmarc_rc" == "2" ]]; then
        msg_error "Installed configuration differs from retained backup /opt/dmarc-report-viewer_env_backup (edited since the backup was taken?); aborting update — both copies preserved, reconcile manually then remove the backup to retry (check: journalctl -u dmarc-report-viewer)"
        dmarc_rc=1
      fi
      if [[ "$dmarc_rc" != "0" ]]; then
        msg_error "Retained configuration backup at /opt/dmarc-report-viewer_env_backup could not be restored; aborting update, backup kept (check: journalctl -u dmarc-report-viewer)"
        exit 1
      fi
      msg_ok "Restored retained Configuration"
    fi

    # Back up (and verify) the configuration BEFORE stopping the service.
    # The CLEAN_INSTALL=1 update below wipes the target, .env included;
    # without a backup that matches the current configuration the
    # operator's IMAP/auth settings would be lost. Abort while the
    # working service is still running if the backup cannot be made.
    # The backup is staged in a temp file and renamed into place only
    # after it verifies, so a failed attempt never leaves a truncated
    # copy masquerading as the retained backup.
    msg_info "Backing up Configuration"
    env_backup_tmp="$(mktemp /opt/dmarc-report-viewer_env_backup.tmp.XXXXXX)" || {
      msg_error "Configuration backup failed; aborting update, service left running"
      exit 1
    }
    if ! cp /opt/dmarc-report-viewer/dmarc-report-viewer.env "$env_backup_tmp" 2>/dev/null ||
      ! cmp -s /opt/dmarc-report-viewer/dmarc-report-viewer.env "$env_backup_tmp"; then
      rm -f "$env_backup_tmp"
      msg_error "Configuration backup failed; aborting update, service left running"
      exit 1
    fi
    chmod 600 "$env_backup_tmp"
    if ! mv -f "$env_backup_tmp" /opt/dmarc-report-viewer_env_backup ||
      ! cmp -s /opt/dmarc-report-viewer/dmarc-report-viewer.env /opt/dmarc-report-viewer_env_backup; then
      rm -f "$env_backup_tmp" /opt/dmarc-report-viewer_env_backup
      msg_error "Configuration backup failed; aborting update, service left running"
      exit 1
    fi
    msg_ok "Backed up Configuration"

    msg_info "Stopping Service"
    systemctl stop dmarc-report-viewer
    msg_ok "Stopped Service"

    # On download failure the release helper returns before touching the
    # installed files, but catch_errors (errexit) would exit before the
    # service start below, leaving the working service stopped. Restart
    # the unchanged installation on any failure here — but report
    # recovery only when it actually succeeded: the helper can also
    # fail AFTER wiping the target (leaving no binary behind), and the
    # fallback restores only the env file. Missing binary, failed
    # env restore, or failed start all mean operator action is needed.
    if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release "dmarc-report-viewer" "cry-inc/dmarc-report-viewer" "prebuild" "latest" "/opt/dmarc-report-viewer" "linux-$(arch_resolve "x86_64" "aarch64").zip"; then
      if [[ -f /opt/dmarc-report-viewer_env_backup ]] && ! dmarc_restore_env_backup; then
        msg_error "Update failed; configuration restore failed — operator action required: backup kept at /opt/dmarc-report-viewer_env_backup, service left stopped (check: journalctl -u dmarc-report-viewer)"
        exit 1
      fi
      if [[ ! -x /opt/dmarc-report-viewer/dmarc-report-viewer ]]; then
        msg_error "Update failed; installed binary is missing — operator action required: configuration kept in /opt/dmarc-report-viewer_env_backup, service left stopped (check: journalctl -u dmarc-report-viewer)"
        exit 1
      fi
      if ! systemctl start dmarc-report-viewer; then
        msg_error "Update failed; previous version restored but service restart failed — operator action required (check: journalctl -u dmarc-report-viewer)"
        exit 1
      fi
      msg_error "Update failed; previous version left in place and service restarted (check: journalctl -u dmarc-report-viewer)"
      exit 1
    fi

    if [[ ! -x /opt/dmarc-report-viewer/dmarc-report-viewer ]]; then
      BIN_PATH="$(find /opt/dmarc-report-viewer -name dmarc-report-viewer -type f | head -n 1)"
      if [[ -n "$BIN_PATH" && "$BIN_PATH" != "/opt/dmarc-report-viewer/dmarc-report-viewer" ]]; then
        mv "$BIN_PATH" /opt/dmarc-report-viewer/dmarc-report-viewer
      fi
    fi
    chmod +x /opt/dmarc-report-viewer/dmarc-report-viewer

    msg_info "Restoring Configuration"
    if [[ -f /opt/dmarc-report-viewer_env_backup ]]; then
      # Keep the backup until the configuration is restored and verified;
      # the service cannot start without its mandatory EnvironmentFile.
      # The restore is atomic (temp file + verified rename), so a failed
      # restore never truncates the installed env file.
      if ! dmarc_restore_env_backup; then
        msg_error "Failed to restore configuration; backup kept at /opt/dmarc-report-viewer_env_backup, service left stopped"
        exit 1
      fi
      rm -f /opt/dmarc-report-viewer_env_backup
    fi
    msg_ok "Restored Configuration"

    msg_info "Starting Service"
    systemctl start dmarc-report-viewer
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Before first use, set IMAP_HOST, IMAP_USER and IMAP_PASSWORD in /opt/dmarc-report-viewer/dmarc-report-viewer.env, then run: systemctl restart dmarc-report-viewer${CL}"
echo -e "${INFO}${YW} Web UI credentials are in ~/dmarc-report-viewer.creds${CL}"
