#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theotherp/nzbhydra2

APP="NZBHydra2"
var_tags="${var_tags:-media;usenet;indexer;arr}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

NZBHYDRA2_APP="nzbhydra2"
NZBHYDRA2_REPO="theotherp/nzbhydra2"
NZBHYDRA2_DIR="/opt/nzbhydra2"
NZBHYDRA2_DATA_DIR="/opt/nzbhydra2/data"
NZBHYDRA2_SERVICE="nzbhydra2"
NZBHYDRA2_USER="nzbhydra2"

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${NZBHYDRA2_DIR}/nzbhydra2wrapperPy3.py" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "${NZBHYDRA2_APP}" "${NZBHYDRA2_REPO}"; then
    local asset_arch=""
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_arch="amd64" ;;
    arm64 | aarch64) asset_arch="arm64" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    # Stage and verify the new payload BEFORE stopping the service.
    # fetch_and_deploy_gh_release makes its own GitHub API call (the one in
    # check_for_gh_release above is a separate call), so stopping first
    # would leave the service down whenever that fetch or download fails.
    # It also records the new version in ~/.${NZBHYDRA2_APP} before we swap
    # the payload, so remember the installed version and restore it on abort.
    local version_file="$HOME/.${NZBHYDRA2_APP}"
    local had_version_file=0
    local old_version=""
    if [[ -f "$version_file" ]]; then
      had_version_file=1
      old_version="$(cat "$version_file")"
    fi
    restore_version_file() {
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
    }
    # success/failure cleanup for the .pending deploy marker. Core's
    # on_exit removes it only via _CS_DEPLOYED, which this script never
    # sets (it replaces EXIT anyway), so a successful update must clear
    # it explicitly — otherwise the next check redoes the update on
    # every run. A failed run keeps it (see the EXIT trap below).
    clear_pending_marker() {
      rm -f "${version_file}.pending"
    }

    local staged_dir=""
    staged_dir="$(mktemp -d)" || {
      msg_error "Failed to create staging directory for ${APP} update"
      exit 1
    }
    # create_backup exits the script itself on failure, bypassing the
    # explicit abort paths below. Restore the recorded version from EXIT
    # cleanup until the staged payload has actually been swapped in, so
    # the still-running old payload is never left with the new version
    # recorded.
    local payload_swapped=0
    trap 'rm -rf "${staged_dir:-}"; [[ "${payload_swapped}" == "1" ]] || restore_version_file' EXIT

    msg_info "Downloading ${APP} ${CHECK_UPDATE_RELEASE} to staging (service keeps running)"
    if ! fetch_and_deploy_gh_release "${NZBHYDRA2_APP}" "${NZBHYDRA2_REPO}" "prebuild" "latest" "$staged_dir" "nzbhydra2-*-${asset_arch}-linux.zip"; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Failed to download ${APP} ${CHECK_UPDATE_RELEASE}; service left running"
      exit 1
    fi

    if [[ ! -f "$staged_dir/nzbhydra2wrapperPy3.py" ]]; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "No staged ${APP} wrapper was downloaded; aborting update, service left running"
      exit 1
    fi
    chmod 0755 "$staged_dir/nzbhydra2wrapperPy3.py"
    # Both per-arch zips ship an executable GraalVM "core" binary (v9.5.0
    # verified); the generic JAR under lib/ is the separate *-generic.zip
    # asset. Verify the staged native binary runs where one is present;
    # for a generic payload the wrapper must find a lib/*.jar instead.
    if [[ -f "$staged_dir/core" ]]; then
      if ! "$staged_dir/core" --version >/dev/null 2>&1; then
        restore_version_file
        rm -rf "$staged_dir"
        trap - EXIT
        msg_error "Downloaded ${APP} binary does not run on this system; aborting update, service left running"
        exit 1
      fi
    elif [[ -z "$(find "$staged_dir/lib" -maxdepth 1 -name '*.jar' -print -quit 2>/dev/null)" ]]; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Downloaded ${APP} payload has no native core binary or lib JAR; aborting update, service left running"
      exit 1
    fi

    # Back up before stopping too: create_backup exits the script itself
    # on failure, which must not strand a stopped service. Only the data
    # directory is backed up; it is never replaced by the swap below.
    create_backup "${NZBHYDRA2_DATA_DIR}"

    # Retain the outgoing payload until the replacement has succeeded:
    # cp -a can truncate files before failing, and the data backup cannot
    # restore the old application. The old payload moves aside (same
    # filesystem, so the rename is atomic) and is restored on swap
    # failure; the data directory is never touched by either move.
    local backup_dir=""
    backup_dir="$(mktemp -d "$(dirname "${NZBHYDRA2_DIR}")/.nzbhydra2-old-XXXXXX")" || {
      msg_error "Failed to create payload backup directory for ${APP} update"
      exit 1
    }
    restore_payload() {
      if [[ -d "${NZBHYDRA2_DIR}" ]]; then
        rm -rf "${NZBHYDRA2_DIR}"
      fi
      mv "${backup_dir}/payload" "${NZBHYDRA2_DIR}"
    }
    cleanup_backup() {
      rm -rf "$backup_dir"
    }
    trap 'rm -rf "${staged_dir:-}"; [[ "${payload_swapped}" == "1" ]] || { restore_version_file; [[ -d "${backup_dir}/payload" ]] && restore_payload; }; cleanup_backup' EXIT

    msg_info "Stopping Service"
    systemctl stop "${NZBHYDRA2_SERVICE}"
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    mv "${NZBHYDRA2_DIR}" "${backup_dir}/payload"
    if ! cp -a "${staged_dir}/." "${NZBHYDRA2_DIR}/" ||
      ! install -d -o "${NZBHYDRA2_USER}" -g "${NZBHYDRA2_USER}" -m 0750 "${NZBHYDRA2_DATA_DIR}"; then
      restore_version_file
      restore_payload
      rm -rf "$staged_dir"
      cleanup_backup
      trap - EXIT
      msg_error "Failed to install staged ${APP} payload; restored previous version, restarting service"
      systemctl start "${NZBHYDRA2_SERVICE}" || true
      exit 1
    fi
    payload_swapped=1
    # The new payload is in place now: a chown/chmod failure must not
    # strand the stopped service. Keep the new version marker (the new
    # payload is what is installed) and restart like the copy path.
    if ! chown -R "${NZBHYDRA2_USER}:${NZBHYDRA2_USER}" "${NZBHYDRA2_DIR}" ||
      ! chmod 0750 "${NZBHYDRA2_DIR}" "${NZBHYDRA2_DATA_DIR}" ||
      ! chmod 0755 "${NZBHYDRA2_DIR}/nzbhydra2wrapperPy3.py" ||
      { ! [[ -f "${NZBHYDRA2_DIR}/core" ]] || ! chmod 0755 "${NZBHYDRA2_DIR}/core"; }; then
      clear_pending_marker
      rm -rf "$staged_dir"
      cleanup_backup
      trap - EXIT
      msg_error "Failed to set ownership/permissions on the updated ${APP} payload; restarting service with the new payload"
      systemctl start "${NZBHYDRA2_SERVICE}" || true
      exit 1
    fi
    cleanup_backup
    rm -rf "$staged_dir"
    clear_pending_marker
    trap - EXIT
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start "${NZBHYDRA2_SERVICE}"
    if ! systemctl is-active --quiet "${NZBHYDRA2_SERVICE}"; then
      msg_error "${APP} failed to start after update; check: journalctl -u ${NZBHYDRA2_SERVICE}"
      exit 1
    fi
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5076${CL}"
echo -e "${INFO}${YW} Configure NZBHydra 2 in the web UI (indexers, downloaders, API key for Sonarr/Radarr).${CL}"
