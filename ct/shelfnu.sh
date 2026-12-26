#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Shelf-nu/shelf.nu

APP="Shelf.nu"
var_tags="${var_tags:-assets;inventory;equipment}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/shelfnu-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="shelfnu"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/shelfnu/docker-compose.yml || ! -f /opt/shelfnu/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_tag latest_version latest_digest ghcr_token configured pin_tmp
  current_version="$(sed -n 's/^SHELFNU_VERSION=//p' /opt/shelfnu/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version pin from /opt/shelfnu/.env; refusing to update blind."
    exit 1
  }

  # A leftover .env.pre-update means a previous update failed mid-rollback
  # and its backup was kept for manual recovery. Refuse to start a new
  # update before touching anything: backing up again would overwrite the
  # retained copy. The operator restores it manually, verifies the live
  # configuration, removes it, then re-runs this updater.
  if [[ -f /opt/shelfnu/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left its configuration backup at /opt/shelfnu/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: compare it with /opt/shelfnu/.env, restore if needed, verify the live configuration, remove the backup, then re-run this updater."
    exit 1
  fi

  # Upstream publishes the app only as the ghcr.io/shelf-nu/shelf.nu
  # Docker image (no release binaries), and each GitHub release tag
  # (shelf@x.y.z) also publishes the plain x.y.z image tag. Resolve the
  # newest release from the GitHub API, then that tag's digest from the
  # GHCR registry API, before touching the running service. Anything
  # unparsable fails closed and leaves the installed version running.
  latest_tag="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://api.github.com/repos/Shelf-nu/shelf.nu/releases/latest' |
    jq -r '.tag_name // empty')"
  ghcr_token="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:shelf-nu/shelf.nu:pull' |
    jq -r '.token // empty')"
  latest_digest=""
  if [[ -n "$ghcr_token" ]]; then
    latest_digest="$(curl -fsSI --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      -H "Authorization: Bearer ${ghcr_token}" \
      -H 'Accept: application/vnd.oci.image.index.v1+json' \
      "https://ghcr.io/v2/shelf-nu/shelf.nu/manifests/${latest_tag#shelf@}" |
      grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')"
  fi
  latest_version="${latest_tag#shelf@}"
  [[ "$latest_tag" =~ ^shelf@[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} release tag and image digest; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # The image entrypoint applies Prisma migrations to the database on
  # every start, so a version can move the schema forward but never
  # back. Never move to an older tag than the one installed (e.g. after
  # a manual pin): the old code may not understand the newer schema.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # An instance whose Supabase values were never filled in (the
  # installer left the placeholders in place) has no database to migrate
  # and cannot become ready. For it an update is pin + image only: the
  # service stays unstarted, exactly as the installer leaves it, until
  # the operator completes /opt/shelfnu/.env.
  configured=1
  if grep -qF '{YOUR_INSTANCE_NAME}' /opt/shelfnu/.env; then
    configured=0
  fi

  # Recovery helper, usable once the update below has begun: restores
  # the pre-update .env (the version pin lives there next to the
  # operator's Supabase secrets), then, for a configured instance,
  # recreates the previous deployment and requires it to answer before
  # the backup is consumed. Every start in the update path is guarded
  # through here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring the ${current_version} configuration."
    local rollback_failed=0
    if [[ ! -f /opt/shelfnu/.env.pre-update ]]; then
      msg_error "Pre-update backup /opt/shelfnu/.env.pre-update is missing; restore the ${current_version} pin in /opt/shelfnu/.env manually before starting ${APP}."
      rollback_failed=1
    elif ! install -m 0600 /opt/shelfnu/.env.pre-update /opt/shelfnu/.env 2>/dev/null; then
      msg_error "Restoring /opt/shelfnu/.env.pre-update to /opt/shelfnu/.env failed; the backup is kept - restore it manually before starting ${APP}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left as-is and the backup was kept at /opt/shelfnu/.env.pre-update. Resolve the errors above, restore it manually, then start ${APP}. Re-running this updater while the backup remains will refuse to overwrite it."
      exit 1
    fi
    if [[ "$configured" == "1" ]]; then
      if ! $STD docker compose --project-directory /opt/shelfnu -f /opt/shelfnu/docker-compose.yml up -d; then
        msg_error "Restored configuration but recreating the ${current_version} deployment failed; the backup is kept in /opt/shelfnu/.env.pre-update - recreate it manually (docker compose up -d in /opt/shelfnu), then remove the backup."
        exit 1
      fi
      if ! systemctl start shelfnu >/dev/null 2>&1; then
        msg_error "Restored configuration but the ${current_version} service failed to restart; the backup is kept in /opt/shelfnu/.env.pre-update - check journalctl -u shelfnu, then remove the backup once running."
        exit 1
      fi
      # The systemd unit is oneshot (docker compose up -d), so a
      # successful systemctl start does not prove the restored server
      # accepts requests. The probe is scheme-less (curl defaults to
      # http for a bare host:port on this local listen address). Poll
      # with the same bounded window the update path uses, and consume
      # the backup ONLY after the restored service is ready.
      local restored=0 restore_deadline
      restore_deadline=$(($(date +%s) + 180))
      while (($(date +%s) < restore_deadline)); do
        if curl -fsS --connect-timeout 2 --max-time 5 "127.0.0.1:3000/" >/dev/null 2>&1; then
          restored=1
          break
        fi
        sleep 3
      done
      if [[ "$restored" != "1" ]]; then
        msg_error "Restored configuration but ${APP} ${current_version} did not become ready on port 3000; the backup is kept in /opt/shelfnu/.env.pre-update - check journalctl -u shelfnu -n 50 and the Supabase connection values in /opt/shelfnu/.env, then remove the backup once running. Note: the failed ${latest_version} image may already have applied database migrations on start, which restoring the pin cannot undo - restore your Supabase database backup if the schema moved."
        exit 1
      fi
    fi
    # Previous pin restored (and, when configured, proven ready): the
    # backup is consumed. A failed rollback above keeps it, which
    # blocks the next update via the guard at the top.
    rm -f /opt/shelfnu/.env.pre-update
    exit 1
  }

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Back up the live configuration (pin plus the operator's Supabase
  # secrets) before changing anything. cp preserves the source mode;
  # the explicit chmod guarantees the backup never lands world-readable
  # even if it is ever created fresh.
  if ! cp /opt/shelfnu/.env /opt/shelfnu/.env.pre-update; then
    msg_error "Failed to back up /opt/shelfnu/.env; aborting the update unchanged."
    rm -f /opt/shelfnu/.env.pre-update
    exit 1
  fi
  if ! chmod 0600 /opt/shelfnu/.env.pre-update; then
    msg_error "Failed to protect the /opt/shelfnu/.env.pre-update backup; aborting the update unchanged."
    rm -f /opt/shelfnu/.env.pre-update
    exit 1
  fi

  # Rewrite only the two pin lines, through a same-directory temp file
  # installed back at mode 0600, so every other line the operator put
  # there (Supabase URLs, keys, secrets) survives the update untouched
  # and the file is never briefly world-readable or backup-suffixed.
  pin_tmp="$(mktemp /opt/shelfnu/.env.pin.XXXXXX)" || {
    msg_error "Could not create a temp file for the new ${APP} pin; aborting the update unchanged."
    rm -f /opt/shelfnu/.env.pre-update
    exit 1
  }
  if ! grep -v '^SHELFNU_VERSION=\|^SHELFNU_DIGEST=' /opt/shelfnu/.env >"$pin_tmp"; then
    msg_error "Failed to rewrite the ${APP} pin in /opt/shelfnu/.env; aborting the update unchanged."
    rm -f "$pin_tmp" /opt/shelfnu/.env.pre-update
    exit 1
  fi
  {
    printf 'SHELFNU_VERSION=%s\n' "$latest_version"
    printf 'SHELFNU_DIGEST=%s\n' "$latest_digest"
  } >>"$pin_tmp"
  if ! install -m 0600 "$pin_tmp" /opt/shelfnu/.env; then
    msg_error "Failed to install the new ${APP} pin into /opt/shelfnu/.env; aborting the update unchanged."
    rm -f "$pin_tmp" /opt/shelfnu/.env.pre-update
    exit 1
  fi
  rm -f "$pin_tmp"

  msg_info "Stopping ${APP} Service"
  systemctl stop shelfnu
  msg_ok "Stopped ${APP} Service"

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/shelfnu -f /opt/shelfnu/docker-compose.yml pull; then
    rollback
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  if [[ "$configured" != "1" ]]; then
    # Unconfigured instance: the pull above is the whole update. The
    # service deliberately stays stopped until the operator fills in
    # the Supabase values; do not claim a running app.
    rm -f /opt/shelfnu/.env.pre-update
    msg_ok "Updated the ${APP} pin to ${latest_version}. The instance is still unconfigured: complete the Supabase values in /opt/shelfnu/.env (https://docs.shelf.nu/supabase-setup), then run: systemctl start shelfnu"
    exit 0
  fi

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start shelfnu || rollback

  # The systemd unit is oneshot (docker compose up -d), so is-active
  # proves little: wait until the app answers on its published port
  # before reporting success. On timeout restore the previous pin,
  # rather than claiming a broken update worked. (The new image
  # applies its database migrations during this start; a pin restore
  # cannot undo those - see the backup warning in rollback.)
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "127.0.0.1:3000/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 3000 (check: journalctl -u shelfnu -n 50)."
    rollback
  fi
  rm -f /opt/shelfnu/.env.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Once configured and started, Shelf.nu is reachable at:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} Shelf.nu needs an external Supabase instance (database, auth, storage). If the installer reported this instance unconfigured, complete the Supabase values in /opt/shelfnu/.env per https://docs.shelf.nu/supabase-setup, then run: systemctl start shelfnu${CL}"
