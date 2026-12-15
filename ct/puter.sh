#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/HeyPuter/puter

APP="Puter"
var_tags="${var_tags:-cloud;storage;files}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Upstream still carries a disabled native puter record under this
# slug (is_disabled in their script database), and core's
# runtime_script_status_guard keys purely on the slug, so it would
# abort this Heretek installer -- a different, Docker-Compose-stack
# implementation -- before anything runs. Bypass that guard by
# default via core's var_ignore_disable override; an operator-passed
# value still wins.
var_ignore_disable="${var_ignore_disable:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/puter-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="puter"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/puter/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Serialize concurrent updater invocations before any pin rewrite:
  # two runs would otherwise race on the same files and install one
  # release while recording another. The lock file is deliberately
  # never unlinked (unlinking would let a concurrent run open a
  # fresh inode and win flock on a different file); process exit
  # closes fd 9 and releases.
  exec 9>/var/lock/puter-update.lock
  if ! flock -n 9; then
    msg_error "Another ${APP} update is already running"
    exit 1
  fi

  local current_version current_digest http_port
  current_version="$(sed -n 's/^PUTER_VERSION=//p' /opt/puter/.env 2>/dev/null | head -n 1)"
  current_digest="$(sed -n 's/^PUTER_DIGEST=//p' /opt/puter/.env 2>/dev/null | head -n 1)"
  http_port="$(sed -n 's/^HTTP_PORT=//p' /opt/puter/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] &&
    [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Cannot read a valid installed ${APP} version/digest pin from /opt/puter/.env; refusing to update blind."
      exit 1
    }
  if ! [[ "$http_port" =~ ^[0-9]+$ ]] || ((10#$http_port < 1 || 10#$http_port > 65535)); then
    http_port=8080
  fi

  # Readiness probe shared by the update and rollback paths. The
  # systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: only an answering web UI proves the new pin
  # actually serves. Bounded by an overall deadline, each probe by
  # its own timeouts.
  wait_ready() {
    local deadline
    deadline=$(($(date +%s) + 300))
    while (($(date +%s) < deadline)); do
      if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:${http_port}/" >/dev/null 2>&1; then
        return 0
      fi
      sleep 3
    done
    return 1
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin (.env.pre-update), recreates the previous
  # deployment, and consumes the pin backup ONLY after the restored
  # service answers. If it never becomes ready, the backup is kept
  # (which blocks the next update via the guard below) instead of
  # deleting the only copy of the previous pin. The MariaDB dump
  # snapshot in /opt/puter/backups is kept for manual recovery and is
  # never auto-restored: a rollback to the old image may not be able
  # to read a database the new release migrated.
  rollback() {
    local why="$1"
    msg_error "${APP} update failed: ${why}; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/puter/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/puter/.env.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/puter/.env.pre-update /opt/puter/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/puter/.env.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! systemctl start puter >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/puter/.env.pre-update - check journalctl -u puter, then remove the backup once running."
      exit 1
    fi
    if ! wait_ready; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port ${http_port}; the pin backup is kept in /opt/puter/.env.pre-update - check journalctl -u puter -n 50, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/puter/.env.pre-update
    msg_error "Rolled back to ${APP} ${current_version}. Database snapshots are kept in /opt/puter/backups for manual recovery if needed."
    exit 1
  }

  set_pin() {
    local version="$1" digest="$2" tmp
    tmp="$(mktemp /opt/puter/.env.tmp.XXXXXX)"
    if ! sed -e "s/^PUTER_VERSION=.*/PUTER_VERSION=${version}/" \
      -e "s/^PUTER_DIGEST=.*/PUTER_DIGEST=${digest}/" \
      /opt/puter/.env >"${tmp}"; then
      rm -f "${tmp}"
      return 1
    fi
    if ! grep -q "^PUTER_VERSION=${version}$" "${tmp}" ||
      ! grep -q "^PUTER_DIGEST=${digest}$" "${tmp}"; then
      msg_error "Failed to record the ${version} pin in /opt/puter/.env"
      rm -f "${tmp}"
      return 1
    fi
    chmod 0600 "${tmp}"
    mv -f "${tmp}" /opt/puter/.env
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE backing up .env or stopping anything:
  # overwriting it would destroy the retained previous pin. The
  # operator resolves recovery manually, verifies the live pin,
  # removes the backup, then re-runs this updater; the service state
  # is left untouched here.
  if [[ -e /opt/puter/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/puter/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/puter/.env, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  # One constant for the hardened fetch flags: every resolution call
  # below goes to an HTTPS endpoint with redirects pinned to HTTPS
  # and bounded retries/timeouts, so a registry or API outage fails
  # closed instead of hanging the update.
  local -a curl_https=(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

  # Upstream self-hosting is the full Docker Compose stack in
  # HeyPuter/puter (doc/self-hosting.md): only the puter app image
  # moves between releases; the supporting services (Caddy, MariaDB,
  # Valkey, DynamoDB-local, RustFS) stay on their pinned digests.
  # Resolve the newest GitHub release tag and its GHCR digest before
  # touching the running stack; anything unparseable fails closed
  # and leaves the installed version running.
  local latest_version latest_digest token
  latest_version="$("${curl_https[@]}" \
    https://api.github.com/repos/HeyPuter/puter/releases/latest |
    jq -r '.tag_name // empty')"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
    msg_error "Could not resolve a valid ${APP} release version from GitHub (got '${latest_version}'); leaving ${current_version} unchanged."
    exit 1
  }
  token="$("${curl_https[@]}" \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:heyputer/puter:pull' |
    jq -r '.token // empty')"
  [[ -n "$token" ]] || {
    msg_error "Could not obtain a GHCR pull token; leaving ${current_version} unchanged."
    exit 1
  }
  latest_digest="$("${curl_https[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json' \
    -o /dev/null -D - "https://ghcr.io/v2/heyputer/puter/manifests/${latest_version}" |
    tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*//p' | head -n 1)"
  [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve the GHCR digest for ghcr.io/heyputer/puter:${latest_version}; leaving ${current_version} unchanged."
    exit 1
  }
  unset token

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A new Puter release may migrate the database in place, and older
  # versions cannot necessarily read a database migrated by a newer
  # one. Never move to an older tag than the one installed (e.g.
  # after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Pull before touching the running stack: a slow or failed pull
  # (unknown tag, registry outage) leaves the current release serving.
  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker pull "ghcr.io/heyputer/puter:${latest_version}@${latest_digest}"; then
    msg_error "Pulling ghcr.io/heyputer/puter:${latest_version}@${latest_digest} failed; leaving ${current_version} unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  # Snapshot the database while the stack is still up and back up the
  # configuration, before the new release can migrate anything. A
  # failure here aborts with the service still running and untouched.
  local backup_dir backup_file backup_candidate
  backup_dir="/opt/puter/backups"
  install -d -m 0700 "${backup_dir}"
  backup_candidate="${backup_dir}/pre-update-${current_version}-$(date +%Y%m%d%H%M%S).sql"
  if ! (
    umask 077
    docker compose --project-directory /opt/puter -f /opt/puter/docker-compose.yml \
      exec -T mariadb sh -c 'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction puter' 2>/dev/null
  ) >"${backup_candidate}"; then
    msg_error "Database snapshot failed; leaving ${current_version} unchanged (incomplete snapshot candidate kept at ${backup_candidate}). Check: journalctl -u puter -n 50"
    exit 1
  fi
  if [[ ! -s "${backup_candidate}" ]]; then
    msg_error "Database snapshot ${backup_candidate} is empty; leaving ${current_version} unchanged."
    exit 1
  fi
  backup_file="${backup_candidate}"
  chmod 0600 "${backup_file}"
  msg_ok "Database backup: ${backup_file}"

  if ! cp -a /opt/puter/.env /opt/puter/.env.pre-update; then
    msg_error "Failed to back up /opt/puter/.env; leaving ${current_version} unchanged."
    rm -f /opt/puter/.env.pre-update
    exit 1
  fi

  # From here the running service may be disturbed: every failure goes
  # through rollback(), which restores the previous pin and restarts.
  # (catch via set -e would exit with the new pin recorded and the
  # service stopped, so each step below is guarded explicitly.)
  msg_info "Stopping ${APP} Service"
  systemctl stop puter || rollback "stopping ${APP} to swap the version pin failed"
  msg_ok "Stopped ${APP} Service"

  set_pin "${latest_version}" "${latest_digest}" || rollback "recording the ${latest_version} pin failed"

  msg_info "Starting ${APP} Service"
  systemctl start puter || rollback "starting ${APP} ${latest_version} failed"
  msg_ok "Started ${APP} Service"

  if ! wait_ready; then
    rollback "${APP} ${latest_version} did not become ready on port ${http_port} (check: journalctl -u puter -n 50)"
  fi

  # Proven healthy: only now consume the pin backup and advance the
  # version marker. The database snapshot stays in backups/ for
  # manual recovery.
  rm -f /opt/puter/.env.pre-update
  printf '%s\n' "${latest_version}" >/opt/puter/VERSION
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Puter routes by hostname: point DNS (or your hosts file) for puter.localhost plus api./site./app./dev./host./s3. subdomains at this container's IP, then open puter.localhost:8080 (plain HTTP; see the catalog notes for TLS). The first-boot admin password is printed in the puter container logs (docker compose -f /opt/puter/docker-compose.yml logs puter | grep 'password for admin') until you change it in Settings.${CL}"
