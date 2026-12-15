#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://happydeliver.org | Github: https://github.com/happyDomain/happydeliver

APP="HappyDeliver"
var_tags="${var_tags:-email;deliverability;mail}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_happydeliver_domain="${var_happydeliver_domain:-happydeliver.local}"
export var_happydeliver_domain

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/happydeliver/happyDeliver ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Capture the recorded version BEFORE check_for_gh_release(), which
  # overwrites ~/.happydeliver with the new version immediately. The
  # old marker is restored on abort so a failed update is retried.
  local version_file="$HOME/.happydeliver"
  local had_version_file=0
  local old_version=""
  if [[ -f "$version_file" ]]; then
    had_version_file=1
    old_version="$(cat "$version_file")"
  fi

  if check_for_gh_release "happydeliver" "happyDomain/happydeliver"; then
    # Isolate this attempt's backup transaction. A unique per-attempt
    # store guarantees the snapshot always reflects the data as of this
    # attempt's stop: a store left behind by an earlier failed attempt
    # is never reused (create_backup skips manifest-recorded paths) and
    # is never restored over reports accepted since. The store is kept
    # for manual recovery when the checked restore fails.
    local update_backup_dir="/opt/happydeliver.update-backup-$(date +%Y%m%d%H%M%S)-$$"
    local backup_taken=0

    # Checked restore of this attempt's snapshot. The shared
    # restore_backup helper removes each destination before copying,
    # ignores the copy result, then deletes the store and returns 0 —
    # a failed copy would leave a partial live path with no snapshot
    # left to recover from. This local restore checks every copy,
    # returns nonzero when any copy fails, and keeps the store for
    # manual recovery; the store is deleted only after every copy
    # succeeds. The shared helper in misc/tools.func is unchanged.
    restore_checked_backup() {
      local store="${update_backup_dir}"
      local manifest="${store}/.manifest"
      local path src
      local restore_failed=0
      if [[ ! -f "$manifest" ]]; then
        return 0
      fi
      while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        src="${store}/files${path}"
        if [[ ! -e "$src" ]]; then
          restore_failed=1
          continue
        fi
        mkdir -p "$(dirname "$path")" || restore_failed=1
        rm -rf "$path" || restore_failed=1
        cp -a "$src" "$path" || restore_failed=1
      done <"$manifest"
      if [[ "$restore_failed" != "0" ]]; then
        msg_error "Restoring ${APP} data from ${store} failed; snapshot kept for manual recovery"
        return 1
      fi
      rm -rf "$store"
    }

    # Best-effort rollback: snapshot and previous marker back, previous
    # binary swapped back if the build already replaced it, and the
    # previous services restarted when safe to do so.
    abort_update() {
      if [[ "$backup_taken" == "1" ]]; then
        restore_checked_backup || true
      fi
      if [[ -f /opt/happydeliver/happyDeliver.previous ]]; then
        rm -f /opt/happydeliver/happyDeliver
        mv /opt/happydeliver/happyDeliver.previous /opt/happydeliver/happyDeliver || true
      fi
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
      systemctl start postfix rspamd spamd spamass-milter happydeliver 2>/dev/null || true
      msg_error "${APP} update failed; previous version restored where safe (check: journalctl -u happydeliver -u postfix)"
      exit 1
    }

    msg_info "Stopping Services"
    systemctl stop happydeliver postfix rspamd spamd spamass-milter 2>/dev/null || true
    msg_ok "Stopped Services"

    # Snapshot the mutable data now that the services are stopped and
    # the data is quiescent. create_backup exits the script itself on
    # failure, so run it in a subshell and handle its exit code here.
    if ! (BACKUP_DIR="${update_backup_dir}" create_backup /etc/happydeliver/happydeliver.conf /var/lib/happydeliver/happydeliver.db); then
      rm -rf "${update_backup_dir}"
      abort_update
    fi
    backup_taken=1

    # Preserve the running binary until the new one is built and swapped.
    if [[ -f /opt/happydeliver/happyDeliver ]]; then
      rm -f /opt/happydeliver/happyDeliver.previous
      cp -a /opt/happydeliver/happyDeliver /opt/happydeliver/happyDeliver.previous || abort_update
    fi

    msg_info "Updating ${APP} (Patience)"
    /usr/local/bin/happydeliver-build || abort_update
    msg_ok "Updated ${APP}"

    msg_info "Starting Services"
    systemctl daemon-reload
    if ! systemctl start postfix rspamd spamd spamass-milter happydeliver; then
      abort_update
    fi
    if ! systemctl is-active --quiet happydeliver; then
      abort_update
    fi
    msg_ok "Started Services"

    rm -f /opt/happydeliver/happyDeliver.previous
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
