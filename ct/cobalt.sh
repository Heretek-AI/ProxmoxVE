#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/imputnet/cobalt

APP="Cobalt"
var_tags="${var_tags:-media;downloader;api}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/cobalt-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="cobalt"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/cobalt/docker-compose.yml || ! -f /opt/cobalt/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version current_digest latest_version latest_digest ghcr_token
  current_version="$(sed -n 's/^COBALT_VERSION=//p' /opt/cobalt/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/cobalt/.env; refusing to update blind."
    exit 1
  }
  current_digest="$(sed -n 's/^COBALT_DIGEST=//p' /opt/cobalt/.env 2>/dev/null | head -n 1)"
  [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Cannot read the installed ${APP} image digest from /opt/cobalt/.env; refusing to update blind."
    exit 1
  }

  # Upstream recommends running the official GHCR image
  # (ghcr.io/imputnet/cobalt) with Docker Compose (docs/run-an-instance.md
  # and docs/examples/docker-compose.example.yml in the upstream repo),
  # so "latest" is the newest X.Y[.Z] tag on GHCR together with the
  # index digest published for that tag. Resolve both (anonymous GHCR
  # token, then tags list, then the manifest digest) BEFORE touching
  # the running service; anything unparseable fails closed and leaves
  # the installed version running. Tags are requested with n=1000
  # (GHCR's page-size cap covers the whole tag history today) and
  # major-only / commit-suffixed tags are filtered out, so the newest
  # real release version wins under version sort.
  ghcr_token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository%3Aimputnet%2Fcobalt%3Apull' |
    jq -r '.token // empty')"
  [[ -n "$ghcr_token" ]] || {
    msg_error "Could not obtain an anonymous GHCR pull token; leaving ${current_version} unchanged."
    exit 1
  }
  latest_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${ghcr_token}" \
    'https://ghcr.io/v2/imputnet/cobalt/tags/list?n=1000' |
    jq -r '.tags[]? | select(test("^[0-9]+\\.[0-9]+(\\.[0-9]+)?$"))' |
    sort -V | tail -n 1)"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
    msg_error "Could not resolve the latest ${APP} image tag from GHCR; leaving ${current_version} unchanged."
    exit 1
  }
  latest_digest="$(curl -sSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${ghcr_token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/imputnet/cobalt/manifests/${latest_version}" |
    awk 'tolower($1) == "docker-content-digest:" {print $2}' | tr -d '\r' | head -n 1)"
  [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve the ${APP} ${latest_version} image digest from GHCR; leaving ${current_version} unchanged."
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

  # Bounded readiness probe: poll Cobalt's GET / instance-info endpoint
  # until it reports the expected version, so a successful start is
  # only claimed once the expected image is actually serving (the
  # systemd unit is oneshot around docker compose, so is-active alone
  # proves little).
  probe_cobalt_ready() {
    local expected_version="$1" probe_deadline
    probe_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < probe_deadline)); do
      if [[ "$(curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9000/ 2>/dev/null | jq -r '.cobalt.version // empty' 2>/dev/null)" == "$expected_version" ]]; then
        return 0
      fi
      sleep 3
    done
    return 1
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous .env pin (only COBALT_VERSION/COBALT_DIGEST are
  # rewritten by an update, so restoring the backed-up file brings
  # back the exact previous configuration), then recreates the
  # previous deployment. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/cobalt/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/cobalt/.env.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/cobalt/.env.pre-update /opt/cobalt/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/cobalt/.env.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/cobalt -f /opt/cobalt/docker-compose.yml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/cobalt/.env.pre-update - recreate it manually (docker compose up -d in /opt/cobalt), then remove the backup."
      exit 1
    fi
    if ! systemctl start cobalt >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/cobalt/.env.pre-update - check journalctl -u cobalt, then remove the backup once running."
      exit 1
    fi
    # Consume the pin backup ONLY after the restored service reports
    # the previous version: if it never becomes ready, keep the backup
    # (which blocks the next update via the guard below) instead of
    # deleting the only copy of the previous pin.
    if ! probe_cobalt_ready "$current_version"; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port 9000; the pin backup is kept in /opt/cobalt/.env.pre-update - check journalctl -u cobalt -n 50, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/cobalt/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE backing up .env or stopping anything:
  # overwriting it would destroy the retained previous pin. The
  # operator resolves recovery manually, verifies the live pin,
  # removes the backup, then re-runs this updater; the service state
  # is left untouched here.
  if [[ -f /opt/cobalt/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/cobalt/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/cobalt/.env, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop cobalt
  msg_ok "Stopped ${APP} Service"

  cp /opt/cobalt/.env /opt/cobalt/.env.pre-update || {
    msg_error "Failed to back up /opt/cobalt/.env; restarting the service unchanged."
    rm -f /opt/cobalt/.env.pre-update
    systemctl start cobalt || true
    exit 1
  }

  # Rewrite only the two pin lines; API_URL and any operator-added
  # variables (Turnstile keys, JWT_SECRET, rate-limit tuning) in .env
  # survive the update untouched.
  sed -i "s/^COBALT_VERSION=.*/COBALT_VERSION=${latest_version}/" /opt/cobalt/.env
  sed -i "s/^COBALT_DIGEST=.*/COBALT_DIGEST=${latest_digest}/" /opt/cobalt/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/cobalt -f /opt/cobalt/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start cobalt || rollback

  if ! probe_cobalt_ready "$latest_version"; then
    msg_error "${APP} ${latest_version} did not become ready on port 9000 (check: journalctl -u cobalt -n 50)."
    rollback
  fi
  rm -f /opt/cobalt/.env.pre-update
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:9000${CL}"
echo -e "${INFO}${YW} Cobalt is an API only (no web UI in this container): point the cobalt.tools frontend or an API client at API_URL http://${IP}:9000/ - if you reach the instance by a different name or through a reverse proxy, set API_URL in /opt/cobalt/.env accordingly and restart with: systemctl restart cobalt${CL}"
