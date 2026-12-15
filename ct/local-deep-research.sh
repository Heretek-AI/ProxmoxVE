#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LearningCircuit/local-deep-research

APP="Local Deep Research"
var_tags="${var_tags:-ai;research;llm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/local-deep-research-install.sh
# regardless of how variables() derives NSAPP/var_install from APP.
NSAPP="local-deep-research"
var_install="${NSAPP}-install"
color
catch_errors

# LDR update recovery for the /usr/bin/update path: the updater below
# builds and verifies the replacement venv BEFORE stopping the
# service, snapshots the state directory while stopped, and rolls
# back to the previous venv + snapshot if the swapped-in one fails
# its version or HTTP health checks. This EXIT handler is the second
# line of defence: if this script fails after the service was stopped
# for the swap, it starts the service again. Core's on_exit ends with
# exit, so it must run last; prime $? with the captured code before
# calling it.
_ldr_was_active=0
_ldr_service_stopped=0
ldr_restart_service_on_exit() {
  if [[ "$_ldr_service_stopped" == "1" && "$_ldr_was_active" == "1" ]]; then
    systemctl start local-deep-research >/dev/null 2>&1 || true
    _ldr_service_stopped=0
  fi
}
ldr_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  ldr_restart_service_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/local-deep-research/.venv/bin/ldr-web ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'ldr_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _ldr_was_active=0
  if systemctl is-active --quiet local-deep-research; then
    _ldr_was_active=1
  fi

  local current_version
  current_version="$(cat /opt/local-deep-research/VERSION 2>/dev/null)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/local-deep-research/VERSION; refusing to update blind."
    exit 1
  }

  # Upstream publishes every release to PyPI and to GitHub together
  # (the PyPI publish workflow is triggered by the GitHub release), so
  # resolve the newest GitHub release tag, then require the matching
  # PyPI release to exist before touching anything: the installer
  # installs from PyPI, and a tag without a published wheel would
  # strand the update halfway. Both resolutions fail closed and leave
  # the installed version running.
  local latest_line latest_version
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    'https://api.github.com/repos/LearningCircuit/local-deep-research/releases/latest' |
    jq -r '.tag_name // empty')"
  latest_version="${latest_line#v}"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Could not resolve the latest ${APP} release from GitHub; leaving ${current_version} unchanged."
    exit 1
  }
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://pypi.org/pypi/local-deep-research/${latest_version}/json" >/dev/null; then
    msg_error "PyPI has no local-deep-research ${latest_version} release yet; leaving ${current_version} unchanged."
    exit 1
  fi

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A new LDR version migrates the per-user SQLCipher databases in
  # place on first sign-in, and older versions cannot read databases
  # migrated by a newer one (upstream's upgrade guide forbids starting
  # a pre-2.0 release against 2.x databases at all). Never move to an
  # older release than the one installed (e.g. after a manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores
  # the previous venv and the pre-update state snapshot (copied back
  # only while the service is stopped), then restarts the previous
  # version. Every prerequisite is checked: if the stop, the venv
  # swap or any data move/copy fails, keep the snapshots, leave the
  # service stopped and report manual recovery instead of starting
  # the previous version against partial state.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} venv and state, then restarting."
    local rollback_failed=0
    if ! systemctl stop local-deep-research >/dev/null 2>&1; then
      msg_error "Stopping ${APP} to restore the pre-update state failed; snapshots are kept in /var/lib/local-deep-research.pre-update and /opt/local-deep-research/.venv.prev - stop the service manually, restore the snapshot, then start ${APP} ${current_version}."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 && ! -d /opt/local-deep-research/.venv.prev ]]; then
      msg_error "Previous venv /opt/local-deep-research/.venv.prev is missing; snapshots are kept - restore ${APP} ${current_version} manually before starting it."
      rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 && -d /var/lib/local-deep-research.pre-update ]]; then
      # Copy back (not move) so the snapshot survives for inspection
      # if restoring itself fails; it is removed only on the success
      # path. A partial copy (e.g. disk-full mid-cp) must never be
      # activated: require cp -a to succeed before any move below.
      # The snapshot was taken while the service was stopped, so it
      # holds consistent encrypted databases; the failed version's
      # live directory is preserved beside it, never deleted here.
      rm -rf /var/lib/local-deep-research.restore
      if ! mkdir /var/lib/local-deep-research.restore 2>/dev/null; then
        msg_error "Creating /var/lib/local-deep-research.restore failed; it is kept at /var/lib/local-deep-research.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif ! cp -a /var/lib/local-deep-research.pre-update/. /var/lib/local-deep-research.restore/; then
        msg_error "Restoring the pre-update state failed; it is kept at /var/lib/local-deep-research.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      elif [[ ! -f /var/lib/local-deep-research.restore/local-deep-research.env ]]; then
        msg_error "Restored state is missing local-deep-research.env; it is kept at /var/lib/local-deep-research.pre-update - restore it manually before starting ${APP} ${current_version}."
        rollback_failed=1
      else
        rm -rf /var/lib/local-deep-research.failed
        if ! mv /var/lib/local-deep-research /var/lib/local-deep-research.failed 2>/dev/null; then
          msg_error "Preserving the failed live state directory failed; snapshots are in /var/lib/local-deep-research.pre-update and /var/lib/local-deep-research.restore - restore manually."
          rollback_failed=1
        elif ! mv /var/lib/local-deep-research.restore /var/lib/local-deep-research; then
          msg_error "Activating the restored state directory failed; snapshots are in /var/lib/local-deep-research.failed, /var/lib/local-deep-research.pre-update and /var/lib/local-deep-research.restore."
          rollback_failed=1
        fi
      fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
      msg_error "Rollback of ${APP} ${current_version} did not complete; the service was left stopped and recovery snapshots were kept. Resolve the errors above, restore /var/lib/local-deep-research.pre-update manually, then start ${APP}. Re-running this updater while a snapshot remains will refuse to overwrite it."
      exit 1
    fi
    rm -rf /opt/local-deep-research/.venv
    mv /opt/local-deep-research/.venv.prev /opt/local-deep-research/.venv
    if [[ "$_ldr_was_active" != "1" ]]; then
      msg_ok "Service was not running and stays stopped; previous venv and state restored."
      exit 1
    fi
    if ! systemctl start local-deep-research >/dev/null 2>&1; then
      msg_error "Restored venv/state but the ${current_version} service failed to restart; snapshots are kept in /var/lib/local-deep-research.pre-update - check journalctl -u local-deep-research, then remove the snapshot once running."
      exit 1
    fi
    _ldr_service_stopped=0
    # A successful systemctl start does not prove LDR serves: poll
    # its own health endpoint in the same bounded window the update
    # path uses, and consume the recovery files ONLY after the
    # restored service answers. If it never does, keep the snapshots
    # (which block the next update via the guard below) instead of
    # deleting the pristine copies.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < restore_deadline)); do
      if curl -fsS --max-time 3 http://127.0.0.1:5000/api/v1/health >/dev/null 2>&1; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored venv/state but ${APP} ${current_version} did not become ready; snapshots are kept in /var/lib/local-deep-research.pre-update - check journalctl -u local-deep-research -n 50, verify the state directory, remove the snapshot once running, then re-run the updater if needed."
      exit 1
    fi
    # Restoration and restart proven: the snapshot is consumed (the
    # displaced failed-version state stays in
    # /var/lib/local-deep-research.failed until the next proven
    # update). A failed rollback above keeps the snapshot, which
    # blocks the next update below.
    rm -rf /var/lib/local-deep-research.pre-update
    exit 1
  }

  # A leftover pre-update snapshot means a previous rollback did not
  # complete (a failed restore kept it for manual recovery). Refuse
  # to start a new update BEFORE building or stopping anything: any
  # of that would overwrite the retained recovery copies with the
  # current live state. The operator resolves recovery manually,
  # verifies the live state directory, removes the snapshot, then
  # re-runs this updater; the service state is left untouched here.
  if [[ -e /var/lib/local-deep-research.pre-update || -e /var/lib/local-deep-research.restore || -d /opt/local-deep-research/.venv.prev ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/var/lib/local-deep-research.pre-update, /var/lib/local-deep-research.restore and/or /opt/local-deep-research/.venv.prev) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live state directory, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Build and run-check the replacement venv BEFORE stopping the
  # service: any failure here leaves the running installation
  # completely untouched. LDR needs AVX-capable x86 wheels (pandas,
  # faiss-cpu, ...); on a pre-AVX CPU the staged import fails here
  # instead of after the swap. ARM64 is fully supported upstream.
  local stage
  stage="$(mktemp -d /opt/local-deep-research/.venv-stage.XXXXXX)"
  UV_PYTHON_INSTALL_DIR="/opt/local-deep-research/uv-python" PYTHON_VERSION="3.13" setup_uv
  msg_info "Building ${APP} ${latest_version} in a staging venv"
  if ! UV_PYTHON_INSTALL_DIR="/opt/local-deep-research/uv-python" $STD uv venv --clear "${stage}" ||
    ! $STD uv pip install -p "${stage}/bin/python" "local-deep-research==${latest_version}"; then
    msg_error "Failed to build ${APP} ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if ! "${stage}/bin/python" -c "import importlib.metadata, sys; sys.exit(0 if importlib.metadata.version('local-deep-research') == '${latest_version}' else 1)"; then
    msg_error "Staged ${APP} ${latest_version} does not report its version - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if ! "${stage}/bin/python" -c "import local_deep_research" 2>/dev/null; then
    msg_error "Staged ${APP} ${latest_version} does not import - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  msg_ok "Built and verified ${APP} ${latest_version}"

  # The replacement is verified; only now stop the service for the
  # swap and snapshot the state directory while stopped: a rollback
  # that only restored the venv could restart the old version
  # against databases the new version already migrated on first
  # sign-in. cp -a preserves the mode-0600 config and database
  # permissions; the snapshot is kept until the update is proven.
  if [[ "${_ldr_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop local-deep-research
    _ldr_service_stopped=1
    msg_ok "Stopped Service"
  fi

  if ! cp -a /var/lib/local-deep-research /var/lib/local-deep-research.pre-update; then
    msg_error "Failed to snapshot the ${APP} state directory; aborting the update (a pre-update copy is required for safe rollback)."
    rm -rf /var/lib/local-deep-research.pre-update
    if [[ "${_ldr_was_active}" -eq 1 ]]; then
      systemctl start local-deep-research || true
      _ldr_service_stopped=0
    fi
    rm -rf "${stage}"
    exit 1
  fi

  rm -rf /opt/local-deep-research/.venv.prev
  if ! mv /opt/local-deep-research/.venv /opt/local-deep-research/.venv.prev || ! mv "${stage}" /opt/local-deep-research/.venv; then
    msg_error "Failed to swap in updated ${APP} venv - restoring previous venv and state"
    rollback
  fi
  if ! /opt/local-deep-research/.venv/bin/python -c "import importlib.metadata, sys; sys.exit(0 if importlib.metadata.version('local-deep-research') == '${latest_version}' else 1)"; then
    msg_error "Swapped-in ${APP} ${latest_version} venv does not run - restoring previous venv and state"
    rollback
  fi
  msg_ok "Updated ${APP}"

  if [[ "${_ldr_was_active}" -ne 1 ]]; then
    msg_ok "Service was not running and stays stopped"
    printf '%s\n' "${latest_version}" >/opt/local-deep-research/VERSION
    rm -rf /var/lib/local-deep-research.pre-update
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_info "Starting Service"
  # Guarded: a failed start must restore the previous venv/state
  # instead of exiting through catch_errors (errexit) with the new
  # venv recorded and the service stopped.
  systemctl start local-deep-research || rollback
  _ldr_service_stopped=0

  # systemd starting the unit does not prove LDR serves: wait until
  # its own health endpoint answers before reporting success. On
  # timeout restore the previous venv and snapshot, rather than
  # claiming a broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --max-time 3 http://127.0.0.1:5000/api/v1/health >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready (check: journalctl -u local-deep-research -n 50)."
    rollback
  fi
  printf '%s\n' "${latest_version}" >/opt/local-deep-research/VERSION
  rm -rf /var/lib/local-deep-research.pre-update /var/lib/local-deep-research.restore /var/lib/local-deep-research.failed
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5000${CL}"
echo -e "${INFO}${YW} First run: register the first account in the web UI (no credential is created for you), then configure an LLM in Settings. Logs: journalctl -u local-deep-research -f${CL}"
