#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rdavydov/Twitch-Channel-Points-Miner-v2

APP="Twitch Channel Points Miner"
var_tags="${var_tags:-twitch;bots;streaming}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/twitch-miner-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="twitch-miner"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/twitch-miner/app/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Checking for Updates"
  cd /opt/twitch-miner/app || exit 1
  # Run Git as the checkout owner (twitch-miner owns /opt/twitch-miner/app
  # including .git): as root, default Git trust settings reject the repo
  # with "detected dubious ownership" and the fetch cannot complete.
  $STD runuser -u twitch-miner -- git fetch --tags --quiet origin
  LATEST_TAG="$(runuser -u twitch-miner -- git tag --list '[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)"
  if [[ -z "${LATEST_TAG}" || ! "${LATEST_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not determine the latest ${APP} release tag."
    exit 1
  fi
  CURRENT="$(cat /opt/twitch-miner/VERSION 2>/dev/null || true)"
  INSTALLED_COMMIT="$(cat /opt/twitch-miner/.installed-commit 2>/dev/null || true)"
  LATEST_COMMIT="$(runuser -u twitch-miner -- git rev-list -n 1 "${LATEST_TAG}")"
  if [[ "${CURRENT}" == "${LATEST_TAG}" && "${INSTALLED_COMMIT}" == "${LATEST_COMMIT}" ]]; then
    msg_ok "No update required. ${APP} is already at ${LATEST_TAG}"
    exit
  fi

  # Back up operator-owned state BEFORE checkout: run.py is code the
  # operator edits (upstream has no config.json), and the cookie file
  # is the login credential. Restore all of it after the update; a
  # failed backup aborts instead of overwriting operator state.
  # The backup lives at a FIXED path and is removed only after every
  # restore below has succeeded. If a previous attempt failed after
  # checkout (e.g. a restore error left the live files partial), its
  # complete backup is still here, marked .complete: reuse it on
  # this rerun instead of backing up the partial live files over the
  # only complete copy. A backup dir without the marker was
  # interrupted mid-backup — before checkout touched anything — so
  # repopulating it from the still-intact live files is safe.
  local backup_dir="/opt/twitch-miner/.update-backup"
  local backup_marker="${backup_dir}/.complete"
  if [[ -f "${backup_marker}" ]]; then
    msg_info "Reusing protected backup retained at ${backup_dir} from the failed previous update."
  else
    rm -rf "${backup_dir}"
    if ! install -d -m 0700 "${backup_dir}"; then
      msg_error "Failed to create protected backup directory ${backup_dir}; aborting update."
      exit 1
    fi
    local backup_ok=1
    if [[ -e /opt/twitch-miner/app/run.py ]]; then
      cp -a /opt/twitch-miner/app/run.py "${backup_dir}/run.py" || backup_ok=0
    fi
    if [[ -d /opt/twitch-miner/app/cookies ]]; then
      cp -a /opt/twitch-miner/app/cookies "${backup_dir}/cookies" || backup_ok=0
    fi
    if [[ -f /etc/twitch-miner/twitch-miner.env ]]; then
      cp -a /etc/twitch-miner/twitch-miner.env "${backup_dir}/twitch-miner.env" || backup_ok=0
    fi
    if [[ "${backup_ok}" != "1" ]]; then
      msg_error "Failed to back up ${APP} configuration; aborting update."
      rm -rf "${backup_dir}"
      exit 1
    fi
    : >"${backup_marker}"
  fi

  msg_info "Updating ${APP} ${CURRENT:-unknown} -> ${LATEST_TAG}"
  $STD runuser -u twitch-miner -- git checkout "${LATEST_TAG}" || {
    msg_error "Failed to check out ${APP} ${LATEST_TAG}; protected backup retained at ${backup_dir} (re-running the update reuses it; do not delete it)."
    exit 1
  }
  CHECKED_OUT_COMMIT="$(runuser -u twitch-miner -- git rev-parse HEAD)"
  if [[ "${CHECKED_OUT_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_error "Checked-out commit ${CHECKED_OUT_COMMIT} does not match ${LATEST_TAG} (${LATEST_COMMIT}); protected backup retained at ${backup_dir} (re-running the update reuses it; do not delete it)."
    exit 1
  fi

  # Restore operator state over the fresh checkout. run.py from the
  # backup wins over upstream's example.py template; cookies/env
  # return to their operator paths. NOTHING is deleted until every
  # restore has succeeded: deleting a backup right after its own
  # restore would lose the only usable copy if a LATER restore then
  # fails (e.g. cookies restored, then env restore fails -> the
  # credential backup is gone and re-running cannot recover it).
  # On any failure the whole protected backup is kept (and its
  # location reported); a rerun reuses it (see backup creation
  # above) instead of backing up the partial live files, and the
  # operator can also restore the live files from it manually.
  local restore_failed=0
  if [[ -e "${backup_dir}/run.py" ]] &&
    ! cp -a "${backup_dir}/run.py" /opt/twitch-miner/app/run.py; then
    restore_failed=1
    msg_error "Failed to restore run.py; protected backup kept at ${backup_dir}"
  fi
  if [[ -d "${backup_dir}/cookies" ]]; then
    rm -rf /opt/twitch-miner/app/cookies
    if ! cp -a "${backup_dir}/cookies" /opt/twitch-miner/app/cookies; then
      restore_failed=1
      msg_error "Failed to restore cookies; protected backup kept at ${backup_dir}"
    fi
  fi
  if [[ -f "${backup_dir}/twitch-miner.env" ]] &&
    ! install -m 0600 "${backup_dir}/twitch-miner.env" /etc/twitch-miner/twitch-miner.env; then
    restore_failed=1
    msg_error "Failed to restore twitch-miner.env; protected backup kept at ${backup_dir}"
  fi
  if [[ "${restore_failed}" == "1" ]]; then
    msg_error "Failed to restore ${APP} configuration after update; protected backup(s) retained under ${backup_dir}. Restore the live files (run.py, cookies/, twitch-miner.env) from that backup before re-running the update — or simply re-run it: the update reuses the retained backup instead of backing up the partial live files. Do not delete ${backup_dir} until an update succeeds."
    exit 1
  fi
  rm -rf "${backup_dir}"
  chown -R twitch-miner:twitch-miner /opt/twitch-miner/app/cookies /opt/twitch-miner/app/logs /opt/twitch-miner/app/analytics 2>/dev/null || true

  msg_info "Installing Dependencies"
  $STD runuser -u twitch-miner -- /opt/twitch-miner/venv/bin/pip install \
    --disable-pip-version-check --no-cache-dir -r /opt/twitch-miner/app/requirements.txt || {
      msg_error "Failed to install ${APP} dependencies; VERSION not updated, re-run update to retry."
      exit 1
    }
  msg_ok "Installed Dependencies"

  # The service is intentionally NOT enabled at install (no credentials):
  # only restart it here when the operator already enabled it.
  if systemctl is-enabled --quiet twitch-miner 2>/dev/null; then
    msg_info "Restarting Service"
    systemctl restart twitch-miner || {
      msg_error "Failed to restart ${APP}; VERSION not updated, re-run update to retry."
      exit 1
    }
    msg_ok "Restarted Service"
  else
    msg_info "Service is not enabled; leaving it stopped (after manual login: systemctl enable --now twitch-miner)"
  fi

  # Record completion only now that checkout, restore, dependencies and
  # (if applicable) restart all succeeded; VERSION/.installed-commit
  # are the completion marker, not the git HEAD alone.
  printf '%s\n' "${LATEST_TAG}" >/opt/twitch-miner/VERSION
  chmod 0644 /opt/twitch-miner/VERSION
  chown root:root /opt/twitch-miner/VERSION
  printf '%s\n' "${LATEST_COMMIT}" >/opt/twitch-miner/.installed-commit
  chmod 0644 /opt/twitch-miner/.installed-commit
  chown root:root /opt/twitch-miner/.installed-commit
  msg_ok "Updated ${APP} to ${LATEST_TAG}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Installed pinned (2.0.7) with NO credentials and the service NOT enabled, so nothing logs in unattended. Upstream has no config.json: edit /opt/twitch-miner/app/run.py (your code config) next.${CL}"
echo -e "${INFO}${YW} Manual first login (needs a TTY, creates cookies/<username>.pkl):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}pct exec ${CTID} -- runuser -u twitch-miner -- bash -lc 'cd /opt/twitch-miner/app && /opt/twitch-miner/venv/bin/python run.py'${CL}"
echo -e "${INFO}${YW} Then set TWITCH_USERNAME in /etc/twitch-miner/twitch-miner.env (0600, never a password) and run: systemctl enable --now twitch-miner${CL}"
