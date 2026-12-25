#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ajslater/codex

APP="Codex"
var_tags="${var_tags:-comics;books;reader}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/codex-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="codex"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/codex/docker-compose.yml || ! -f /opt/codex/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_tag latest_version latest_digest ghcr_token pin_tmp
  current_version="$(sed -n 's/^CODEX_VERSION=//p' /opt/codex/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version pin from /opt/codex/.env; refusing to update blind."
    exit 1
  }

  # A leftover snapshot means a previous update failed mid-rollback
  # and its backups were kept for manual recovery. Refuse to start a
  # new update before touching anything: snapshotting again would
  # overwrite the retained pristine copies with the current live
  # state. The operator resolves recovery manually, verifies the live
  # configuration, removes the snapshots, then re-runs this updater;
  # the service state is left untouched here.
  if [[ -e /opt/codex/config.pre-update || -e /opt/codex/config.restore || -f /opt/codex/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/opt/codex/config.pre-update, /opt/codex/config.restore and/or /opt/codex/.env.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live configuration, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  # Upstream publishes Codex primarily as the ghcr.io/ajslater/codex
  # Docker image and each GitHub release tag (vX.Y.Z) also publishes
  # the plain X.Y.Z image tag. Resolve the newest release from the
  # GitHub API, then that tag's index digest from the GHCR registry
  # API, before touching the running service. Anything unparseable
  # fails closed and leaves the installed version running.
  latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://api.github.com/repos/ajslater/codex/releases/latest' |
    jq -r '.tag_name // empty')"
  ghcr_token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:ajslater/codex:pull' |
    jq -r '.token // empty')"
  latest_digest=""
  if [[ -n "$ghcr_token" ]]; then
    latest_digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      -H "Authorization: Bearer ${ghcr_token}" \
      -H 'Accept: application/vnd.oci.image.index.v1+json' \
      "https://ghcr.io/v2/ajslater/codex/manifests/${latest_tag#v}" |
      grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')"
  fi
  latest_version="${latest_tag#v}"
  [[ "$latest_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} release tag and image digest; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # Codex applies Django migrations to its SQLite database on every
  # start, so a version can move the schema forward but never back.
  # Never move to an older tag than the one installed (e.g. after a
  # manual pin): the old code may not understand the newer schema.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Readiness probe shared by the update and rollback paths: the
  # SQLite database exists in the config directory and the web server
  # answers its own /health endpoint.
  codex_ready() {
    [[ -f /opt/codex/config/codex.sqlite3 ]] &&
      curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9810/health >/dev/null 2>&1
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin and the pre-update config snapshot
  # (copied back only while the service is stopped), then recreates
  # the previous deployment and requires it to answer before the
  # snapshots are consumed. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and config, then restarting."
    # Every prerequisite is checked: if the stop, the pin restore or
    # any config move/copy fails, keep the snapshots, leave the
    # service stopped and report manual recovery instead of starting
    # the previous image against a partial config directory.
    local rollback_failed=0
    if ! systemctl stop codex >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update config failed; snapshots are kept in /opt/codex/config.pre-update and /opt/codex/config.restore - stop the service manually, restore the snapshot, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
      if [[ ! -f /opt/codex/.env.pre-update ]]; then
        msg_error "Pre-update pin backup /opt/codex/.env.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting ${APP}."
        rollback_failed=1
      elif ! install -m 0644 /opt/codex/.env.pre-update /opt/codex/.env 2>/dev/null; then
        msg_error "Restoring the ${current_version} pin from /opt/codex/.env.pre-update failed; the backup is kept - restore it manually before starting ${APP}."
        rollback_failed=1
      fi
    fi
    if [[ "$rollback_failed" -eq 0 && -d /opt/codex/config.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection if
      # restoring itself fails; it is removed only on the success path.
      # A partial copy (e.g. disk-full/EFBIG mid-cp) must never be
      # activated: require cp -a to succeed before any move below.
      rm -rf /opt/codex/config.restore
      if ! mkdir /opt/codex/config.restore 2>/dev/null; then
        msg_error "Creating /opt/codex/config.restore failed; it is kept at /opt/codex/config.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif ! cp -a /opt/codex/config.pre-update/. /opt/codex/config.restore/; then
        msg_error "Restoring the pre-update config failed; it is kept at /opt/codex/config.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif [[ ! -f /opt/codex/config.restore/codex.toml ]]; then
        msg_error "Restored config is missing codex.toml; it is kept at /opt/codex/config.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      else
        rm -rf /opt/codex/config.failed
        if ! mv /opt/codex/config /opt/codex/config.failed 2>/dev/null; then
          msg_error "Preserving the failed live config directory failed; snapshots are in /opt/codex/config.pre-update and /opt/codex/config.restore - restore manually."
          rollback_failed=1
        elif ! mv /opt/codex/config.restore /opt/codex/config; then
          msg_error "Activating the restored config directory failed; snapshots are in /opt/codex/config.failed, /opt/codex/config.pre-update and /opt/codex/config.restore."
          rollback_failed=1
        fi
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and recovery snapshots were kept. Resolve the errors above, restore /opt/codex/config.pre-update (and /opt/codex/.env.pre-update) manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/codex -f /opt/codex/docker-compose.yml up -d; then
      msg_error "Restored pin/config but recreating the ${current_version} deployment failed; snapshots are kept in /opt/codex/config.pre-update - recreate it manually (docker compose up -d in /opt/codex), then remove the snapshot."
      exit 1
    fi
    if ! systemctl start codex >/dev/null 2>&1; then
      msg_error "Restored pin/config but the ${current_version} service failed to restart; snapshots are kept in /opt/codex/config.pre-update - check journalctl -u codex, then remove the snapshot once running."
      exit 1
    fi
    # The systemd unit is oneshot (docker compose up -d), so a
    # successful systemctl start does not prove the restored server
    # answers. Poll the same bounded window the update path uses, and
    # consume the recovery files ONLY after the restored service is
    # ready: if it never becomes ready, keep both snapshots (which
    # block the next update via the guard above) instead of deleting
    # the pristine copy and letting a retry snapshot the unready
    # config over it.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 300))
    while (($(date +%s) < restore_deadline)); do
      if codex_ready; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin/config but ${APP} ${current_version} did not become ready; snapshots are kept in /opt/codex/config.pre-update and /opt/codex/.env.pre-update - check journalctl -u codex -n 50 and docker logs codex, verify the config directory, remove the snapshots once running, then re-run the updater if needed. Note: the failed ${latest_version} image may already have applied database migrations on start, which restoring the pin cannot undo beyond the restored snapshot - the snapshot holds the pre-update database."
      exit 1
    fi
    # Restoration and restart proven: the snapshots are consumed
    # (the displaced migrated config stays in config.failed until
    # the next proven update). A failed rollback above keeps
    # config.pre-update, which blocks the next update above.
    rm -rf /opt/codex/config.pre-update
    rm -f /opt/codex/.env.pre-update
    exit 1
  }

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop codex
  msg_ok "Stopped ${APP} Service"

  # Snapshot the config directory while the service is stopped,
  # before the new version can migrate the database: a rollback that
  # only restored the pin could restart the old image against a
  # migrated database. The snapshot holds codex.toml, codex.sqlite3,
  # the user_data.sqlite sidecar, cache and logs; cp -a preserves
  # ownership (the directories belong to the codex user the image
  # remaps to). The snapshot is kept until the update is proven.
  if ! cp -a /opt/codex/config /opt/codex/config.pre-update; then
    msg_error "Failed to snapshot the ${APP} config directory; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    rm -rf /opt/codex/config.pre-update
    systemctl start codex || true
    exit 1
  fi

  if ! cp /opt/codex/.env /opt/codex/.env.pre-update; then
    msg_error "Failed to back up /opt/codex/.env; aborting the update unchanged."
    rm -rf /opt/codex/config.pre-update
    rm -f /opt/codex/.env.pre-update
    systemctl start codex || true
    exit 1
  fi

  # Rewrite only the two pin lines, through a same-directory temp file
  # installed back at mode 0644, so every other line the operator put
  # there (CODEX_PUID/CODEX_PGID remaps) survives the update untouched.
  pin_tmp="$(mktemp /opt/codex/.env.pin.XXXXXX)" || {
    msg_error "Could not create a temp file for the new ${APP} pin; aborting the update unchanged."
    rm -rf /opt/codex/config.pre-update
    rm -f /opt/codex/.env.pre-update
    systemctl start codex || true
    exit 1
  }
  if ! grep -v '^CODEX_VERSION=\|^CODEX_DIGEST=' /opt/codex/.env >"$pin_tmp"; then
    msg_error "Failed to rewrite the ${APP} pin in /opt/codex/.env; aborting the update unchanged."
    rm -f "$pin_tmp"
    rm -rf /opt/codex/config.pre-update
    rm -f /opt/codex/.env.pre-update
    systemctl start codex || true
    exit 1
  fi
  {
    printf 'CODEX_VERSION=%s\n' "$latest_version"
    printf 'CODEX_DIGEST=%s\n' "$latest_digest"
  } >>"$pin_tmp"
  if ! install -m 0644 "$pin_tmp" /opt/codex/.env; then
    msg_error "Failed to install the new ${APP} pin into /opt/codex/.env; aborting the update unchanged."
    rm -f "$pin_tmp"
    rm -rf /opt/codex/config.pre-update
    rm -f /opt/codex/.env.pre-update
    systemctl start codex || true
    exit 1
  fi
  rm -f "$pin_tmp"

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/codex -f /opt/codex/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin/config
  # instead of exiting through catch_errors (errexit) with the new pin
  # recorded and the service stopped.
  systemctl start codex || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the database exists and the server
  # answers its /health endpoint before reporting success. On timeout
  # restore the previous pin and config snapshot, rather than
  # claiming a broken update worked. (The new image applies its
  # database migrations during this start; the pre-update snapshot
  # above is what makes a true rollback possible.)
  local ready=0 deadline
  deadline=$(($(date +%s) + 300))
  while (($(date +%s) < deadline)); do
    if codex_ready; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 9810 (check: journalctl -u codex -n 50 and docker logs codex)."
    rollback
  fi
  rm -f /opt/codex/.env.pre-update
  rm -rf /opt/codex/config.pre-update /opt/codex/config.restore /opt/codex/config.failed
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:9810${CL}"
echo -e "${INFO}${YW} Log in as admin (password admin - upstream's default) and change it immediately in the Admin Panel, then add a comic library pointing at ${CL}"
echo -e "${TAB}${YW}/opt/codex/comics (bind-mount your host comics storage there for a large library).${CL}"
