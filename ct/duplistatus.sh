#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wsj-br/duplistatus | Docs: https://wsj-br.github.io/duplistatus/installation

APP="Duplistatus"
var_tags="${var_tags:-backup;monitoring;duplicati}"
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

  if [[ ! -d /opt/duplistatus ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "duplistatus" "wsj-br/duplistatus"; then
    # fetch_and_deploy_gh_release records the new version in
    # ~/.duplistatus before the rebuild below runs. Preserve the
    # previously recorded version until the whole update succeeds, so a
    # failed update is retried instead of reported as up to date.
    local version_file="$HOME/.duplistatus"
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

    # Node replacement happens while the service keeps running: the
    # already-running process is unaffected, whereas a stopped service
    # could not be restarted with a half-upgraded node.
    msg_info "Preparing Node.js (service keeps running)"
    if ! NODE_VERSION="24" NODE_MODULE="corepack" setup_nodejs; then
      restore_version_file
      msg_error "Node.js setup failed; aborting ${APP} update, service left running"
      exit 1
    fi

    # Isolate this attempt's backup transaction. A unique per-attempt
    # store guarantees the snapshot always reflects the data as of this
    # attempt's stop: a store left behind by an earlier failed attempt
    # is neither reused nor restored over data accepted since.
    local update_backup_dir="/opt/duplistatus.update-backup-$(date +%Y%m%d%H%M%S)-$$"
    local backup_taken=0

    msg_info "Stopping Services"
    systemctl stop duplistatus-cron duplistatus
    msg_ok "Stopped Services"

    # Checked restore of this attempt's snapshot. The shared
    # restore_backup helper removes each destination before copying,
    # ignores the copy result, then deletes the store and returns 0 —
    # a failed copy would leave a partial live path with no snapshot
    # left to recover from, and callers checking its return value
    # (or running under || true / if !, which disables errexit inside
    # it) cannot detect the failure. This local restore checks every
    # copy, returns nonzero when any copy fails, and keeps the store
    # for manual recovery; the store is deleted only after every copy
    # succeeds. The shared helper in misc/tools.func is unchanged.
    restore_checked_backup() {
      # $1 = keep (any non-empty value): restore without deleting the
      # snapshot. The preparation restore after the fetch uses this so a
      # later build/swap/start failure can still restore the snapshot via
      # abort_update(); the snapshot is deleted only at commit (or after
      # abort_update successfully restores it).
      local keep_snapshot="${1:-}"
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
      if [[ -z "$keep_snapshot" ]]; then
        rm -rf "$store"
      fi
    }

    # Best-effort rollback: previous marker and configuration back,
    # previous runtime swapped back if assembly already replaced it,
    # and the previous services restarted when safe to do so. The
    # attempt store is retired only once its snapshot has been restored
    # (the checked restore deletes the store itself, only after every
    # copy succeeds); before that point the snapshot is retained for
    # manual recovery and never reused.
    abort_update() {
      # Stop both units before touching data or runtime files: a unit
      # that started successfully moments ago must not keep running the
      # new release (from the directory being swapped back) or hold the
      # data files being restored. The starts below then launch the
      # restored runtime.
      systemctl stop duplistatus-cron || true
      systemctl stop duplistatus || true
      restore_version_file
      if [[ "$backup_taken" == "1" ]]; then
        restore_checked_backup || true
      fi
      if [[ -d /opt/duplistatus-runtime.old ]]; then
        rm -rf /opt/duplistatus-runtime
        mv /opt/duplistatus-runtime.old /opt/duplistatus-runtime || true
      fi
      systemctl start duplistatus || true
      systemctl start duplistatus-cron || true
      msg_error "${APP} update failed; previous version restored where safe and service restart attempted (check: journalctl -u duplistatus -u duplistatus-cron)"
      exit 1
    }

    # Snapshot the mutable data now that the services are stopped and
    # the data is quiescent. create_backup exits the script itself on
    # failure, so run it in a subshell and handle its exit code here;
    # a failed snapshot retires the partial attempt store and rolls
    # back instead of leaving the services stopped.
    if ! (BACKUP_DIR="${update_backup_dir}" create_backup /opt/duplistatus/.env /opt/duplistatus/data); then
      rm -rf "${update_backup_dir}"
      abort_update
    fi
    backup_taken=1

    # Fetch the new sources into /opt/duplistatus (the services are
    # stopped; they run from /opt/duplistatus-runtime). CLEAN_INSTALL
    # wipes the tree including dotfiles; the checked restore below
    # puts the just-taken snapshot back.
    if ! CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP=".env data" fetch_and_deploy_gh_release "duplistatus" "wsj-br/duplistatus" "tarball"; then
      abort_update
    fi
    # The fetch recorded the new version; hold it back and restore the
    # previous marker until the rebuild succeeds.
    if [[ -f "$version_file" ]]; then
      new_version="$(cat "$version_file")"
    fi
    restore_version_file

    # Keep the snapshot: if the rebuild, runtime swap, or service start
    # below fails, abort_update() must still be able to restore the
    # pre-update data (including undoing any schema/data change the new
    # release already made). It is retired at commit.
    if ! restore_checked_backup keep; then
      abort_update
    fi

    msg_info "Rebuilding ${APP} (Patience)"
    cd /opt/duplistatus || abort_update
    local pnpm_version=""
    pnpm_version="$(jq -r '.packageManager | ltrimstr("pnpm@")' /opt/duplistatus/package.json)"
    if ! $STD corepack prepare "pnpm@${pnpm_version}" --activate ||
      ! $STD corepack enable ||
      ! $STD pnpm install --frozen-lockfile ||
      ! $STD pnpm run build ||
      ! $STD npm install -g --allow-scripts=esbuild esbuild@0.25.1 ||
      ! NODE_PATH="$(npm root -g)" node scripts/bundle-cron-service.cjs; then
      abort_update
    fi
    msg_ok "Rebuilt ${APP}"

    msg_info "Assembling Runtime"
    # Preserve the current runtime until the new one is fully
    # assembled, so abort_update can swap it back.
    if [[ -d /opt/duplistatus-runtime ]]; then
      rm -rf /opt/duplistatus-runtime.old
      if ! mv /opt/duplistatus-runtime /opt/duplistatus-runtime.old; then
        abort_update
      fi
    fi
    if ! mkdir -p /opt/duplistatus-runtime/.next/static /opt/duplistatus-runtime/dist /opt/duplistatus-runtime/scripts /opt/duplistatus-runtime/public /opt/duplistatus/data ||
      ! cp -r /opt/duplistatus/.next/standalone/. /opt/duplistatus-runtime/ ||
      ! cp -r /opt/duplistatus/.next/static/. /opt/duplistatus-runtime/.next/static/ ||
      ! cp -r /opt/duplistatus/public/. /opt/duplistatus-runtime/public/ ||
      ! cp /opt/duplistatus/dist/cron-service.cjs /opt/duplistatus-runtime/dist/cron-service.cjs ||
      ! cp /opt/duplistatus/scripts/peer-ip.cjs /opt/duplistatus-runtime/scripts/peer-ip.cjs ||
      ! rm -rf /opt/duplistatus-runtime/data ||
      ! ln -sfn /opt/duplistatus/data /opt/duplistatus-runtime/data ||
      ! chown -R duplistatus:duplistatus /opt/duplistatus-runtime /opt/duplistatus/data; then
      abort_update
    fi
    msg_ok "Assembled Runtime"

    msg_info "Starting Services"
    if ! systemctl start duplistatus ||
      ! systemctl start duplistatus-cron; then
      abort_update
    fi
    msg_ok "Started Services"

    # Both units are Type=simple, so start/is-active only prove the main
    # processes began. Wait (bounded) for real readiness before
    # committing: the web /api/health endpoint (200 only when DB init and
    # connection are healthy) and the cron service's own /health status
    # on loopback 9667. A timeout aborts while the previous runtime and
    # data snapshot still exist.
    msg_info "Waiting for ${APP} readiness"
    local ready_ok=0
    local attempt
    for attempt in $(seq 1 30); do
      if curl -fsS --max-time 2 http://127.0.0.1:9666/api/health >/dev/null 2>&1 &&
        curl -fsS --max-time 2 http://127.0.0.1:9667/health >/dev/null 2>&1; then
        ready_ok=1
        break
      fi
      if ! systemctl is-active --quiet duplistatus ||
        ! systemctl is-active --quiet duplistatus-cron; then
        break
      fi
      sleep 1
    done
    if [[ "$ready_ok" != "1" ]]; then
      msg_error "${APP} did not become ready within 30s (web /api/health or cron /health on 9667)"
      abort_update
    fi
    msg_ok "Verified ${APP} readiness"

    # Update completed: record the new version, drop the preserved
    # previous runtime, and retire the attempt snapshot.
    if [[ -n "$new_version" ]]; then
      printf '%s\n' "$new_version" >"$version_file"
    fi
    rm -rf /opt/duplistatus-runtime.old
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9666${CL}"
