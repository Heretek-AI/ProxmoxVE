#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpnForm/OpnForm

APP="OpnForm"
var_tags="${var_tags:-forms;form-builder;surveys}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/opnform-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="opnform"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/opnform/docker-compose.yml || ! -f /opt/opnform/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_version api_digest client_digest
  # One constant for the hardened fetch flags: every resolution call
  # below goes to an HTTPS endpoint with redirects pinned to HTTPS
  # and bounded retries/timeouts, so a registry or API outage fails
  # closed instead of hanging the update.
  local -a curl_https=(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)
  current_version="$(sed -n 's/^OPNFORM_VERSION=//p' /opt/opnform/.env | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/opnform/.env; refusing to update blind."
    exit 1
  }

  # Resolve the newest upstream release and both application image
  # digests BEFORE touching the running stack. Anything unparsable
  # fails closed and leaves the installed release serving.
  latest_version="$("${curl_https[@]}" \
    https://api.github.com/repos/OpnForm/OpnForm/releases/latest |
    jq -r '.tag_name // empty')"
  latest_version="${latest_version#v}"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Could not resolve a valid ${APP} release version (got '${latest_version}'); leaving ${current_version} unchanged."
    exit 1
  }

  api_digest="$("${curl_https[@]}" \
    "https://hub.docker.com/v2/repositories/jhumanj/opnform-api/tags/${latest_version}" |
    jq -r '.digest // empty')"
  client_digest="$("${curl_https[@]}" \
    "https://hub.docker.com/v2/repositories/jhumanj/opnform-client/tags/${latest_version}" |
    jq -r '.digest // empty')"
  [[ "$api_digest" =~ ^sha256:[0-9a-f]{64}$ ]] &&
    [[ "$client_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the Docker Hub digests for ${APP} ${latest_version} (api/client); leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # Never move to an older tag than the one installed (e.g. after a
  # manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Readiness probe shared by the update and rollback paths: the
  # ingress must answer the Nuxt login page (the same path upstream's
  # own ui healthcheck probes), which proves nginx -> ui -> api are
  # all serving. The systemd unit is oneshot (docker compose up -d),
  # so is-active alone proves only that containers were created.
  local_probe_scheme="http"
  opnform_ready() {
    curl -fsS --connect-timeout 2 --max-time 5 "${local_probe_scheme}://127.0.0.1/login" >/dev/null 2>&1
  }

  wait_ready() {
    local ready=0 deadline
    deadline=$(($(date +%s) + 600))
    while (($(date +%s) < deadline)); do
      if opnform_ready; then
        ready=1
        break
      fi
      sleep 3
    done
    [[ "$ready" == "1" ]]
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous pin from /opt/opnform/.env.pre-update (the operator's
  # api/client .env files are never touched by an update), recreates
  # the previous deployment, and consumes the backup ONLY after the
  # restored release answers again. Every start in the update path is
  # guarded through here: catch_errors sets errexit, so a bare
  # systemctl start failure would exit before any rollback ran and
  # leave the new pin recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring the ${current_version} pin and restarting."
    if [[ ! -f /opt/opnform/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/opnform/.env.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/opnform/.env.pre-update /opt/opnform/.env 2>/dev/null; then
      msg_error "Restoring /opt/opnform/.env from /opt/opnform/.env.pre-update failed; the backup is kept - restore it manually before starting ${APP}."
      exit 1
    fi
    chmod 0600 /opt/opnform/.env 2>/dev/null || true
    if ! systemctl restart opnform >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept - check journalctl -u opnform, then remove /opt/opnform/.env.pre-update once running."
      exit 1
    fi
    if ! wait_ready; then
      msg_error "Restored pin but ${APP} ${current_version} did not answer at 127.0.0.1/login; the pin backup is kept in /opt/opnform/.env.pre-update - check journalctl -u opnform -n 50 and docker logs opnform-api opnform-client, verify the deployment, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/opnform/.env.pre-update
    msg_error "Rolled back to ${APP} ${current_version}; see the recovery note above. Database snapshots are kept in /opt/opnform/backups."
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (it keeps the backup for manual recovery). Refuse to
  # start a new update BEFORE stopping the service or backing up
  # .env: either would overwrite the retained recovery copy with the
  # current live state.
  if [[ -e /opt/opnform/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery backup /opt/opnform/.env.pre-update from an unsuccessful rollback. Restore it manually, verify the installation is serving, remove it once verified, then re-run this updater; the running service is left untouched here."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Pull before touching the running stack: a slow or failed pull
  # (unknown tag, registry outage) leaves the current release serving.
  msg_info "Pulling ${APP} ${latest_version} Images"
  if ! $STD docker pull "jhumanj/opnform-api:${latest_version}@${api_digest}" ||
    ! $STD docker pull "jhumanj/opnform-client:${latest_version}@${client_digest}"; then
    msg_error "Pulling the ${latest_version} images failed; leaving ${current_version} unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Images"

  # Snapshot the database while the stack is still up (pg_dump takes
  # a consistent snapshot on its own) before the new release can
  # migrate anything. A failure here aborts with the service still
  # running and untouched. The snapshot is never auto-restored: an
  # older image may not be able to read a database a newer release
  # migrated. Never prefix this with $STD: in silent mode $STD
  # expands to a redirect to /dev/null, which would swallow the
  # dump itself and leave an empty snapshot file.
  local db_user db_name backup_dir backup_file
  db_user="$(sed -n 's/^DB_USERNAME=//p' /opt/opnform/.env | head -n 1)"
  db_name="$(sed -n 's/^DB_DATABASE=//p' /opt/opnform/.env | head -n 1)"
  [[ "$db_user" =~ ^[A-Za-z0-9_]+$ && "$db_name" =~ ^[A-Za-z0-9_]+$ ]] || {
    msg_error "Cannot read valid DB_USERNAME/DB_DATABASE from /opt/opnform/.env; refusing to update blind."
    exit 1
  }
  backup_dir="/opt/opnform/backups"
  install -d -m 0700 "$backup_dir"
  backup_file="${backup_dir}/pre-update-${current_version}-$(date +%Y%m%d%H%M%S).sql"
  if ! (
    umask 077
    docker compose --project-directory /opt/opnform -f /opt/opnform/docker-compose.yml \
      exec -T db pg_dump -U "$db_user" -d "$db_name"
  ) >"$backup_file"; then
    msg_error "Database snapshot failed; leaving ${current_version} unchanged (incomplete snapshot candidate kept at ${backup_file})."
    exit 1
  fi
  if [[ ! -s "$backup_file" ]]; then
    msg_error "Database snapshot ${backup_file} is empty; leaving ${current_version} unchanged."
    exit 1
  fi
  chmod 0600 "$backup_file"
  msg_ok "Database snapshot: ${backup_file}"

  if ! cp -a /opt/opnform/.env /opt/opnform/.env.pre-update; then
    msg_error "Failed to back up /opt/opnform/.env; leaving ${current_version} unchanged."
    rm -f /opt/opnform/.env.pre-update
    exit 1
  fi
  chmod 0600 /opt/opnform/.env.pre-update 2>/dev/null || true

  # From here the running service may be disturbed: every failure goes
  # through rollback(), which restores the previous pin and restarts.
  msg_info "Stopping ${APP} Service"
  if ! systemctl stop opnform >/dev/null 2>&1; then
    rollback "stopping ${APP} to swap the version pin failed"
  fi
  msg_ok "Stopped ${APP} Service"

  local tmp_pin
  tmp_pin="$(mktemp /opt/opnform/.env.tmp.XXXXXX)"
  if ! sed -e "s/^OPNFORM_VERSION=.*/OPNFORM_VERSION=${latest_version}/" \
    -e "s/^OPNFORM_API_DIGEST=.*/OPNFORM_API_DIGEST=${api_digest}/" \
    -e "s/^OPNFORM_CLIENT_DIGEST=.*/OPNFORM_CLIENT_DIGEST=${client_digest}/" \
    /opt/opnform/.env >"$tmp_pin"; then
    rm -f "$tmp_pin"
    rollback "recording the ${latest_version} pin failed"
  fi
  if ! grep -q "^OPNFORM_VERSION=${latest_version}$" "$tmp_pin" ||
    ! grep -q "^OPNFORM_API_DIGEST=${api_digest}$" "$tmp_pin" ||
    ! grep -q "^OPNFORM_CLIENT_DIGEST=${client_digest}$" "$tmp_pin"; then
    echo "ERROR: failed to record the ${latest_version} pin in /opt/opnform/.env" >&2
    rm -f "$tmp_pin"
    rollback "recording the ${latest_version} pin failed"
  fi
  chmod 0600 "$tmp_pin"
  mv -f "$tmp_pin" /opt/opnform/.env

  msg_info "Starting ${APP} Service"
  if ! systemctl start opnform >/dev/null 2>&1; then
    rollback "starting ${APP} ${latest_version} failed"
  fi
  msg_ok "Started ${APP} Service"

  if ! wait_ready; then
    rollback "${APP} ${latest_version} did not become ready at 127.0.0.1/login"
  fi

  # Proven healthy: only now consume the pin backup and advance the
  # version marker. The database snapshot stays in backups/ for
  # manual recovery.
  rm -f /opt/opnform/.env.pre-update
  printf '%s\n' "$latest_version" >/opt/opnform/VERSION
  msg_ok "Updated ${APP} to ${latest_version} (database snapshot kept at ${backup_file})"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} No administrator account is created for you: open the URL above and complete the first-run setup in your browser.${CL}"
echo -e "${INFO}${YW} The public URL is pinned in /opt/opnform/.env, /opt/opnform/api/.env and /opt/opnform/client/.env (mode 0600, hold every secret). If you later reach ${APP} via another hostname or a reverse proxy, update OPNFORM_PUBLIC_URL / APP_URL / FRONT_URL / NUXT_PUBLIC_* there, set TRUSTED_PROXIES in api/.env, and recreate the stack (docker compose up -d in /opt/opnform); a plain restart does not reload env values.${CL}"
