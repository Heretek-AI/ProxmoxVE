#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ManiMatter/decluttarr

APP="Decluttarr"
var_tags="${var_tags:-media;arr;cleanup}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/decluttarr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="decluttarr"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/decluttarr/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version current_digest latest_version latest_digest ghcr_token tags_json
  current_version="$(sed -n 's/^DECLUTTARR_VERSION=//p' /opt/decluttarr/.env 2>/dev/null | head -n 1)"
  current_digest="$(sed -n 's/^DECLUTTARR_DIGEST=//p' /opt/decluttarr/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Cannot read the installed ${APP} version/digest from /opt/decluttarr/.env; refusing to update blind."
      exit 1
    }

  # Upstream ships Decluttarr as the ghcr.io/manimatter/decluttarr image
  # (pinned tag+digest in /opt/decluttarr/.env). "Latest" is the newest
  # vX.Y.Z tag published on GHCR. Resolve its index digest BEFORE touching
  # the running service; anything unparseable fails closed and leaves the
  # installed version running. The anonymous GHCR token is fetched over
  # HTTPS only and never stored.
  ghcr_token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?scope=repository:manimatter/decluttarr:pull' |
    jq -r '.token // empty')" || {
      msg_error "Could not obtain a GHCR pull token; leaving ${current_version} unchanged."
      exit 1
    }
  [[ -n "$ghcr_token" ]] || {
    msg_error "Empty GHCR pull token; leaving ${current_version} unchanged."
    exit 1
  }
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${ghcr_token}" \
    'https://ghcr.io/v2/manimatter/decluttarr/tags/list?n=1000')" || {
      msg_error "Could not list GHCR tags; leaving ${current_version} unchanged."
      exit 1
    }
  latest_version="$(printf '%s' "$tags_json" |
    jq -r '.tags[]? | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' |
    sort -V | tail -n 1)"
  [[ "$latest_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Could not resolve the latest ${APP} tag from GHCR; leaving ${current_version} unchanged."
    exit 1
  }
  latest_digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${ghcr_token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json' \
    "https://ghcr.io/v2/manimatter/decluttarr/manifests/${latest_version}" |
    tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p' | head -n 1)"
  [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve the digest for ${APP} ${latest_version} from GHCR; leaving ${current_version} unchanged."
    exit 1
  }

  if [[ "$latest_version" == "$current_version" && "$latest_digest" == "$current_digest" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A manual pin to an older tag must never be silently "updated"
  # backwards; refuse to move below the installed version.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores the
  # previous version/digest pin (config/config.yaml, logs/ and
  # secrets.env are never touched by an update, so no data snapshot is
  # needed), then recreates the previous deployment. Every start in the
  # update path is guarded through here: catch_errors sets errexit, so a
  # bare systemctl start failure would exit before any rollback ran and
  # leave the new pin recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/decluttarr/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/decluttarr/.env.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/decluttarr/.env.pre-update /opt/decluttarr/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/decluttarr/.env.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/decluttarr -f /opt/decluttarr/docker-compose.yml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/decluttarr/.env.pre-update - recreate it manually (docker compose up -d in /opt/decluttarr), then remove the backup."
      exit 1
    fi
    if ! systemctl start decluttarr >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/decluttarr/.env.pre-update - check journalctl -u decluttarr, then remove the backup once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a successful
    # systemctl start does not prove the restored container stayed up.
    # Poll the container state with the same bounded window the update
    # path uses, and consume the pin backup ONLY after the restored
    # container is ready: if it never becomes ready, keep the backup
    # (which blocks the next update via the guard below) instead of
    # deleting the only copy of the previous pin.
    local restored=0 restore_deadline container_state
    restore_deadline=$(($(date +%s) + 120))
    while (($(date +%s) < restore_deadline)); do
      container_state="$(docker inspect -f '{{.State.Status}}' decluttarr 2>/dev/null || true)"
      if [[ "$container_state" == "running" ]]; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin but ${APP} ${current_version} did not stay running (check: docker logs decluttarr); the pin backup is kept in /opt/decluttarr/.env.pre-update - remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/decluttarr/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE backing up .env or stopping anything:
  # overwriting it would destroy the retained previous pin. The operator
  # resolves recovery manually, verifies the live pin, removes the
  # backup, then re-runs this updater; the service state is left
  # untouched here.
  if [[ -f /opt/decluttarr/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/decluttarr/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/decluttarr/.env, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop decluttarr
  msg_ok "Stopped ${APP} Service"

  cp /opt/decluttarr/.env /opt/decluttarr/.env.pre-update || {
    msg_error "Failed to back up /opt/decluttarr/.env; restarting the service unchanged."
    rm -f /opt/decluttarr/.env.pre-update
    systemctl start decluttarr || true
    exit 1
  }

  {
    printf 'DECLUTTARR_VERSION=%s\n' "$latest_version"
    printf 'DECLUTTARR_DIGEST=%s\n' "$latest_digest"
  } >/opt/decluttarr/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/decluttarr -f /opt/decluttarr/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start decluttarr || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the container stays running before
  # reporting success. Decluttarr is headless (no HTTP interface); a
  # container that exits within seconds (bad config, crash loop) is a
  # failed update, so restore the previous pin rather than claiming a
  # broken update worked.
  local ready=0 deadline container_state
  deadline=$(($(date +%s) + 120))
  while (($(date +%s) < deadline)); do
    container_state="$(docker inspect -f '{{.State.Status}}' decluttarr 2>/dev/null || true)"
    if [[ "$container_state" == "running" ]]; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not stay running (check: docker logs decluttarr)."
    rollback
  fi
  rm -f /opt/decluttarr/.env.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Decluttarr is headless: it has no web interface and listens on no port. Configure your *arr instances in /opt/decluttarr/config/config.yaml (mode 0600, edit on the host), put their API keys in /opt/decluttarr/secrets.env (mode 0600, referenced via !ENV tags in the config), and follow it with: journalctl -u decluttarr -f  or  docker logs -f decluttarr${CL}"
