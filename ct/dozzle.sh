#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/amir20/dozzle

APP="Dozzle"
var_tags="${var_tags:-monitoring;logs;docker}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/dozzle-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="dozzle"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/dozzle/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version docker_gid latest_line latest_version latest_digest
  current_version="$(sed -n 's/^DOZZLE_VERSION=//p' /opt/dozzle/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/dozzle/.env; refusing to update blind."
    exit 1
  }
  # The docker group id is specific to this container (read from the
  # socket at install time) and must survive every pin bump: without it
  # the new container cannot read the group-restricted socket.
  docker_gid="$(sed -n 's/^DOZZLE_DOCKER_GID=//p' /opt/dozzle/.env 2>/dev/null | head -n 1)"
  [[ "$docker_gid" =~ ^[0-9]+$ ]] || {
    msg_error "Cannot read the docker group id from /opt/dozzle/.env; refusing to update blind."
    exit 1
  }

  # Upstream ships Dozzle only as the amir20/dozzle Docker image (the
  # GitHub releases carry no binary assets), so "latest" is the newest
  # vX.Y.Z tag on Docker Hub together with the digest published for
  # that tag. Resolve both before touching the running service;
  # anything unparseable fails closed and leaves the installed version
  # running.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/amir20/dozzle/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  latest_version="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  [[ "$latest_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A manual pin to an older tag must never be silently "updated"
  # backwards; refuse to move below the installed version.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin (the /data bind mount is never touched by
  # an update, so no data snapshot is needed), then recreates the
  # previous deployment. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/dozzle/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/dozzle/.env.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/dozzle/.env.pre-update /opt/dozzle/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/dozzle/.env.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/dozzle -f /opt/dozzle/docker-compose.yml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/dozzle/.env.pre-update - recreate it manually (docker compose up -d in /opt/dozzle), then remove the backup."
      exit 1
    fi
    if ! systemctl start dozzle >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/dozzle/.env.pre-update - check journalctl -u dozzle, then remove the backup once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored server
    # accepts requests. Poll the web UI with the same bounded window
    # the update path uses, and consume the pin backup ONLY after the
    # restored service is ready: if it never becomes ready, keep the
    # backup (which blocks the next update via the guard below)
    # instead of deleting the only copy of the previous pin.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < restore_deadline)); do
      if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/ >/dev/null 2>&1; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port 8080; the pin backup is kept in /opt/dozzle/.env.pre-update - check journalctl -u dozzle -n 50, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/dozzle/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE backing up .env or stopping anything:
  # overwriting it would destroy the retained previous pin. The
  # operator resolves recovery manually, verifies the live pin,
  # removes the backup, then re-runs this updater; the service state
  # is left untouched here.
  if [[ -f /opt/dozzle/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/dozzle/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/dozzle/.env, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop dozzle
  msg_ok "Stopped ${APP} Service"

  cp /opt/dozzle/.env /opt/dozzle/.env.pre-update || {
    msg_error "Failed to back up /opt/dozzle/.env; restarting the service unchanged."
    rm -f /opt/dozzle/.env.pre-update
    systemctl start dozzle || true
    exit 1
  }

  {
    printf 'DOZZLE_VERSION=%s\n' "$latest_version"
    printf 'DOZZLE_DIGEST=%s\n' "$latest_digest"
    printf 'DOZZLE_DOCKER_GID=%s\n' "$docker_gid"
  } >/opt/dozzle/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/dozzle -f /opt/dozzle/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start dozzle || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until Dozzle's web UI answers before reporting
  # success. On timeout restore the previous pin, rather than claiming
  # a broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/ >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 8080 (check: journalctl -u dozzle -n 50)."
    rollback
  fi
  rm -f /opt/dozzle/.env.pre-update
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} No login is configured by default: anyone who can reach port 8080 can view this container's Docker logs. Put Dozzle behind an authenticated reverse proxy, or generate a user (see the Dozzle authentication guide) before exposing it beyond a trusted network.${CL}"
