#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/codeproject/CodeProject.AI-Server

APP="CodeProject.AI Server"
var_tags="${var_tags:-ai;vision;object-detection}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/codeproject-ai-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="codeproject-ai"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/codeproject-ai/docker-compose.yml || ! -f /opt/codeproject-ai/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version current_digest latest_version latest_digest latest_line
  current_version="$(sed -n 's/^CODEPROJECT_AI_VERSION=//p' /opt/codeproject-ai/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/codeproject-ai/.env; refusing to update blind."
    exit 1
  }
  current_digest="$(sed -n 's/^CODEPROJECT_AI_DIGEST=//p' /opt/codeproject-ai/.env 2>/dev/null | head -n 1)"
  [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Cannot read the installed ${APP} image digest from /opt/codeproject-ai/.env; refusing to update blind."
    exit 1
  }

  # Upstream publishes the CPU server as the codeproject/ai-server Docker
  # image (see the Running-in-Docker docs linked in the installer), so
  # "latest" is the newest x.y.z tag on Docker Hub together with the
  # digest published for that tag. Resolve both before touching the
  # running service; anything unparseable fails closed and leaves the
  # installed version running. The resolver deliberately tracks only the
  # plain x.y.z CPU tags: the cuda*/arm64/rpi64 variant tags are separate
  # images this installer does not deploy (see the frontend notes).
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/codeproject/ai-server/tags?page_size=100' |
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

  # Upstream does not support downgrades, and a new server version may
  # migrate the settings in place. Never move to an older tag than the
  # one installed (e.g. after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Bounded readiness probe: the systemd unit is oneshot around
  # docker compose, so is-active proves little. Poll the server's own
  # dashboard/API root on 32168 until it answers before claiming any
  # start (new image or restored pin) succeeded.
  probe_codeproject_ai_ready() {
    local probe_deadline
    probe_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < probe_deadline)); do
      if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:32168/ >/dev/null 2>&1; then
        return 0
      fi
      sleep 3
    done
    return 1
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin and the pre-update settings snapshot
  # (copied back only while the service is stopped), then recreates
  # the previous deployment. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped. The downloaded modules
  # in /opt/codeproject-ai/modules are deliberately not snapshotted:
  # they are a large, re-downloadable cache on a bind mount the update
  # never rewrites, unlike the settings data restored here.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and settings, then restarting."
    # Every prerequisite is checked: if the stop, the pin restore or
    # any settings move/copy fails, keep the snapshots, leave the
    # service stopped and report manual recovery instead of starting
    # the previous image against a partial settings directory.
    local rollback_failed=0
    if ! systemctl stop codeproject-ai >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update settings failed; snapshots are kept in /opt/codeproject-ai/data.pre-update and /opt/codeproject-ai/data.restore - stop the service manually, restore the snapshot, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
      if [[ ! -f /opt/codeproject-ai/.env.pre-update ]]; then
        msg_error "Pre-update pin backup /opt/codeproject-ai/.env.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting ${APP}."
        rollback_failed=1
      elif ! cp /opt/codeproject-ai/.env.pre-update /opt/codeproject-ai/.env 2>/dev/null; then
        msg_error "Restoring the ${current_version} pin from /opt/codeproject-ai/.env.pre-update failed; snapshots are kept - restore it manually before starting ${APP}."
        rollback_failed=1
      fi
    fi
    if [[ "$rollback_failed" -eq 0 && -d /opt/codeproject-ai/data.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection if
      # restoring itself fails; it is removed only on the success path.
      # A partial copy (e.g. disk-full/EFBIG mid-cp) must never be
      # activated: require cp -a to succeed before any move below.
      rm -rf /opt/codeproject-ai/data.restore
      if ! mkdir /opt/codeproject-ai/data.restore 2>/dev/null; then
        msg_error "Creating /opt/codeproject-ai/data.restore failed; it is kept at /opt/codeproject-ai/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif ! cp -a /opt/codeproject-ai/data.pre-update/. /opt/codeproject-ai/data.restore/; then
        msg_error "Restoring the pre-update settings failed; it is kept at /opt/codeproject-ai/data.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      else
        rm -rf /opt/codeproject-ai/data.failed
        if ! mv /opt/codeproject-ai/data /opt/codeproject-ai/data.failed 2>/dev/null; then
          msg_error "Preserving the failed live settings directory failed; snapshots are in /opt/codeproject-ai/data.pre-update and /opt/codeproject-ai/data.restore - restore manually."
          rollback_failed=1
        elif ! mv /opt/codeproject-ai/data.restore /opt/codeproject-ai/data; then
          msg_error "Activating the restored settings directory failed; snapshots are in /opt/codeproject-ai/data.failed, /opt/codeproject-ai/data.pre-update and /opt/codeproject-ai/data.restore."
          rollback_failed=1
        fi
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and recovery snapshots were kept. Resolve the errors above, restore /opt/codeproject-ai/data.pre-update (and /opt/codeproject-ai/.env.pre-update) manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/codeproject-ai -f /opt/codeproject-ai/docker-compose.yml up -d; then
      msg_error "Restored pin/settings but recreating the ${current_version} deployment failed; snapshots are kept in /opt/codeproject-ai/data.pre-update - recreate it manually (docker compose up -d in /opt/codeproject-ai), then remove the snapshot."
      exit 1
    fi
    if ! systemctl start codeproject-ai >/dev/null 2>&1; then
      msg_error "Restored pin/settings but the ${current_version} service failed to restart; snapshots are kept in /opt/codeproject-ai/data.pre-update - check journalctl -u codeproject-ai, then remove the snapshot once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored server
    # answers on 32168. Poll it with the same bounded window the
    # update path uses, and consume the recovery files ONLY after the
    # restored service is ready: if it never becomes ready, keep both
    # snapshots (which block the next update via the guard below)
    # instead of deleting the pristine copy and letting a retry
    # snapshot the unready settings over it.
    if ! probe_codeproject_ai_ready; then
      msg_error "Restored pin/settings but ${APP} ${current_version} did not become ready on port 32168; snapshots are kept in /opt/codeproject-ai/data.pre-update and /opt/codeproject-ai/.env.pre-update - check journalctl -u codeproject-ai -n 50, verify the settings directory, remove the snapshots once running, then re-run the updater if needed."
      exit 1
    fi
    # Restoration and restart proven: the snapshot is consumed (the
    # displaced migrated settings stay in data.failed until the next
    # proven update). A failed rollback above keeps data.pre-update,
    # which blocks the next update below.
    rm -rf /opt/codeproject-ai/data.pre-update
    rm -f /opt/codeproject-ai/.env.pre-update
    exit 1
  }

  # A leftover pre-update snapshot means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE pulling, stopping the service, backing
  # up .env or snapshotting: any of those would overwrite the retained
  # recovery copies (the pristine pin backup and/or settings) with the
  # current live state. The operator resolves recovery manually,
  # verifies the live settings, removes the snapshots, then re-runs
  # this updater; the service state is left untouched here.
  if [[ -e /opt/codeproject-ai/data.pre-update || -e /opt/codeproject-ai/data.restore || -f /opt/codeproject-ai/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/opt/codeproject-ai/data.pre-update, /opt/codeproject-ai/data.restore and/or /opt/codeproject-ai/.env.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live settings, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Fetch the new image BEFORE stopping the service: while the current
  # version keeps serving, a failed pull (network, registry, disk)
  # aborts the update with the service untouched and no pin written.
  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker pull "codeproject/ai-server:${latest_version}@${latest_digest}"; then
    msg_error "Pulling ${APP} ${latest_version} failed before the update began; ${current_version} is still running unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Stopping ${APP} Service"
  systemctl stop codeproject-ai
  msg_ok "Stopped ${APP} Service"

  cp /opt/codeproject-ai/.env /opt/codeproject-ai/.env.pre-update || {
    msg_error "Failed to back up /opt/codeproject-ai/.env; restarting the service unchanged."
    rm -f /opt/codeproject-ai/.env.pre-update
    systemctl start codeproject-ai || true
    exit 1
  }

  # Snapshot the settings while the service is stopped, before the new
  # version can migrate them: a rollback that only restored the pin
  # could restart the old image against migrated settings. cp -a
  # preserves the bind mount root and permissions; the snapshot is
  # kept until the update is proven ready.
  if ! cp -a /opt/codeproject-ai/data /opt/codeproject-ai/data.pre-update; then
    msg_error "Failed to snapshot the ${APP} settings; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    rm -rf /opt/codeproject-ai/data.pre-update
    rm -f /opt/codeproject-ai/.env.pre-update
    systemctl start codeproject-ai || true
    exit 1
  fi

  # Rewrite only the two pin lines; TZ and any operator-added variables
  # in .env survive the update untouched.
  sed -i "s/^CODEPROJECT_AI_VERSION=.*/CODEPROJECT_AI_VERSION=${latest_version}/" /opt/codeproject-ai/.env
  sed -i "s/^CODEPROJECT_AI_DIGEST=.*/CODEPROJECT_AI_DIGEST=${latest_digest}/" /opt/codeproject-ai/.env

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin/settings
  # instead of exiting through catch_errors (errexit) with the new pin
  # recorded and the service stopped.
  systemctl start codeproject-ai || rollback

  if ! probe_codeproject_ai_ready; then
    msg_error "${APP} ${latest_version} did not become ready on port 32168 (check: journalctl -u codeproject-ai -n 50)."
    rollback
  fi
  rm -f /opt/codeproject-ai/.env.pre-update
  rm -rf /opt/codeproject-ai/data.pre-update /opt/codeproject-ai/data.restore /opt/codeproject-ai/data.failed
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:32168${CL}"
echo -e "${INFO}${YW} Install AI modules from the dashboard after first start; downloaded modules persist in /opt/codeproject-ai/modules.${CL}"
