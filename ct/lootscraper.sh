#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eikowagenknecht/lootscraper

APP="LootScraper"
var_tags="${var_tags:-scraper;rss;games}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/lootscraper-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="lootscraper"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/lootscraper/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_version latest_digest
  current_version="$(sed -n 's/^LOOTSCRAPER_VERSION=//p' /opt/lootscraper/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/lootscraper/.env; refusing to update blind."
    exit 1
  }

  # Upstream ships LootScraper only as the eikowagenknecht/lootscraper
  # Docker image (no release binaries), so "latest" is the newest x.y.z
  # tag on Docker Hub together with the digest published for that tag.
  # Resolve both before touching the running service; anything
  # unparseable fails closed and leaves the installed version running.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/eikowagenknecht/lootscraper/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  latest_version="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A new LootScraper version may migrate the SQLite database in place,
  # and older versions cannot read a database migrated by a newer one.
  # Never move to an older tag than the one installed (e.g. after a
  # manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Readiness probe shared by the update and rollback paths:
  # LootScraper serves no HTTP port, so readiness means the SQLite
  # database exists in the data directory and the container's own
  # startup log line has appeared.
  lootscraper_ready() {
    [[ -f /opt/lootscraper/data/loot.db ]] &&
      docker logs lootscraper 2>/dev/null | grep -q "Starting lootscraper"
  }

  # Recovery helper, usable once the update below has begun: restores the
  # previous version pin and the pre-update data snapshot (copied back
  # only while the service is stopped), then recreates the previous
  # deployment. Every start in the update path is guarded through here:
  # catch_errors sets errexit, so a bare systemctl start failure would
  # exit before any rollback ran and leave the new pin recorded while the
  # service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and data, then restarting."
    # Every prerequisite is checked: if the stop, the pin restore or
    # any data move/copy fails, keep the snapshots, leave the
    # service stopped and report manual recovery instead of starting
    # the previous image against a partial data directory.
    local rollback_failed=0
    if ! systemctl stop lootscraper >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update data failed; snapshots are kept in /opt/lootscraper/data.pre-update and /opt/lootscraper/data.restore - stop the service manually, restore the snapshot, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
      if [[ ! -f /opt/lootscraper/.env.pre-update ]]; then
        msg_error "Pre-update pin backup /opt/lootscraper/.env.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting ${APP}."
        rollback_failed=1
      elif ! cp /opt/lootscraper/.env.pre-update /opt/lootscraper/.env 2>/dev/null; then
        msg_error "Restoring the ${current_version} pin from /opt/lootscraper/.env.pre-update failed; snapshots are kept - restore it manually before starting ${APP}."
        rollback_failed=1
      fi
    fi
    if [[ "$rollback_failed" -eq 0 && -d /opt/lootscraper/data.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection if
      # restoring itself fails; it is removed only on the success path.
      # A partial copy (e.g. disk-full/EFBIG mid-cp) must never be
      # activated: require cp -a to succeed before any move below.
      rm -rf /opt/lootscraper/data.restore
      if ! mkdir /opt/lootscraper/data.restore 2>/dev/null; then
        msg_error "Creating /opt/lootscraper/data.restore failed; it is kept at /opt/lootscraper/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif ! cp -a /opt/lootscraper/data.pre-update/. /opt/lootscraper/data.restore/; then
        msg_error "Restoring the pre-update data failed; it is kept at /opt/lootscraper/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif [[ ! -f /opt/lootscraper/data.restore/config.yaml ]]; then
        msg_error "Restored data is missing config.yaml; it is kept at /opt/lootscraper/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      else
        rm -rf /opt/lootscraper/data.failed
        if ! mv /opt/lootscraper/data /opt/lootscraper/data.failed 2>/dev/null; then
          msg_error "Preserving the failed live data directory failed; snapshots are in /opt/lootscraper/data.pre-update and /opt/lootscraper/data.restore - restore manually."
          rollback_failed=1
        elif ! mv /opt/lootscraper/data.restore /opt/lootscraper/data; then
          msg_error "Activating the restored data directory failed; snapshots are in /opt/lootscraper/data.failed, /opt/lootscraper/data.pre-update and /opt/lootscraper/data.restore."
          rollback_failed=1
        fi
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and recovery snapshots were kept. Resolve the errors above, restore /opt/lootscraper/data.pre-update (and /opt/lootscraper/.env.pre-update) manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/lootscraper -f /opt/lootscraper/docker-compose.yml up -d; then
      msg_error "Restored pin/data but recreating the ${current_version} deployment failed; snapshots are kept in /opt/lootscraper/data.pre-update - recreate it manually (docker compose up -d in /opt/lootscraper), then remove the snapshot."
      exit 1
    fi
    if ! systemctl start lootscraper >/dev/null 2>&1; then
      msg_error "Restored pin/data but the ${current_version} service failed to restart; snapshots are kept in /opt/lootscraper/data.pre-update - check journalctl -u lootscraper, then remove the snapshot once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored
    # container started LootScraper. Poll the same bounded window
    # the update path uses, and consume the recovery files ONLY
    # after the restored service is ready: if it never becomes
    # ready, keep both snapshots (which block the next update via
    # the guard below) instead of deleting the pristine copy and
    # letting a retry snapshot the unready data over it.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < restore_deadline)); do
      if lootscraper_ready; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin/data but ${APP} ${current_version} did not become ready; snapshots are kept in /opt/lootscraper/data.pre-update and /opt/lootscraper/.env.pre-update - check journalctl -u lootscraper -n 50 and docker logs lootscraper, verify the data directory, remove the snapshots once running, then re-run the updater if needed."
      exit 1
    fi
    # Restoration and restart proven: the snapshot is consumed
    # (the displaced migrated data stays in data.failed
    # until the next proven update). A failed rollback above keeps
    # data.pre-update, which blocks the next update below.
    rm -rf /opt/lootscraper/data.pre-update
    rm -f /opt/lootscraper/.env.pre-update
    exit 1
  }

  # A leftover pre-update snapshot means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE stopping the service, backing up .env or
  # snapshotting: any of those would overwrite the retained recovery
  # copies (the pristine pin backup and/or data) with the current
  # live state. The operator resolves recovery manually, verifies the
  # live data directory, removes the snapshots, then re-runs this
  # updater; the service state is left untouched here.
  if [[ -e /opt/lootscraper/data.pre-update || -e /opt/lootscraper/data.restore || -f /opt/lootscraper/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/opt/lootscraper/data.pre-update, /opt/lootscraper/data.restore and/or /opt/lootscraper/.env.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live data directory, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop lootscraper
  msg_ok "Stopped ${APP} Service"

  cp /opt/lootscraper/.env /opt/lootscraper/.env.pre-update || {
    msg_error "Failed to back up /opt/lootscraper/.env; restarting the service unchanged."
    rm -f /opt/lootscraper/.env.pre-update
    systemctl start lootscraper || true
    exit 1
  }

  # Snapshot the data directory while the service is stopped, before the
  # new version can migrate the database: a rollback that only restored
  # the pin could restart the old image against a migrated database.
  # cp -a preserves permissions (config.yaml holds bot tokens);
  # the snapshot is kept until the update is proven.
  if ! cp -a /opt/lootscraper/data /opt/lootscraper/data.pre-update; then
    msg_error "Failed to snapshot the ${APP} data directory; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    rm -rf /opt/lootscraper/data.pre-update
    rm -f /opt/lootscraper/.env.pre-update
    systemctl start lootscraper || true
    exit 1
  fi

  {
    printf 'LOOTSCRAPER_VERSION=%s\n' "$latest_version"
    printf 'LOOTSCRAPER_DIGEST=%s\n' "$latest_digest"
  } >/opt/lootscraper/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/lootscraper -f /opt/lootscraper/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin/data
  # instead of exiting through catch_errors (errexit) with the new pin
  # recorded and the service stopped.
  systemctl start lootscraper || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the container is running, its SQLite
  # database exists, and its own startup log line has appeared before
  # reporting success. On timeout restore the previous pin and data,
  # rather than claiming a broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if lootscraper_ready; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready (check: journalctl -u lootscraper -n 50 and docker logs lootscraper)."
    rollback
  fi
  rm -f /opt/lootscraper/.env.pre-update
  rm -rf /opt/lootscraper/data.pre-update /opt/lootscraper/data.restore /opt/lootscraper/data.failed
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} LootScraper has no web interface or listening port. It scrapes free-game offers on internal schedules and writes RSS/HTML feed files to /opt/lootscraper/data inside the container.${CL}"
echo -e "${INFO}${YW} Serve that directory with your own static file server or reverse proxy, or enable FTP upload / Telegram / Discord notifications in /opt/lootscraper/data/config.yaml and restart the lootscraper service.${CL}"
