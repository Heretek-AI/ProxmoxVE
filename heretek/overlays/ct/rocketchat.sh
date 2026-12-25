#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/RocketChat/Rocket.Chat

APP="Rocket.Chat"
var_tags="${var_tags:-chat;messaging;collaboration}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2); the stack
# publishes only Rocket.Chat on container port 3000.
var_nesting="${var_nesting:-1}"

# Only exported variables reach the install script through lxc-attach.
# ROOT_URL defaults empty here on purpose: the install script falls back
# to this container's IP (http://<ip>:3000) for LAN first access, and an
# empty value keeps `update_script` use below from re-deriving it.
export var_rocketchat_root_url="${var_rocketchat_root_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/rocketchat-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="rocketchat"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/rocketchat/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_version latest_digest current_major latest_major
  current_version="$(sed -n 's/^ROCKETCHAT_VERSION=//p' /opt/rocketchat/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/rocketchat/.env; refusing to update blind."
    exit 1
  }
  current_major="${current_version%%.*}"

  # Upstream ships Rocket.Chat as the Docker Official Image
  # (library/rocket.chat on Docker Hub; the same release is also
  # published as rocketchat/rocket.chat and at
  # registry.rocket.chat/rocketchat/rocket.chat), so "latest" is the
  # newest tag of the installed 8.x series on Docker Hub together
  # with its published digest. Resolve both before touching the
  # running service; anything unparseable fails closed and leaves
  # the installed version running. The major series is locked to
  # the installed one: a cross-major jump can change the required
  # MongoDB/Node versions (8.x requires MongoDB 8.0 - see the
  # installer notes), so it needs upstream's update guidelines,
  # not a blind recreate.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/library/rocket.chat/tags?page_size=100&name=${current_major}." |
    jq -r --arg major "$current_major" '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | select((.name | split(".")[0]) == $major) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  latest_version="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} ${current_major}.x image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }
  latest_major="${latest_version%%.*}"
  if [[ "$latest_major" != "$current_major" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is outside the installed ${current_major}.x series; refusing a cross-major jump (follow upstream's Rocket.Chat update guidelines, including any MongoDB version change, instead)."
    exit 1
  fi

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # Upstream migrates the database in place on startup and does not
  # support downgrades. Never move to an older tag than the one
  # installed (e.g. after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin, recreates the previous deployment, then
  # polls HTTP readiness with the same bounded window the update path
  # uses. The pin backup is consumed ONLY after the restored service
  # answers, so a failed rollback keeps it and blocks the next update
  # (see the guard below) instead of retrying against a migrated
  # database. Note the database itself is migrated in place on first
  # start of a new version: restoring the pin restarts the previous
  # image, but operators must still snapshot the MongoDB data, the
  # uploads and the .env before updating (upstream update docs) -
  # see the frontend notes.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and restarting."
    local rollback_failed=0
    if ! systemctl stop rocketchat >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the previous pin failed; the pin backup is kept in /opt/rocketchat/.env.pre-update - stop the service manually, restore the pin, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
      if [[ ! -f /opt/rocketchat/.env.pre-update ]]; then
        msg_error "Pre-update pin backup /opt/rocketchat/.env.pre-update is missing; it is kept for manual recovery - restore the ${current_version} pin manually before starting ${APP}."
        rollback_failed=1
      elif ! cp /opt/rocketchat/.env.pre-update /opt/rocketchat/.env 2>/dev/null; then
        msg_error "Restoring the ${current_version} pin from /opt/rocketchat/.env.pre-update failed; the backup is kept - restore it manually before starting ${APP}."
        rollback_failed=1
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and the pin backup was kept. Restore /opt/rocketchat/.env.pre-update manually, then start ${APP}. Re-running this updater while the backup remains will refuse to overwrite it."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/rocketchat -f /opt/rocketchat/docker-compose.yml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/rocketchat/.env.pre-update - recreate it manually (docker compose up -d in /opt/rocketchat), then remove the backup."
      exit 1
    fi
    if ! systemctl start rocketchat >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; snapshots are kept in /opt/rocketchat/.env.pre-update - check journalctl -u rocketchat, then remove the backup once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored server
    # accepts requests. Poll HTTP readiness with the same bounded
    # window the update path uses, and consume the pin backup ONLY
    # after the restored service is ready.
    local restored=0 restore_deadline restore_code
    restore_deadline=$(($(date +%s) + 600))
    while (($(date +%s) < restore_deadline)); do
      restore_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/ 2>/dev/null || true)"
      if [[ "$restore_code" != "000" && -n "$restore_code" ]]; then
        restored=1
        break
      fi
      sleep 5
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port 3000; the pin backup is kept in /opt/rocketchat/.env.pre-update - check journalctl -u rocketchat -n 50 and docker logs rocketchat, verify the deployment, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/rocketchat/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (a failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE stopping the service or backing up .env:
  # either would overwrite the retained recovery copy with the current
  # live state. The operator resolves recovery manually, verifies the
  # live deployment, removes the backup, then re-runs this updater;
  # the service state is left untouched here.
  if [[ -f /opt/rocketchat/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left a recovery snapshot (/opt/rocketchat/.env.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live deployment, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop rocketchat
  msg_ok "Stopped ${APP} Service"

  cp /opt/rocketchat/.env /opt/rocketchat/.env.pre-update || {
    msg_error "Failed to back up /opt/rocketchat/.env; restarting the service unchanged."
    rm -f /opt/rocketchat/.env.pre-update
    systemctl start rocketchat || true
    exit 1
  }
  chmod 600 /opt/rocketchat/.env.pre-update

  # Rewrite only the version pin; every other .env line (ROOT_URL,
  # MongoDB/NATS pins) is preserved verbatim. Rebuild through a temp
  # file so a failed write cannot truncate the live .env, and swap
  # atomically.
  if ! {
    while IFS= read -r line; do
      case "$line" in
      ROCKETCHAT_VERSION=*) printf 'ROCKETCHAT_VERSION=%s\n' "$latest_version" ;;
      ROCKETCHAT_DIGEST=*) printf 'ROCKETCHAT_DIGEST=%s\n' "$latest_digest" ;;
      *) printf '%s\n' "$line" ;;
      esac
    done </opt/rocketchat/.env.pre-update
  } >/opt/rocketchat/.env.new; then
    msg_error "Failed to write the new ${APP} pin; restoring the previous pin and restarting unchanged."
    rm -f /opt/rocketchat/.env.new
    rollback
  fi
  chmod 600 /opt/rocketchat/.env.new
  mv /opt/rocketchat/.env.new /opt/rocketchat/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/rocketchat -f /opt/rocketchat/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start rocketchat || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until Rocket.Chat answers HTTP on port 3000
  # before reporting success. On timeout restore the previous pin,
  # rather than claiming a broken update worked. First start after a
  # version bump runs the in-place database migration, hence the
  # long window.
  local ready=0 deadline code
  deadline=$(($(date +%s) + 600))
  while (($(date +%s) < deadline)); do
    code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/ 2>/dev/null || true)"
    if [[ "$code" != "000" && -n "$code" ]]; then
      ready=1
      break
    fi
    sleep 5
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 3000 (check: journalctl -u rocketchat -n 50, docker logs rocketchat)."
    rollback
  fi
  rm -f /opt/rocketchat/.env.pre-update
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
rocketchat_url="${var_rocketchat_root_url:-http://${IP}:3000}"
echo -e "${TAB}${GATEWAY}${BGN}${rocketchat_url}${CL}"
echo -e "${INFO}${YW} The first browser user completes the setup wizard and becomes the initial administrator (no seeded admin account). Set ROOT_URL in /opt/rocketchat/.env to your real https:// domain and restart the rocketchat service before exposing this workspace beyond your LAN.${CL}"
