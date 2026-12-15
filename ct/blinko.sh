#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/blinkospace/blinko

APP="Blinko"
var_tags="${var_tags:-notes;ai;productivity}"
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

  if [[ ! -d /opt/blinko ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "blinko" "blinkospace/blinko"; then
    # fetch_and_deploy_gh_release records the new version in ~/.blinko
    # before the rebuild/migrations below run. Preserve the previously
    # recorded version until the whole update succeeds, so a failed
    # update is retried instead of reported as up to date.
    local version_file="$HOME/.blinko"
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

    # --- Preparation while the service keeps running -------------------
    # Everything that does not modify the installed runtime runs BEFORE
    # stopping the service: a failure here leaves the working service
    # untouched. (Node setup can replace the node executable in place;
    # the already-running process is unaffected, whereas a stopped
    # service could not be restarted with a half-upgraded node.)
    # The mutable-data snapshot (.env/.blinko) is deliberately NOT taken
    # here: the service is still accepting uploads, so a snapshot taken
    # now would be stale when restored later and would silently delete
    # uploads accepted in between. It is captured after the stop below,
    # once the data is quiescent. No backup exists during preparation,
    # so a failed preparation cannot leave a manifest behind for a
    # retry to reuse (create_backup skips paths already recorded).

    msg_info "Preparing Node.js (service keeps running)"
    if ! NODE_VERSION="20" setup_nodejs; then
      restore_version_file
      msg_error "Node.js setup failed; aborting ${APP} update, service left running"
      exit 1
    fi

    msg_info "Installing Bun"
    if [[ ! -x /root/.bun/bin/bun ]]; then
      export BUN_INSTALL="/root/.bun"
      if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash; then
        restore_version_file
        msg_error "Bun installation failed; aborting ${APP} update, service left running"
        exit 1
      fi
    fi
    if ! ln -sf /root/.bun/bin/bun /usr/local/bin/bun ||
      ! ln -sf /root/.bun/bin/bunx /usr/local/bin/bunx; then
      restore_version_file
      msg_error "Failed to link Bun binaries; aborting ${APP} update, service left running"
      exit 1
    fi
    msg_ok "Installed Bun"

    # --- Point of no return: stop, snapshot, fetch, rebuild ------------
    # Isolate this attempt's backup transaction. A unique per-attempt
    # store guarantees the snapshot always reflects the data as of this
    # attempt's stop: a store left behind by an earlier failed attempt
    # is never reused (create_backup skips manifest-recorded paths) and
    # is never restored over uploads accepted since.
    local update_backup_dir="/opt/blinko.update-backup-$(date +%Y%m%d%H%M%S)-$$"
    local backup_taken=0

    msg_info "Stopping Service"
    systemctl stop blinko
    msg_ok "Stopped Service"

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

    # Best-effort rollback: previous marker and configuration back,
    # previous runtime swapped back if assembly already replaced it,
    # and the previous service restarted when safe to do so. The
    # attempt store is retired only once its snapshot has been restored
    # (the checked restore deletes the store itself, only after every
    # copy succeeds); before that point the snapshot is retained for
    # manual recovery and never reused.
    abort_update() {
      restore_version_file
      if [[ "$backup_taken" == "1" ]]; then
        restore_checked_backup || true
      fi
      if [[ -d /opt/blinko-runtime.old ]]; then
        rm -rf /opt/blinko-runtime
        mv /opt/blinko-runtime.old /opt/blinko-runtime || true
      fi
      systemctl start blinko || true
      msg_error "${APP} update failed; previous version restored where safe and service restart attempted (check: journalctl -u blinko)"
      exit 1
    }

    # Snapshot the mutable data now that the service is stopped and the
    # data is quiescent. create_backup exits the script itself on
    # failure, so run it in a subshell and handle its exit code here;
    # a failed snapshot retires the partial attempt store and rolls
    # back instead of leaving the service stopped.
    if ! (BACKUP_DIR="${update_backup_dir}" create_backup /opt/blinko/.env /opt/blinko/.blinko); then
      rm -rf "${update_backup_dir}"
      abort_update
    fi
    backup_taken=1

    # Fetch the new sources into /opt/blinko (the service is stopped;
    # it runs from /opt/blinko-runtime). CLEAN_INSTALL wipes the tree
    # including dotfiles; the checked restore below puts the just-taken
    # snapshot back, so no upload accepted during preparation is lost.
    if ! CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP=".env .blinko" fetch_and_deploy_gh_release "blinko" "blinkospace/blinko" "tarball"; then
      abort_update
    fi
    # The fetch recorded the new version; hold it back and restore the
    # previous marker until the rebuild and migrations succeed.
    if [[ -f "$version_file" ]]; then
      new_version="$(cat "$version_file")"
    fi
    restore_version_file

    if ! restore_checked_backup; then
      abort_update
    fi

    msg_info "Rebuilding ${APP} (Patience)"
    cd /opt/blinko || abort_update
    if ! $STD bun install --unsafe-perm; then
      abort_update
    fi
    if ! $STD bunx prisma generate; then
      abort_update
    fi
    if ! $STD bun run build:web; then
      abort_update
    fi
    if ! $STD bun run build:seed; then
      abort_update
    fi
    msg_ok "Rebuilt ${APP}"

    msg_info "Assembling Runtime"
    # Preserve the current runtime executable until the new one is
    # fully assembled and migrated, so abort_update can swap it back.
    if [[ -d /opt/blinko-runtime ]]; then
      rm -rf /opt/blinko-runtime.old
      if ! mv /opt/blinko-runtime /opt/blinko-runtime.old; then
        abort_update
      fi
    fi
    if ! rm -rf /opt/blinko-runtime/server /opt/blinko-runtime/prisma ||
      ! mkdir -p /opt/blinko-runtime/server /opt/blinko-runtime/node_modules/.prisma /opt/blinko/.blinko ||
      ! cp -r /opt/blinko/dist/. /opt/blinko-runtime/server/ ||
      ! cp /opt/blinko/server/lute.min.js /opt/blinko-runtime/server/lute.min.js ||
      ! cp -r /opt/blinko/prisma /opt/blinko-runtime/prisma ||
      ! cp -r /opt/blinko/node_modules/.prisma/client /opt/blinko-runtime/node_modules/.prisma/client ||
      ! ln -sfn /opt/blinko/.blinko /opt/blinko-runtime/.blinko ||
      ! ln -sfn /opt/blinko/.env /opt/blinko-runtime/.env; then
      abort_update
    fi
    cd /opt/blinko-runtime || abort_update
    if ! $STD npm install @node-rs/crc32 lightningcss sharp@0.34.1 prisma@5.21.1; then
      abort_update
    fi
    if ! $STD npm install sqlite3@5.1.7; then
      abort_update
    fi
    if ! $STD npm install --legacy-peer-deps llamaindex @langchain/community@0.3.40; then
      abort_update
    fi
    if ! $STD npm install @libsql/client @libsql/core; then
      abort_update
    fi
    if ! $STD npx prisma generate; then
      abort_update
    fi
    if ! rm -rf /opt/blinko/node_modules /opt/blinko/dist; then
      abort_update
    fi
    msg_ok "Assembled Runtime"

    msg_info "Running Migrations"
    set -a
    # shellcheck disable=SC1091
    source /opt/blinko/.env || abort_update
    set +a
    if ! $STD npx prisma migrate deploy; then
      abort_update
    fi
    if ! $STD node server/seed.js; then
      abort_update
    fi
    msg_ok "Ran Migrations"

    msg_info "Starting Service"
    if ! systemctl start blinko; then
      abort_update
    fi
    if ! systemctl is-active --quiet blinko; then
      abort_update
    fi
    msg_ok "Started Service"

    # Update completed: record the new version and drop the preserved
    # previous runtime.
    if [[ -n "$new_version" ]]; then
      printf '%s\n' "$new_version" >"$version_file"
    fi
    rm -rf /opt/blinko-runtime.old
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1111${CL}"
