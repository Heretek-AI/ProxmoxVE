#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zettelrob.be | Github: https://github.com/admonstrator/zettelrobbe

APP="Zettelrobbe"
var_tags="${var_tags:-paperless;ai;documents;ocr}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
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

  if [[ ! -f /opt/zettelrobbe/server.js ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Capture the recorded version BEFORE check_for_gh_release(), which
  # overwrites ~/.zettelrobbe with the new version immediately. The
  # old marker is restored on abort so a failed update is retried
  # instead of being mistaken for up to date on the next run.
  local version_file="$HOME/.zettelrobbe"
  local had_version_file=0
  local old_version=""
  local new_version=""
  if [[ -f "$version_file" ]]; then
    had_version_file=1
    old_version="$(cat "$version_file")"
  fi

  if check_for_gh_release "zettelrobbe" "admonstrator/zettelrobbe"; then
    if [[ -f "$version_file" ]]; then
      new_version="$(cat "$version_file")"
    fi
    if [[ -z "$new_version" ]]; then
      msg_error "Could not determine the new ${APP} release; aborting update"
      exit 1
    fi

    # Isolate this attempt's backup transaction. A unique per-attempt
    # store guarantees the snapshot always reflects the data as of this
    # attempt's stop: a store left behind by an earlier failed attempt
    # is never reused (create_backup skips manifest-recorded paths) and
    # is never restored over data accepted since. The store is kept
    # for manual recovery when the checked restore fails.
    local update_backup_dir="/opt/zettelrobbe.update-backup-$(date +%Y%m%d%H%M%S)-$$"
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

    # Best-effort rollback: stop the service before touching data (a
    # unit that started moments ago must not hold the files being
    # restored), snapshot and previous marker back, then restart the
    # previous release where safe.
    abort_update() {
      systemctl stop zettelrobbe 2>/dev/null || true
      if [[ "$backup_taken" == "1" ]]; then
        restore_checked_backup || true
      fi
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
      systemctl start zettelrobbe 2>/dev/null || true
      msg_error "${APP} update failed; previous version restored where safe (check: journalctl -u zettelrobbe)"
      exit 1
    }

    msg_info "Stopping Service"
    systemctl stop zettelrobbe
    msg_ok "Stopped Service"

    # Snapshot the mutable data now that the service is stopped and
    # the data is quiescent. create_backup exits the script itself on
    # failure, so run it in a subshell and handle its exit code here;
    # a failed snapshot retires the partial attempt store and rolls
    # back instead of leaving the service stopped.
    if ! (BACKUP_DIR="${update_backup_dir}" create_backup /opt/zettelrobbe/data); then
      rm -rf "${update_backup_dir}"
      abort_update
    fi
    backup_taken=1

    msg_info "Updating ${APP} to ${new_version} (Patience)"
    if ! /usr/local/bin/zettelrobbe-update "$new_version"; then
      abort_update
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    if ! systemctl start zettelrobbe; then
      abort_update
    fi
    msg_ok "Started Service"

    # The unit is Type=simple, so start/is-active only prove the main
    # process began. Wait (bounded) for the web server to answer on
    # loopback before committing: /health needs no login. Any HTTP
    # response counts here (curl exits 0) because a degraded scanner
    # (e.g. Paperless-ngx briefly unreachable) answers 503 by design
    # and must not roll back an otherwise healthy update.
    msg_info "Waiting for ${APP} readiness"
    local ready_ok=0
    local attempt
    for attempt in $(seq 1 30); do
      if curl -s --max-time 2 -o /dev/null http://127.0.0.1:3000/health; then
        ready_ok=1
        break
      fi
      if ! systemctl is-active --quiet zettelrobbe; then
        break
      fi
      sleep 1
    done
    if [[ "$ready_ok" != "1" ]]; then
      msg_error "${APP} did not answer on http://127.0.0.1:3000/health within 30s"
      abort_update
    fi
    msg_ok "Verified ${APP} readiness"

    # Update completed: record the new version and retire the attempt snapshot.
    printf '%s\n' "$new_version" >"$version_file"
    rm -rf "${update_backup_dir}"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} Complete the first-run setup wizard in your browser (Paperless-ngx URL + API token and your AI provider are asked there), then remove ALLOW_REMOTE_SETUP from /etc/zettelrobbe/zettelrobbe.env and restart the service.${CL}"
