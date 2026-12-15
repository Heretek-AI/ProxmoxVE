#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mediawiki.org/wiki/MediaWiki

APP="MediaWiki"
var_tags="${var_tags:-wiki;documentation}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/mediawiki-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mediawiki"
var_install="${NSAPP}-install"
color
catch_errors

MEDIAWIKI_DIR="/opt/mediawiki"
MEDIAWIKI_PHP_FPM="php8.4-fpm"
MEDIAWIKI_PENDING_FILE="/etc/mediawiki/.update-pending"
MEDIAWIKI_SNAPSHOT="${MEDIAWIKI_DIR}.pre-update"

# Installed version from the shipped code itself (MW_VERSION in
# includes/Defines.php) — the single source of truth, so a tree
# swapped by hand is read correctly too. Prints nothing when the
# tree or the constant is missing/malformed.
function mediawiki_current_version() {
  local _v
  _v="$(sed -n "s/^define( 'MW_VERSION', *'\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)'.*/\1/p" "${MEDIAWIKI_DIR}/includes/Defines.php" 2>/dev/null | head -n 1)"
  [[ "$_v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$_v"
}

# Start nginx + PHP-FPM and verify the wiki main page answers before
# reporting success: is-active proves little once the socket races a
# cold start. Bounded by an overall deadline; each probe has its own
# timeouts. The probe is scheme-less (curl defaults to HTTP for a
# bare host; MediaWiki serves plain HTTP on port 80 here).
function mediawiki_start_and_verify() {
  if ! systemctl start nginx "$MEDIAWIKI_PHP_FPM" >/dev/null 2>&1 ||
    ! systemctl is-active --quiet nginx ||
    ! systemctl is-active --quiet "$MEDIAWIKI_PHP_FPM"; then
    msg_error "${APP} failed to start; check: journalctl -u nginx -u ${MEDIAWIKI_PHP_FPM}"
    return 1
  fi
  local _ready=0 _deadline
  _deadline=$(($(date +%s) + 180))
  while (($(date +%s) < _deadline)); do
    if curl -fsSL --connect-timeout 2 --max-time 5 127.0.0.1/ 2>/dev/null | grep -q "MediaWiki"; then
      _ready=1
      break
    fi
    sleep 3
  done
  if [[ "$_ready" != "1" ]]; then
    msg_error "${APP} did not become ready on port 80 (check: journalctl -u nginx -u ${MEDIAWIKI_PHP_FPM} -n 50)"
    return 1
  fi
  _mw_service_stopped=0
  msg_ok "Started ${APP} Service"
}

# Second line of defence for the update path: if this script exits
# (errexit included) after the services were stopped for the swap
# and no rollback completed, start them again instead of leaving
# the wiki down. Core's on_exit must run last; prime $? first.
_mw_service_stopped=0
mw_restart_on_exit() {
  if [[ "$_mw_service_stopped" == "1" ]]; then
    systemctl start nginx "$MEDIAWIKI_PHP_FPM" >/dev/null 2>&1 || true
    _mw_service_stopped=0
  fi
}
mw_exit_handler() {
  local ec=$?
  set +e
  mw_restart_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${MEDIAWIKI_DIR}/LocalSettings.php" || ! -f "${MEDIAWIKI_DIR}/index.php" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'mw_exit_handler' EXIT

  # Rollback, usable once the swap below has begun: restores the
  # pre-update tree snapshot (copied back only while the services
  # are stopped and staged through a scratch tree), then starts and
  # verifies the previous version. Every start in the update path
  # is guarded through here — catch_errors sets errexit, so a bare
  # systemctl start failure would exit before any rollback ran.
  # The marker and snapshots are consumed ONLY after the restored
  # wiki is verified ready.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} tree and restarting."
    local rollback_failed=0
    if ! systemctl stop nginx "$MEDIAWIKI_PHP_FPM" >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update tree failed; snapshots are kept in ${MEDIAWIKI_SNAPSHOT} and ${MEDIAWIKI_DIR}.failed - stop the services manually, restore ${MEDIAWIKI_SNAPSHOT}, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    _mw_service_stopped=1
    if [[ "$rollback_failed" -eq 0 ]]; then
      if [[ ! -f "${MEDIAWIKI_SNAPSHOT}/LocalSettings.php" ]]; then
        msg_error "Pre-update snapshot ${MEDIAWIKI_SNAPSHOT} is missing LocalSettings.php; snapshots are kept - restore ${current_version} manually before starting ${APP}."
        rollback_failed=1
      else
        rm -rf "${MEDIAWIKI_DIR}.restore" "${MEDIAWIKI_DIR}.failed"
        if ! mkdir "${MEDIAWIKI_DIR}.restore" 2>/dev/null; then
          msg_error "Creating ${MEDIAWIKI_DIR}.restore failed; the snapshot is kept at ${MEDIAWIKI_SNAPSHOT} - restore it manually before starting ${APP} ${current_version}."
          rollback_failed=1
        elif ! cp -a "${MEDIAWIKI_SNAPSHOT}/." "${MEDIAWIKI_DIR}.restore/"; then
          msg_error "Restoring the pre-update tree failed; it is kept at ${MEDIAWIKI_SNAPSHOT} - restore it manually before starting ${APP} ${current_version}."
          rollback_failed=1
        elif [[ ! -f "${MEDIAWIKI_DIR}.restore/LocalSettings.php" || ! -f "${MEDIAWIKI_DIR}.restore/index.php" ]]; then
          msg_error "Restored tree is missing LocalSettings.php/index.php; it is kept at ${MEDIAWIKI_SNAPSHOT} - restore it manually before starting ${APP} ${current_version}."
          rollback_failed=1
        else
          if ! mv "$MEDIAWIKI_DIR" "${MEDIAWIKI_DIR}.failed" 2>/dev/null; then
            msg_error "Preserving the failed live tree failed; snapshots are in ${MEDIAWIKI_SNAPSHOT} and ${MEDIAWIKI_DIR}.restore - restore manually."
            rollback_failed=1
          elif ! mv "${MEDIAWIKI_DIR}.restore" "$MEDIAWIKI_DIR"; then
            msg_error "Activating the restored tree failed; snapshots are in ${MEDIAWIKI_SNAPSHOT}, ${MEDIAWIKI_DIR}.failed and ${MEDIAWIKI_DIR}.restore."
            rollback_failed=1
          fi
        fi
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the services were left stopped and recovery snapshots were kept. Resolve the errors above, restore ${MEDIAWIKI_SNAPSHOT} manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    if ! mediawiki_start_and_verify; then
      msg_error "Restored tree but ${APP} ${current_version} did not become ready; snapshots are kept in ${MEDIAWIKI_SNAPSHOT} - check journalctl -u nginx -u ${MEDIAWIKI_PHP_FPM}, verify the tree, remove the snapshots once running, then re-run the updater if needed."
      exit 1
    fi
    # Restoration proven: consume the snapshot and marker (the
    # displaced failed tree stays in .failed until the next update).
    rm -rf "$MEDIAWIKI_SNAPSHOT"
    rm -f "$MEDIAWIKI_PENDING_FILE"
    exit 1
  }

  # Pending recovery BEFORE any network resolve: a recorded target
  # that is already installed only needs a verified start (marker
  # cleared after it); a recorded target not yet installed resumes
  # the install flow below with that exact version.
  local current_version=""
  current_version="$(mediawiki_current_version)"
  local pending_version=""
  if [[ -f "$MEDIAWIKI_PENDING_FILE" && ! -L "$MEDIAWIKI_PENDING_FILE" ]]; then
    pending_version="$(sed -n '1p' "$MEDIAWIKI_PENDING_FILE" | tr -d '[:space:]')"
    if [[ -z "$pending_version" ]]; then
      msg_error "Pending ${APP} update marker is empty; keeping it at ${MEDIAWIKI_PENDING_FILE} for manual recovery"
      exit 1
    fi
    if [[ "$current_version" == "$pending_version" ]]; then
      msg_info "Resuming pending ${APP} update to ${pending_version}"
      mediawiki_start_and_verify || exit 1
      rm -f "$MEDIAWIKI_PENDING_FILE"
      msg_ok "Updated successfully!"
      exit 0
    fi
    msg_info "Resuming pending ${APP} update to ${pending_version}: installed ${current_version:-unknown}, installing the recorded target"
  fi

  if [[ -z "$current_version" ]]; then
    msg_error "Cannot read the installed ${APP} version from ${MEDIAWIKI_DIR}/includes/Defines.php; refusing to update blind."
    exit 1
  fi

  # A leftover snapshot means a previous rollback did not complete.
  # Refuse BEFORE resolving, downloading or stopping anything: any
  # of those would overwrite the retained recovery copy.
  if [[ -e "$MEDIAWIKI_SNAPSHOT" || -e "${MEDIAWIKI_DIR}.restore" || -e "${MEDIAWIKI_DIR}.failed" ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (${MEDIAWIKI_SNAPSHOT}, ${MEDIAWIKI_DIR}.restore and/or ${MEDIAWIKI_DIR}.failed) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the wiki, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  # Resolve the newest patch release in the SAME series as the
  # installed version (patch-only updates stay within the LTS
  # series the installer pinned; crossing series is a manual,
  # multi-step upstream upgrade). URL and version are validated
  # before any download happens.
  local latest_version="" series=""
  if [[ -n "$pending_version" ]]; then
    latest_version="$pending_version"
  else
    series="${current_version%.*}"
    local listing=""
    if ! listing="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "https://releases.wikimedia.org/mediawiki/${series}/")"; then
      msg_error "Could not list upstream ${APP} ${series} releases; leaving ${current_version} unchanged."
      exit 1
    fi
    latest_version="$(printf '%s\n' "$listing" | grep -oE 'mediawiki-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' | sed 's/^mediawiki-//; s/\.tar\.gz$//' | grep -F "${series}." | sort -Vu | tail -n 1)"
    [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
      [[ "${latest_version%.*}" == "$series" ]] || {
        msg_error "Could not resolve the latest ${APP} ${series} release; leaving ${current_version} unchanged."
        exit 1
      }
    if [[ "$latest_version" == "$current_version" ]]; then
      msg_ok "${APP} ${latest_version} already installed; nothing to do."
      exit 0
    fi
    if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
      msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
      exit 1
    fi
  fi
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid target ${APP} version '${latest_version}'; refusing to update."
    exit 1
  }
  local latest_series="${latest_version%.*}"

  # Refuse a planted symlink at the marker path before the root
  # redirect writes it (checked before stopping so a failure
  # leaves the running wiki untouched).
  mkdir -p /etc/mediawiki
  if [[ -L "$MEDIAWIKI_PENDING_FILE" ]]; then
    msg_error "Pending ${APP} update marker ${MEDIAWIKI_PENDING_FILE} is a symlink; refusing to follow it"
    exit 1
  fi

  # Fetch the exact release tarball BEFORE stopping anything: a
  # failed download leaves the running wiki untouched. Upstream
  # publishes no checksum sidecar for updates, so integrity rests
  # on the HTTPS-pinned fetch from releases.wikimedia.org plus the
  # strict version allowlist above (the install-time pin is
  # SHA-256-verified in install/mediawiki-install.sh).
  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"
  local mw_tmp=""
  mw_tmp="$(mktemp -d)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 600 \
    -o "${mw_tmp}/mediawiki-${latest_version}.tar.gz" \
    "https://releases.wikimedia.org/mediawiki/${latest_series}/mediawiki-${latest_version}.tar.gz"; then
    rm -rf "$mw_tmp"
    msg_error "Failed to download ${APP} ${latest_version}; service left running on previous version"
    exit 1
  fi
  if [[ ! -s "${mw_tmp}/mediawiki-${latest_version}.tar.gz" ]]; then
    rm -rf "$mw_tmp"
    msg_error "Downloaded ${APP} ${latest_version} artifact is empty; aborting update, service left running"
    exit 1
  fi
  msg_ok "Downloaded ${APP} ${latest_version}"

  msg_info "Stopping ${APP} Service"
  if ! systemctl stop nginx "$MEDIAWIKI_PHP_FPM"; then
    rm -rf "$mw_tmp"
    msg_error "Failed to stop ${APP} services; aborting update (no tree was touched)"
    exit 1
  fi
  _mw_service_stopped=1
  msg_ok "Stopped ${APP} Service"

  # Record pending work before the tree swap (cleared only after a
  # verified start below).
  if ! printf '%s\n' "$latest_version" >"$MEDIAWIKI_PENDING_FILE"; then
    rm -rf "$mw_tmp"
    msg_error "Failed to record pending update marker at ${MEDIAWIKI_PENDING_FILE}; restarting the unchanged wiki"
    systemctl start nginx "$MEDIAWIKI_PHP_FPM" >/dev/null 2>&1 || true
    _mw_service_stopped=0
    exit 1
  fi

  # Snapshot the whole tree (LocalSettings.php, uploads in
  # images/, cache) while stopped, before the new version can
  # migrate the database: rollback restores this snapshot.
  if ! cp -a "$MEDIAWIKI_DIR" "$MEDIAWIKI_SNAPSHOT"; then
    rm -rf "$MEDIAWIKI_SNAPSHOT"
    rm -f "$MEDIAWIKI_PENDING_FILE"
    rm -rf "$mw_tmp"
    msg_error "Failed to snapshot the ${APP} tree; aborting the update unchanged (a pre-update copy is required for safe rollback)."
    systemctl start nginx "$MEDIAWIKI_PHP_FPM" >/dev/null 2>&1 || true
    _mw_service_stopped=0
    exit 1
  fi

  # Overlay the new tree. The release tarball ships no
  # LocalSettings.php, and extraction only adds/overwrites paths,
  # so operator config, bundled upgrades and uploaded files in
  # images/ are preserved; files removed upstream linger until
  # they are noticed (patch-only updates within one series).
  msg_info "Updating ${APP} to ${latest_version}"
  if ! tar --no-same-owner -xzf "${mw_tmp}/mediawiki-${latest_version}.tar.gz" -C "$MEDIAWIKI_DIR" --strip-components=1; then
    rm -rf "$mw_tmp"
    rollback
  fi
  rm -rf "$mw_tmp"
  chown -R www-data:www-data "$MEDIAWIKI_DIR"
  chown root:www-data "${MEDIAWIKI_DIR}/LocalSettings.php"
  chmod 0640 "${MEDIAWIKI_DIR}/LocalSettings.php"
  msg_ok "Updated ${APP} Files"

  # Schema migration as www-data (MariaDB stays up throughout).
  msg_info "Migrating Database"
  if ! runuser -u www-data -- php "${MEDIAWIKI_DIR}/maintenance/run.php" update.php --quick; then
    rollback
  fi
  msg_ok "Migrated Database"

  msg_info "Starting ${APP} Service"
  if ! mediawiki_start_and_verify; then
    rollback
  fi
  rm -rf "$MEDIAWIKI_SNAPSHOT" "${MEDIAWIKI_DIR}.failed"
  rm -f "$MEDIAWIKI_PENDING_FILE"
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
echo -e "${INFO}${YW} Log in as Admin; the generated password is in /root/mediawiki.creds inside the container.${CL}"
