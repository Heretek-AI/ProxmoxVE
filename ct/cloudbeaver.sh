#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dbeaver/cloudbeaver

APP="CloudBeaver"
var_tags="${var_tags:-database;sql;manager}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/cloudbeaver-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="cloudbeaver"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/cloudbeaver/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_version latest_digest
  current_version="$(sed -n 's/^CLOUDBEAVER_VERSION=//p' /opt/cloudbeaver/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/cloudbeaver/.env; refusing to update blind."
    exit 1
  }

  # Upstream ships CloudBeaver only as the dbeaver/cloudbeaver Docker
  # image (no release binaries), so "latest" is the newest x.y.z tag on
  # Docker Hub together with the digest published for that tag. Resolve
  # both before touching the running service; anything unparseable
  # fails closed and leaves the installed version running.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/dbeaver/cloudbeaver/tags?page_size=100' |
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
  # migrate the workspace in place. Never move to an older tag than the
  # one installed (e.g. after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores the
  # previous version pin and the pre-update workspace snapshot (copied
  # back only while the service is stopped), then recreates the previous
  # deployment. Every start in the update path is guarded through here:
  # catch_errors sets errexit, so a bare `systemctl start` failure would
  # exit before any rollback ran and leave the new pin recorded while the
  # service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and workspace, then restarting."
    systemctl stop cloudbeaver >/dev/null 2>&1 || true
    cp /opt/cloudbeaver/.env.pre-update /opt/cloudbeaver/.env 2>/dev/null || true
    if [[ -d /opt/cloudbeaver/workspace.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection if
      # restoring itself fails; it is removed only on the success path.
      rm -rf /opt/cloudbeaver/workspace.restore
      mkdir /opt/cloudbeaver/workspace.restore
      cp -a /opt/cloudbeaver/workspace.pre-update/. /opt/cloudbeaver/workspace.restore/ ||
        msg_error "Restoring the pre-update workspace failed; it is kept at /opt/cloudbeaver/workspace.pre-update - restore it manually before starting ${APP} ${current_version}."
      if [[ -d /opt/cloudbeaver/workspace.restore/conf ]]; then
        rm -rf /opt/cloudbeaver/workspace.failed
        mv /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.failed 2>/dev/null || true
        mv /opt/cloudbeaver/workspace.restore /opt/cloudbeaver/workspace ||
          msg_error "Activating the restored workspace failed; snapshots are in /opt/cloudbeaver/workspace.failed and /opt/cloudbeaver/workspace.restore."
      else
        rm -rf /opt/cloudbeaver/workspace.restore
      fi
    fi
    $STD docker compose --project-directory /opt/cloudbeaver -f /opt/cloudbeaver/docker-compose.yml up -d || true
    systemctl start cloudbeaver >/dev/null 2>&1 || true
    exit 1
  }

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop cloudbeaver
  msg_ok "Stopped ${APP} Service"

  cp /opt/cloudbeaver/.env /opt/cloudbeaver/.env.pre-update || {
    msg_error "Failed to back up /opt/cloudbeaver/.env; restarting the service unchanged."
    systemctl start cloudbeaver
    exit 1
  }

  # Snapshot the workspace while the service is stopped, before the new
  # version can migrate it: upstream does not support downgrades, so a
  # rollback that only restored the pin could restart the old image
  # against a migrated workspace. cp -a preserves the bind mount root
  # and permissions; the snapshot is kept until the update is proven.
  rm -rf /opt/cloudbeaver/workspace.pre-update
  if ! cp -a /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.pre-update; then
    msg_error "Failed to snapshot the ${APP} workspace; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    systemctl start cloudbeaver
    exit 1
  fi

  {
    printf 'CLOUDBEAVER_VERSION=%s\n' "$latest_version"
    printf 'CLOUDBEAVER_DIGEST=%s\n' "$latest_digest"
  } >/opt/cloudbeaver/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/cloudbeaver -f /opt/cloudbeaver/docker-compose.yml pull; then
    msg_error "${APP} image pull failed; restoring ${current_version} pin and restarting."
    cp /opt/cloudbeaver/.env.pre-update /opt/cloudbeaver/.env
    rm -f /opt/cloudbeaver/.env.pre-update
    systemctl start cloudbeaver
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin/workspace
  # instead of exiting through catch_errors (errexit) with the new pin
  # recorded and the service stopped.
  systemctl start cloudbeaver || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until CloudBeaver's own /status endpoint
  # answers before reporting success. On timeout restore the previous
  # pin and workspace, rather than claiming a broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8978/status >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 8978 (check: journalctl -u cloudbeaver -n 50)."
    rollback
  fi
  rm -f /opt/cloudbeaver/.env.pre-update
  rm -rf /opt/cloudbeaver/workspace.pre-update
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8978${CL}"
echo -e "${INFO}${YW} Complete the first-run server configuration in your browser (no default administrator credential is created for you).${CL}"
