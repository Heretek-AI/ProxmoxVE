#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/FoxxMD/multi-scrobbler

APP="Multi-Scrobbler"
var_tags="${var_tags:-music;scrobbler;lastfm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Upstream documents Docker as the canonical deployment (docs installation:
# foxxmd/multi-scrobbler image, port 9078, bind-mounted /config). There is
# also a documented local Node.js path, but the Docker image is the supported
# production route and the one its healthcheck (/api/version) assumes, so
# this LXC installs Docker inside the guest (unprivileged, nesting enabled,
# cf. ct/whats-up-docker.sh) and runs the pinned image through Compose.
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/multi-scrobbler-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="multi-scrobbler"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/multi-scrobbler/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_version latest_digest
  current_version="$(sed -n 's/^MULTI_SCROBBLER_VERSION=//p' /opt/multi-scrobbler/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/multi-scrobbler/.env; refusing to update blind."
    exit 1
  }

  # Upstream publishes versioned tags on Docker Hub (e.g. 0.21.7) with a
  # manifest digest per tag. Resolve the newest numeric tag and its digest
  # BEFORE touching the running service; anything unparseable fails closed
  # and leaves the installed version serving.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/foxxmd/multi-scrobbler/tags?page_size=100' |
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

  # Never move to an older tag than the one installed (e.g. after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # A leftover pre-update snapshot means a previous rollback did not
  # complete. Refuse a new update BEFORE stopping the service or backing
  # up anything: overwriting the retained recovery copies would destroy
  # the only pristine pre-update state. The operator resolves recovery
  # manually, verifies the live config, removes the snapshots, then
  # re-runs this updater; service state is left untouched here.
  if [[ -e /opt/multi-scrobbler/config.pre-update || -f /opt/multi-scrobbler/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/opt/multi-scrobbler/config.pre-update and/or /opt/multi-scrobbler/.env.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live config, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores the
  # previous version pin and the pre-update config snapshot (copied back
  # only while the service is stopped), then recreates the previous
  # deployment. Every start in the update path is guarded through here:
  # catch_errors sets errexit, so a bare systemctl start failure would
  # exit before any rollback ran and leave the new pin recorded while
  # the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and config, then restarting."
    local rollback_failed=0
    if ! systemctl stop multi-scrobbler >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update config failed; snapshots are kept in /opt/multi-scrobbler/config.pre-update and /opt/multi-scrobbler/.env.pre-update - stop the service manually, restore the snapshot, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
      if [[ ! -f /opt/multi-scrobbler/.env.pre-update ]]; then
        msg_error "Pre-update pin backup /opt/multi-scrobbler/.env.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting ${APP}."
        rollback_failed=1
      elif ! cp /opt/multi-scrobbler/.env.pre-update /opt/multi-scrobbler/.env 2>/dev/null; then
        msg_error "Restoring the ${current_version} pin from /opt/multi-scrobbler/.env.pre-update failed; snapshots are kept - restore it manually before starting ${APP}."
        rollback_failed=1
      fi
    fi
    if [[ "$rollback_failed" -eq 0 && -d /opt/multi-scrobbler/config.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection if
      # restoring itself fails; it is removed only on the success path.
      # A partial copy must never be activated: require cp -a to succeed
      # before any move below.
      rm -rf /opt/multi-scrobbler/config.restore
      if ! mkdir /opt/multi-scrobbler/config.restore 2>/dev/null; then
        msg_error "Creating /opt/multi-scrobbler/config.restore failed; it is kept at /opt/multi-scrobbler/config.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif ! cp -a /opt/multi-scrobbler/config.pre-update/. /opt/multi-scrobbler/config.restore/; then
        msg_error "Restoring the pre-update config failed; it is kept at /opt/multi-scrobbler/config.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      else
        rm -rf /opt/multi-scrobbler/config.failed
        if ! mv /opt/multi-scrobbler/config /opt/multi-scrobbler/config.failed 2>/dev/null; then
          msg_error "Preserving the failed live config failed; snapshots are in /opt/multi-scrobbler/config.pre-update and /opt/multi-scrobbler/config.restore - restore manually."
          rollback_failed=1
        elif ! mv /opt/multi-scrobbler/config.restore /opt/multi-scrobbler/config; then
          msg_error "Activating the restored config failed; snapshots are in /opt/multi-scrobbler/config.pre-update and /opt/multi-scrobbler/config.failed."
          rollback_failed=1
        fi
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and recovery snapshots were kept. Resolve the errors above, restore /opt/multi-scrobbler/config.pre-update (and /opt/multi-scrobbler/.env.pre-update) manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/multi-scrobbler -f /opt/multi-scrobbler/docker-compose.yml up -d; then
      msg_error "Restored pin/config but recreating the ${current_version} deployment failed; snapshots are kept in /opt/multi-scrobbler/config.pre-update - recreate it manually (docker compose up -d in /opt/multi-scrobbler), then remove the snapshot."
      exit 1
    fi
    if ! systemctl start multi-scrobbler >/dev/null 2>&1; then
      msg_error "Restored pin/config but the ${current_version} service failed to restart; snapshots are kept in /opt/multi-scrobbler/config.pre-update - check journalctl -u multi-scrobbler, then remove the snapshot once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a successful
    # systemctl start does not prove the restored server accepts requests.
    # Poll /api/version with the same bounded window the update path uses,
    # and consume the recovery files ONLY after the restored service is
    # ready: if it never becomes ready, keep both snapshots (which block
    # the next update via the guard above) instead of deleting the
    # pristine copy.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < restore_deadline)); do
      if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9078/api/version >/dev/null 2>&1; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin/config but ${APP} ${current_version} did not become ready on port 9078; snapshots are kept in /opt/multi-scrobbler/config.pre-update and /opt/multi-scrobbler/.env.pre-update - check journalctl -u multi-scrobbler -n 50, verify the config, remove the snapshots once running, then re-run the updater if needed."
      exit 1
    fi
    # Restoration and restart proven: consume the snapshots (the displaced
    # failed config stays in config.failed until the next proven update).
    rm -rf /opt/multi-scrobbler/config.pre-update
    rm -f /opt/multi-scrobbler/.env.pre-update
    exit 1
  }

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Pull the new image BEFORE stopping the service: a slow or failed pull
  # leaves the current release serving untouched. The still-pinned compose
  # file names the old tag, so pull the new pinned image explicitly first
  # (tag/digest validated above).
  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker pull "foxxmd/multi-scrobbler:${latest_version}@${latest_digest}"; then
    msg_error "Pulling ${APP} ${latest_version} failed; leaving ${current_version} unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Stopping ${APP} Service"
  systemctl stop multi-scrobbler
  msg_ok "Stopped ${APP} Service"

  cp /opt/multi-scrobbler/.env /opt/multi-scrobbler/.env.pre-update || {
    msg_error "Failed to back up /opt/multi-scrobbler/.env; restarting the service unchanged."
    rm -f /opt/multi-scrobbler/.env.pre-update
    systemctl start multi-scrobbler || true
    exit 1
  }

  # Snapshot the config while the service is stopped, before the new
  # version can migrate or rewrite it: the snapshot is kept until the
  # update is proven (see rollback above). cp -a preserves the bind
  # mount root, ownership (the container runs as 65532:65532) and modes.
  if ! cp -a /opt/multi-scrobbler/config /opt/multi-scrobbler/config.pre-update; then
    msg_error "Failed to snapshot the ${APP} config; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    rm -rf /opt/multi-scrobbler/config.pre-update
    rm -f /opt/multi-scrobbler/.env.pre-update
    systemctl start multi-scrobbler || true
    exit 1
  fi

  {
    printf 'MULTI_SCROBBLER_VERSION=%s\n' "$latest_version"
    printf 'MULTI_SCROBBLER_DIGEST=%s\n' "$latest_digest"
  } >/opt/multi-scrobbler/.env

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin/config instead
  # of exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start multi-scrobbler || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the app's own /api/version endpoint (the
  # same one upstream's Docker HEALTHCHECK probes) answers before
  # reporting success. On timeout restore the previous pin and config,
  # rather than claiming a broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9078/api/version >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 9078 (check: journalctl -u multi-scrobbler -n 50)."
    rollback
  fi
  rm -f /opt/multi-scrobbler/.env.pre-update
  rm -rf /opt/multi-scrobbler/config.pre-update /opt/multi-scrobbler/config.restore /opt/multi-scrobbler/config.failed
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9078${CL}"
echo -e "${INFO}${YW} No sources or clients are configured yet: add them in the web UI, or edit config.json in /opt/multi-scrobbler/config (secrets there are never committed).${CL}"
