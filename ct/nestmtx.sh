#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/NestMTX/app

APP="NestMTX"
var_tags="${var_tags:-camera;nest;rtsp;streaming}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/nestmtx-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="nestmtx"
var_install="${NSAPP}-install"
color
catch_errors

# NestMTX ships no dedicated health endpoint (its routes are /api/* plus
# the static GUI), so readiness is the HTTP listener on port 2000
# answering at all (any HTTP status, not just 200). Bounded by an
# overall deadline; each probe by its own timeouts.
function nestmtx_wait_http() {
  local ready=0 deadline http_code
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    http_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:2000/ 2>/dev/null || true)"
    if [[ -n "${http_code}" && "${http_code}" != "000" ]]; then
      ready=1
      break
    fi
    sleep 3
  done
  [[ "${ready}" == "1" ]]
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/nestmtx/docker-compose.yml || ! -f /opt/nestmtx/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version current_image current_digest current_app_key
  current_version="$(sed -n 's/^NESTMTX_VERSION=//p' /opt/nestmtx/.env 2>/dev/null | head -n 1)"
  current_image="$(sed -n 's/^NESTMTX_IMAGE=//p' /opt/nestmtx/.env 2>/dev/null | head -n 1)"
  current_digest="$(sed -n 's/^NESTMTX_DIGEST=//p' /opt/nestmtx/.env 2>/dev/null | head -n 1)"
  current_app_key="$(sed -n 's/^APP_KEY=//p' /opt/nestmtx/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$current_image" =~ ^nestmtx/(amd64|arm64)$ ]] &&
    [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] &&
    [[ "$current_app_key" =~ ^[A-Za-z0-9+/=_-]{16,128}$ ]] || {
      msg_error "Cannot read a valid installed ${APP} pin (version/image/digest/APP_KEY) from /opt/nestmtx/.env; refusing to update blind."
      exit 1
    }

  # Upstream ships NestMTX only as the per-architecture nestmtx/amd64
  # and nestmtx/arm64 Docker Hub images (no release binaries), so
  # "latest" is the newest vX.Y.Z tag on Docker Hub for the installed
  # architecture together with the digest published for that tag.
  # Resolve both before touching the running service; anything
  # unparseable fails closed and leaves the installed version running.
  local latest_line latest_version latest_digest
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/${current_image}/tags?page_size=100" |
    jq -r '.results[]? | select(.name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)" || latest_line=""
  latest_version="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  [[ "$latest_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" && "$latest_digest" == "$current_digest" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A new server version may migrate the SQLite database in the data
  # directory in place; never move to an older tag than the one
  # installed (e.g. after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # A leftover pre-update snapshot means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE stopping the service, backing up .env or
  # snapshotting: any of those would overwrite the retained recovery
  # copies with the current live state. The operator resolves recovery
  # manually, verifies the live data, removes the snapshots, then
  # re-runs this updater; the service state is left untouched here.
  if [[ -e /opt/nestmtx/data.pre-update || -e /opt/nestmtx/data.restore || -f /opt/nestmtx/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/opt/nestmtx/data.pre-update, /opt/nestmtx/data.restore and/or /opt/nestmtx/.env.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live data, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  # Pull the new image before touching the running service: a failed
  # pull (registry outage, unknown tag) leaves the current release
  # serving and needs no rollback.
  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker pull "${current_image}:${latest_version}@${latest_digest}"; then
    msg_error "Pulling ${APP} ${latest_version} failed; leaving ${current_version} unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin (including APP_KEY) and the pre-update
  # data snapshot (copied back only while the service is stopped), then
  # recreates the previous deployment. Every start in the update path
  # is guarded through here: catch_errors sets errexit, so a bare
  # systemctl start failure would exit before any rollback ran and
  # leave the new pin recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and data, then restarting."
    # Every prerequisite is checked: if the stop, the pin restore or
    # any data move/copy fails, keep the snapshots, leave the service
    # stopped and report manual recovery instead of starting the
    # previous image against a partial data directory.
    local rollback_failed=0
    if ! systemctl stop nestmtx >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update data failed; snapshots are kept in /opt/nestmtx/data.pre-update and /opt/nestmtx/data.restore - stop the service manually, restore the snapshot, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "${rollback_failed}" -eq 0 ]]; then
      if [[ ! -f /opt/nestmtx/.env.pre-update ]]; then
        msg_error "Pre-update pin backup /opt/nestmtx/.env.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting ${APP}."
        rollback_failed=1
      elif ! cp /opt/nestmtx/.env.pre-update /opt/nestmtx/.env 2>/dev/null; then
        msg_error "Restoring the ${current_version} pin from /opt/nestmtx/.env.pre-update failed; snapshots are kept - restore it manually before starting ${APP}."
        rollback_failed=1
      fi
    fi
    if [[ "${rollback_failed}" -eq 0 && -d /opt/nestmtx/data.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection if
      # restoring itself fails; it is removed only on the success path.
      # A partial copy (e.g. disk-full mid-cp) must never be activated:
      # require cp -a to succeed before any move below.
      rm -rf /opt/nestmtx/data.restore
      if ! install -d -m 0755 /opt/nestmtx/data.restore 2>/dev/null; then
        msg_error "Creating /opt/nestmtx/data.restore failed; it is kept at /opt/nestmtx/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif ! cp -a /opt/nestmtx/data.pre-update/. /opt/nestmtx/data.restore/; then
        msg_error "Restoring the pre-update data failed; it is kept at /opt/nestmtx/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      else
        rm -rf /opt/nestmtx/data.failed
        if ! mv /opt/nestmtx/data /opt/nestmtx/data.failed 2>/dev/null; then
          msg_error "Preserving the failed live data failed; snapshots are in /opt/nestmtx/data.pre-update and /opt/nestmtx/data.restore - restore manually."
          rollback_failed=1
        elif ! mv /opt/nestmtx/data.restore /opt/nestmtx/data; then
          msg_error "Activating the restored data failed; snapshots are in /opt/nestmtx/data.failed, /opt/nestmtx/data.pre-update and /opt/nestmtx/data.restore."
          rollback_failed=1
        fi
      fi
    fi
    if [[ "${rollback_failed}" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and recovery snapshots were kept. Resolve the errors above, restore /opt/nestmtx/data.pre-update (and /opt/nestmtx/.env.pre-update) manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/nestmtx -f /opt/nestmtx/docker-compose.yml up -d; then
      msg_error "Restored pin/data but recreating the ${current_version} deployment failed; snapshots are kept in /opt/nestmtx/data.pre-update - recreate it manually (docker compose up -d in /opt/nestmtx), then remove the snapshot."
      exit 1
    fi
    if ! systemctl start nestmtx >/dev/null 2>&1; then
      msg_error "Restored pin/data but the ${current_version} service failed to restart; snapshots are kept in /opt/nestmtx/data.pre-update - check journalctl -u nestmtx, then remove the snapshot once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored server
    # answers HTTP. Consume the recovery files ONLY after the restored
    # service is ready: if it never becomes ready, keep both snapshots
    # (which block the next update via the guard above) instead of
    # deleting the pristine copy and letting a retry snapshot the
    # unready data over it.
    if ! nestmtx_wait_http; then
      msg_error "Restored pin/data but ${APP} ${current_version} did not become ready on port 2000; snapshots are kept in /opt/nestmtx/data.pre-update and /opt/nestmtx/.env.pre-update - check journalctl -u nestmtx -n 50, verify the data, remove the snapshots once running, then re-run the updater if needed."
      exit 1
    fi
    rm -rf /opt/nestmtx/data.pre-update
    rm -f /opt/nestmtx/.env.pre-update
    exit 1
  }

  msg_info "Stopping ${APP} Service"
  systemctl stop nestmtx
  msg_ok "Stopped ${APP} Service"

  cp /opt/nestmtx/.env /opt/nestmtx/.env.pre-update || {
    msg_error "Failed to back up /opt/nestmtx/.env; restarting the service unchanged."
    rm -f /opt/nestmtx/.env.pre-update
    systemctl start nestmtx || true
    exit 1
  }

  # Snapshot the data directory while the service is stopped, before
  # the new version can migrate the database in place: a rollback that
  # only restored the pin could restart the old image against migrated
  # data. cp -a preserves the bind mount root and permissions; the
  # snapshot is kept until the update is proven.
  if ! cp -a /opt/nestmtx/data /opt/nestmtx/data.pre-update; then
    msg_error "Failed to snapshot the ${APP} data; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    rm -rf /opt/nestmtx/data.pre-update
    rm -f /opt/nestmtx/.env.pre-update
    systemctl start nestmtx || true
    exit 1
  fi

  {
    printf 'NESTMTX_VERSION=%s\n' "$latest_version"
    printf 'NESTMTX_IMAGE=%s\n' "$current_image"
    printf 'NESTMTX_DIGEST=%s\n' "$latest_digest"
    printf 'APP_KEY=%s\n' "$current_app_key"
  } >/opt/nestmtx/.env
  chmod 0600 /opt/nestmtx/.env

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin/data instead
  # of exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start nestmtx || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the NestMTX HTTP listener answers before
  # reporting success. On timeout restore the previous pin and data,
  # rather than claiming a broken update worked.
  if ! nestmtx_wait_http; then
    msg_error "${APP} ${latest_version} did not become ready on port 2000 (check: journalctl -u nestmtx -n 50)."
    rollback
  fi
  rm -f /opt/nestmtx/.env.pre-update
  rm -rf /opt/nestmtx/data.pre-update /opt/nestmtx/data.restore /opt/nestmtx/data.failed
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:2000${CL}"
echo -e "${INFO}${YW} Default login (upstream): nestmtx / nestmtx - change the password immediately.${CL}"
echo -e "${INFO}${YW} Config: /opt/nestmtx/docker-compose.yml (APP_KEY in /opt/nestmtx/.env, mode 0600 - back both up with the data dir).${CL}"
