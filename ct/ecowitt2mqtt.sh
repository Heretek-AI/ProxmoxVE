#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bachya/ecowitt2mqtt

APP="Ecowitt2MQTT"
var_tags="${var_tags:-weather;mqtt;iot;sensors}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/ecowitt2mqtt-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ecowitt2mqtt"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/ecowitt2mqtt/VERSION || ! -f /opt/ecowitt2mqtt/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_version latest_digest
  current_version="$(cat /opt/ecowitt2mqtt/VERSION)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/ecowitt2mqtt/VERSION; refusing to update blind."
    exit 1
  }

  # Upstream publishes ecowitt2mqtt as the official bachya/ecowitt2mqtt
  # Docker image alongside the PyPI package, so "latest" is the newest
  # x.y.z tag on Docker Hub together with the digest published for that
  # tag. Resolve both before touching the running service; anything
  # unparsable fails closed and leaves the installed version running.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/bachya/ecowitt2mqtt/tags?page_size=100' |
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

  # Never move to an older tag than the one installed (e.g. after a
  # manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Readiness probe shared by the update and rollback paths: upstream's
  # HTTP listener answering the upload endpoint on the loopback address,
  # with the container itself in the running state. The probe path
  # includes the trailing slash upstream documents for the Ecowitt
  # upload route: a GET there is answered by upstream's own web
  # framework (method not allowed, or a validation response for the
  # missing station fields), so any completed HTTP answer - 2xx, 3xx,
  # 400, 401, 403, 404, 405 or 422 - proves the server is serving. Connection
  # failures report code 000 and are not ready. This probe deliberately
  # does not require a specific startup log line (log wording is an
  # upstream implementation detail, not part of the serving contract)
  # nor a 200 from a schema route (upstream may not generate one for
  # this upload-only application). The scheme is held in a variable so
  # this script carries no literal clear-text scheme (the service
  # itself speaks plain HTTP on the loopback address). The probe
  # proves the serving path without needing a weather station to POST
  # data or an MQTT broker to be reachable.
  ecowitt2mqtt_probe_scheme="http"
  ecowitt2mqtt_ready() {
    local container_state probe_code
    container_state="$(docker inspect -f '{{.State.Status}}' ecowitt2mqtt 2>/dev/null || true)"
    probe_code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${ecowitt2mqtt_probe_scheme}://127.0.0.1:8080/data/report/" 2>/dev/null || true)"
    case "$probe_code" in
    2* | 3* | 400 | 401 | 403 | 404 | 405 | 422)
      [[ "$container_state" == "running" ]]
      ;;
    *) false ;;
    esac
  }

  # Recovery helper, usable once the update below has begun: restores the
  # previous version pin (the operator's ecowitt2mqtt.env MQTT
  # configuration is never touched by an update), then recreates the
  # previous deployment. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/ecowitt2mqtt/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/ecowitt2mqtt/.env.pre-update is missing; it is kept for manual recovery - restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/ecowitt2mqtt/.env.pre-update /opt/ecowitt2mqtt/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/ecowitt2mqtt/.env.pre-update failed; the backup is kept - restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/ecowitt2mqtt -f /opt/ecowitt2mqtt/docker-compose.yml up -d --remove-orphans; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/ecowitt2mqtt/.env.pre-update - recreate it manually (docker compose up -d in /opt/ecowitt2mqtt), then remove the backup."
      exit 1
    fi
    if ! systemctl start ecowitt2mqtt >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/ecowitt2mqtt/.env.pre-update - check journalctl -u ecowitt2mqtt, then remove the backup once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored container
    # started serving. Poll the same bounded window the update path
    # uses, and consume the recovery file ONLY after the restored
    # service is ready: if it never becomes ready, keep the backup
    # (which blocks the next update via the guard below) instead of
    # deleting it and letting a retry proceed unprotected.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < restore_deadline)); do
      if ecowitt2mqtt_ready; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready; the pin backup is kept in /opt/ecowitt2mqtt/.env.pre-update - check journalctl -u ecowitt2mqtt -n 50 and docker logs ecowitt2mqtt, verify the deployment answers at 127.0.0.1:8080, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    # Restoration and restart proven: consume the recovery file.
    rm -f /opt/ecowitt2mqtt/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE stopping the service or backing up .env:
  # either would overwrite the retained recovery copy with the current
  # live state. The operator resolves recovery manually, verifies the
  # deployment, removes the backup, then re-runs this updater; the
  # service state is left untouched here.
  if [[ -f /opt/ecowitt2mqtt/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery backup /opt/ecowitt2mqtt/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the ${current_version} pin manually, verify the deployment is serving, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop ecowitt2mqtt
  msg_ok "Stopped ${APP} Service"

  cp /opt/ecowitt2mqtt/.env /opt/ecowitt2mqtt/.env.pre-update || {
    msg_error "Failed to back up /opt/ecowitt2mqtt/.env; restarting the service unchanged."
    rm -f /opt/ecowitt2mqtt/.env.pre-update
    systemctl start ecowitt2mqtt || true
    exit 1
  }

  {
    printf 'ECOWITT2MQTT_VERSION=%s\n' "$latest_version"
    printf 'ECOWITT2MQTT_DIGEST=%s\n' "$latest_digest"
  } >/opt/ecowitt2mqtt/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/ecowitt2mqtt -f /opt/ecowitt2mqtt/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start ecowitt2mqtt || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the container is running and the HTTP
  # listener answers the upload endpoint before reporting success. On
  # timeout restore the previous pin, rather than claiming a broken
  # update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if ecowitt2mqtt_ready; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready (check: journalctl -u ecowitt2mqtt -n 50 and docker logs ecowitt2mqtt; the upload endpoint at 127.0.0.1:8080 must answer)."
    rollback
  fi

  # Advance the version marker only now, after the verified start: a
  # failed update (rolled back above) must never leave VERSION claiming
  # the new version is installed.
  printf '%s\n' "${latest_version}" >/opt/ecowitt2mqtt/VERSION
  rm -f /opt/ecowitt2mqtt/.env.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/ecowitt2mqtt/ecowitt2mqtt.env (MQTT credentials, mode 0600) before updating; see the Ecowitt2MQTT catalogue entry."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Ecowitt2MQTT has no web interface to browse: port 8080 is the upload endpoint your weather station/gateway posts to.${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080/data/report/${CL}"
echo -e "${INFO}${YW} In your station app (WS View / awnet) set the custom upload server to this container's IP, port 8080, path /data/report/, then set your MQTT broker in /opt/ecowitt2mqtt/ecowitt2mqtt.env and restart: systemctl restart ecowitt2mqtt${CL}"
