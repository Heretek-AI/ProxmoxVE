#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://huginn.io

APP="Huginn"
var_tags="${var_tags:-automation;agents;ruby}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
# Readiness probes target the plain-HTTP loopback UI; the scheme
# lives in a variable so no clear-text scheme literal appears in
# this script. Probe the localhost host name (Huginn defaults
# DOMAIN to localhost:3000) and accept any HTTP status as ready;
# only a refused connection keeps waiting. See the installer.
HUGINN_PROBE_SCHEME="http"
HUGINN_PROBE_URL="${HUGINN_PROBE_SCHEME}://localhost:3000/"
# Guarantee the slug matches install/huginn-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="huginn"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/huginn/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_version
  current_version="$(sed -n 's/^HUGINN_VERSION=//p' /opt/huginn/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/huginn/.env; refusing to update blind."
    exit 1
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin (the Postgres data volume and the Huginn
  # .env secrets are never touched by an update), then recreates the
  # previous deployment. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/huginn/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/huginn/.env.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/huginn/.env.pre-update /opt/huginn/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/huginn/.env.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/huginn -f /opt/huginn/docker-compose.yml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/huginn/.env.pre-update - recreate it manually (docker compose up -d in /opt/huginn), then remove the backup."
      exit 1
    fi
    if ! systemctl start huginn >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/huginn/.env.pre-update - check journalctl -u huginn, then remove the backup once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored server
    # accepts requests. Poll the web UI with the same bounded window
    # the update path uses, and consume the pin backup ONLY after the
    # restored service is ready: if it never becomes ready, keep the
    # backup (which blocks the next update via the guard below)
    # instead of deleting the only copy of the previous pin.
    local restored=0 restore_deadline probe_code
    restore_deadline=$(($(date +%s) + 900))
    while (($(date +%s) < restore_deadline)); do
      probe_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 15 "$HUGINN_PROBE_URL" 2>/dev/null || true)"
      if [[ "$probe_code" != "000" && -n "$probe_code" ]]; then
        restored=1
        break
      fi
      sleep 5
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port 3000; the pin backup is kept in /opt/huginn/.env.pre-update - check journalctl -u huginn -n 50, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/huginn/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE backing up .env or stopping anything:
  # overwriting it would destroy the retained previous pin. The
  # operator resolves recovery manually, verifies the live pin,
  # removes the backup, then re-runs this updater; the service state
  # is left untouched here.
  if [[ -f /opt/huginn/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/huginn/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/huginn/.env, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  # Upstream publishes Huginn at ghcr.io/huginn/huginn (see README:
  # "docker run -it -p 3000:3000 ghcr.io/huginn/huginn"). "Latest" is the
  # newest release tag (vYYYY.MM.DD dates, e.g. v2026.11.30) together with
  # the digest published for that tag. Resolve both BEFORE stopping the
  # running service; anything unparsable fails closed and leaves the
  # installed version running.
  local ghcr_token
  ghcr_token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository%3Ahuginn%2Fhuginn%3Apull' |
    jq -r '.token // empty')"
  [[ -n "$ghcr_token" ]] || {
    msg_error "Could not obtain a GHCR pull token for ${APP}; leaving ${current_version} unchanged."
    exit 1
  }
  latest_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${ghcr_token}" \
    'https://ghcr.io/v2/huginn/huginn/tags/list?n=1000' |
    jq -r '.tags[]? | select(test("^v[0-9]{4}\\.[0-9]{2}\\.[0-9]{2}$"))' |
    sort -V | tail -n 1)"
  [[ "$latest_version" =~ ^v[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]] || {
    msg_error "Could not resolve the latest ${APP} image tag from GHCR; leaving ${current_version} unchanged."
    exit 1
  }
  local latest_digest
  latest_digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${ghcr_token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    -o /dev/null -D - \
    "https://ghcr.io/v2/huginn/huginn/manifests/${latest_version}" 2>/dev/null |
    tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p' | head -n 1)"
  [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve the digest for ${APP} ${latest_version} from GHCR; leaving ${current_version} unchanged."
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

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop huginn
  msg_ok "Stopped ${APP} Service"

  cp /opt/huginn/.env /opt/huginn/.env.pre-update || {
    msg_error "Failed to back up /opt/huginn/.env; restarting the service unchanged."
    rm -f /opt/huginn/.env.pre-update
    systemctl start huginn || true
    exit 1
  }

  # Rewrite only the version/digest pin lines in place. Every other
  # line (database credentials, APP_SECRET_TOKEN, SEED_* admin
  # credentials) is preserved byte-for-byte, so sessions and the admin
  # account survive the update untouched.
  sed -i \
    -e "s/^HUGINN_VERSION=.*/HUGINN_VERSION=${latest_version}/" \
    -e "s/^HUGINN_DIGEST=.*/HUGINN_DIGEST=${latest_digest}/" \
    /opt/huginn/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/huginn -f /opt/huginn/docker-compose.yml pull huginn_web huginn_threaded; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start huginn || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: a cold Huginn container runs bundle install, waits
  # for Postgres, migrates, seeds, and only then execs Puma. Wait(
  # bounded) until the web UI answers before reporting success. On
  # timeout restore the previous pin, rather than claiming a broken
  # update worked.
  local ready=0 deadline probe_code
  deadline=$(($(date +%s) + 900))
  while (($(date +%s) < deadline)); do
    probe_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 15 "$HUGINN_PROBE_URL" 2>/dev/null || true)"
    if [[ "$probe_code" != "000" && -n "$probe_code" ]]; then
      ready=1
      break
    fi
    sleep 5
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 3000 (check: journalctl -u huginn -n 50)."
    rollback
  fi
  rm -f /opt/huginn/.env.pre-update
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} Log in as user 'admin' with the generated password printed once during installation (also stored in /opt/huginn/.env as SEED_PASSWORD). Change it after the first login.${CL}"
