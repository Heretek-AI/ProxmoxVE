#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/subnub/myDrive

APP="myDrive"
var_tags="${var_tags:-files;cloud;storage}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_mydrive_version="${var_mydrive_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mydrive-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("mydrive" would
# survive, but pin it explicitly like ct/bewcloud.sh does).
NSAPP="mydrive"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/mydrive/docker-compose.yml || ! -f /opt/mydrive/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # A leftover pre-update snapshot means a previous update failed
  # mid-rollback. Refuse to start (before touching anything) so the
  # retained recovery copies are never overwritten by live state.
  if [[ -d /opt/mydrive/backups/pre-update-pending ]]; then
    msg_error "A previous ${APP} update left a recovery snapshot at /opt/mydrive/backups/pre-update-pending. Resolve it manually (restore the pin and MongoDB dump recorded there if needed), verify the service, remove that directory, then re-run the updater."
    exit 1
  fi

  # Serialize concurrent updater invocations before any pin rewrite.
  # The lock file is deliberately never unlinked; exit closes fd 9.
  exec 9>/var/lock/mydrive-update.lock
  if ! flock -n 9; then
    msg_error "Another ${APP} update is already running; refusing to run concurrently."
    exit 1
  fi

  # Upstream (subnub/myDrive) publishes versioned GitHub releases only
  # up to v4.0.2, while the Docker image kylehoell/mydrive:latest has
  # moved past that tag (its current build is master commit bae5dbb).
  # "Latest" for this app therefore means the digest Docker Hub
  # currently publishes for the `latest` tag; the installed digest is
  # compared against it and an equal digest is a no-op.
  local current_digest latest_digest
  current_digest="$(sed -n 's/^MYDRIVE_DIGEST=//p' /opt/mydrive/.env | head -n 1)"
  [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Cannot read the installed ${APP} image digest from /opt/mydrive/.env; refusing to update blind."
    exit 1
  }

  latest_digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/kylehoell/mydrive/tags/latest' |
    jq -r '.digest // empty')"
  [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve the latest ${APP} image digest from Docker Hub; leaving the installed version unchanged."
    exit 1
  }

  if [[ "$latest_digest" == "$current_digest" ]]; then
    msg_ok "${APP} already at the latest image (${current_digest}); nothing to do."
    exit 0
  fi

  local mongo_user mongo_pass backup_dir ready deadline
  mongo_user="$(sed -n 's/^MONGO_USER=//p' /opt/mydrive/.env | head -n 1)"
  mongo_pass="$(sed -n 's/^MONGO_PASS=//p' /opt/mydrive/.env | head -n 1)"
  [[ -n "$mongo_user" && -n "$mongo_pass" ]] || {
    msg_error "Cannot read the MongoDB credentials from /opt/mydrive/.env; refusing to update blind."
    exit 1
  }

  # Recovery helper: restore the pre-update .env (previous pin plus
  # secrets; file payloads in /opt/mydrive/data are not rewritten by
  # an image update) and restart the previous deployment. The MongoDB
  # dump in the snapshot is kept for manual recovery and never
  # auto-restored (auto-restoring would discard writes the new
  # release accepted). Every start is guarded through here so an
  # errexit exit cannot leave the new pin recorded with the old
  # service stopped.
  rollback() {
    msg_error "${APP} update failed; restoring the previous pin from ${backup_dir}/.env and restarting."
    if ! cp -a "${backup_dir}/.env" /opt/mydrive/.env; then
      msg_error "Restoring /opt/mydrive/.env failed; the previous pin is kept at ${backup_dir}/.env - restore it manually, then start the service."
      exit 1
    fi
    if ! systemctl restart mydrive >/dev/null 2>&1; then
      msg_error "Restored the previous pin but the service failed to restart; check journalctl -u mydrive -n 50."
      exit 1
    fi
    ready=0
    deadline=$(($(date +%s) + 180))
    while (($(date +%s) < deadline)); do
      if curl -fsS --max-time 5 http://127.0.0.1:3000/ >/dev/null 2>&1; then
        ready=1
        break
      fi
      sleep 3
    done
    if [[ "$ready" != "1" ]]; then
      msg_error "Restored the previous pin but ${APP} did not become ready again; the pre-update snapshot is kept at ${backup_dir} for manual recovery."
      exit 1
    fi
    msg_error "Rolled back to the previous ${APP} image; pre-update snapshot retained at ${backup_dir} (previous .env and MongoDB dump) for manual recovery."
    exit 1
  }

  msg_info "Updating ${APP} to image ${latest_digest}"

  # Pull before touching the running stack or the pin: a failed pull
  # (registry outage) leaves the current release serving.
  msg_info "Pulling the new ${APP} image"
  if ! $STD docker pull "kylehoell/mydrive@${latest_digest}"; then
    msg_error "Pull of the new ${APP} image failed; the installed version is unchanged."
    exit 1
  fi
  msg_ok "Pulled the new ${APP} Image"

  backup_dir="/opt/mydrive/backups/pre-update-$(date +%Y%m%d%H%M%S)"
  mkdir -p "$backup_dir" || {
    msg_error "Failed to create the pre-update snapshot directory; aborting unchanged."
    exit 1
  }
  ln -sfn "$backup_dir" /opt/mydrive/backups/pre-update-pending

  msg_info "Stopping ${APP} Service"
  systemctl stop mydrive || rollback
  msg_ok "Stopped ${APP} Service"

  cp -a /opt/mydrive/.env "${backup_dir}/.env" || rollback

  # Snapshot the MongoDB metadata (users/files/folders) with the stack
  # stopped, before the new image can migrate the schema. The file
  # payloads under /opt/mydrive/data are encrypted chunks the app
  # does not rewrite on update, so pin + dump + payloads together are
  # the recovery set.
  msg_info "Snapshotting MongoDB"
  $STD docker compose --project-directory /opt/mydrive -f /opt/mydrive/docker-compose.yml up -d mongo || rollback
  ready=0
  deadline=$(($(date +%s) + 120))
  while (($(date +%s) < deadline)); do
    if docker compose --project-directory /opt/mydrive -f /opt/mydrive/docker-compose.yml exec -T mongo \
      mongosh --quiet -u "$mongo_user" -p "$mongo_pass" --authenticationDatabase admin \
      --eval "db.adminCommand('ping')" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  [[ "$ready" == "1" ]] || rollback
  if ! docker compose --project-directory /opt/mydrive -f /opt/mydrive/docker-compose.yml exec -T mongo \
    mongodump --uri="mongodb://${mongo_user}:${mongo_pass}@127.0.0.1:27017/mydrive?authSource=admin" \
    --archive >"${backup_dir}/mydrive-mongo.archive" 2>/dev/null; then
    rollback
  fi
  $STD docker compose --project-directory /opt/mydrive -f /opt/mydrive/docker-compose.yml stop mongo || rollback
  msg_ok "Snapshotted MongoDB"

  # Bump only the image pin (tag + digest); secrets and MongoDB
  # settings in .env are untouched. Rewrite atomically, preserving
  # the mode-0600 permissions of the env file.
  local env_tmp
  env_tmp="$(mktemp /opt/mydrive/.env.tmp.XXXXXX)" || rollback
  sed -e "s|^MYDRIVE_TAG=.*|MYDRIVE_TAG=latest|" \
    -e "s|^MYDRIVE_DIGEST=.*|MYDRIVE_DIGEST=${latest_digest}|" \
    /opt/mydrive/.env >"$env_tmp" || {
      rm -f "$env_tmp"
      rollback
    }
  chmod --reference=/opt/mydrive/.env "$env_tmp" && mv -f "$env_tmp" /opt/mydrive/.env || rollback

  msg_info "Starting ${APP} Service"
  systemctl start mydrive || rollback

  # The systemd unit is oneshot (docker compose up -d), so a
  # successful start only proves the containers were created. Poll
  # the app itself on loopback before declaring success.
  ready=0
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --max-time 5 http://127.0.0.1:3000/ >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    rollback
  fi

  rm -f /opt/mydrive/backups/pre-update-pending
  msg_ok "Started ${APP} Service"
  msg_info "Pre-update snapshot retained at ${backup_dir} (previous .env and MongoDB dump) for manual recovery."
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} Open the URL and register your account (upstream allows open account creation by default; set BLOCK_CREATE_ACCOUNT=true in /opt/mydrive/.env and restart the service to close registration afterwards). No default credentials are created.${CL}"
echo -e "${INFO}${YW} Config with the generated secrets (mode 0600): /opt/mydrive/.env - back it up with your data; losing the KEY value in it makes all stored files unrecoverable.${CL}"
