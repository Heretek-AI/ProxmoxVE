#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/GameServerManagers/LinuxGSM

APP="LinuxGSM"
var_tags="${var_tags:-gameserver;gaming;cli}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/linuxgsm-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="linuxgsm"
var_install="${NSAPP}-install"
color
catch_errors

LINUXGSM_SRC_DIR="/opt/linuxgsm/src"
LINUXGSM_STATE_DIR="/opt/linuxgsm/var/linuxgsm"
LINUXGSM_VERSION_FILE="/opt/linuxgsm/VERSION"
LINUXGSM_LAUNCHER="/usr/local/bin/linuxgsm"
LINUXGSM_PROBE_TIMEOUT=15

linuxgsm_probe() {
  local launcher="$1" output
  [[ -x "$launcher" ]] || return 1
  output="$(timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher" --version 2>/dev/null || true)"
  case "$output" in
  linuxgsm\ *"upstream GameServerManagers/LinuxGSM"*) ;;
  *)
    return 1
    ;;
  esac
  timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher" list 2>/dev/null | grep -q 'cs2server' || return 1
  return 0
}

linuxgsm_restore_markers() {
  local backup_dir="$1" rc=0
  if [[ -f "${backup_dir}/version" ]]; then
    cp -a "${backup_dir}/version" "${HOME:-/root}/.linuxgsm" || rc=1
  elif [[ -f "${backup_dir}/version.absent" ]]; then
    rm -f "${HOME:-/root}/.linuxgsm" || rc=1
  fi
  if [[ -f "${backup_dir}/app-version" ]]; then
    cp -a "${backup_dir}/app-version" "$LINUXGSM_VERSION_FILE" || rc=1
  elif [[ -f "${backup_dir}/app-version.absent" ]]; then
    rm -f "$LINUXGSM_VERSION_FILE" || rc=1
  fi
  return "$rc"
}

linuxgsm_rollback_and_probe() {
  local backup_dir="$1" rc=0
  if [[ -d "${backup_dir}/src" ]]; then
    rm -rf "$LINUXGSM_SRC_DIR"
    cp -a "${backup_dir}/src" "$LINUXGSM_SRC_DIR" || rc=1
  fi
  if ((rc == 0)); then
    linuxgsm_restore_markers "$backup_dir" || rc=1
  fi
  if ((rc != 0)); then
    msg_error "Failed to restore ${APP} from backup; backup retained at ${backup_dir}"
    return 1
  fi
  if linuxgsm_probe "$LINUXGSM_LAUNCHER"; then
    msg_error "Rolled back to the previous ${APP} version (probe passed); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the local launcher probe; reinstall ${APP}"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${LINUXGSM_SRC_DIR}/linuxgsm.sh" || ! -x "$LINUXGSM_LAUNCHER" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "linuxgsm" "GameServerManagers/LinuxGSM"; then
    local stage_dir backup_dir
    stage_dir="$(mktemp -d /opt/linuxgsm/.stage.XXXXXX)"
    backup_dir="$(mktemp -d /opt/linuxgsm/.backup.XXXXXX)"
    if [[ -f "${HOME:-/root}/.linuxgsm" ]]; then
      cp -a "${HOME:-/root}/.linuxgsm" "${backup_dir}/version"
    else
      touch "${backup_dir}/version.absent"
    fi
    if [[ -f "$LINUXGSM_VERSION_FILE" ]]; then
      cp -a "$LINUXGSM_VERSION_FILE" "${backup_dir}/app-version"
    else
      touch "${backup_dir}/app-version.absent"
    fi

    msg_info "Downloading ${APP} update"
    if ! fetch_and_deploy_gh_release "linuxgsm" "GameServerManagers/LinuxGSM" "tarball" "latest" "$stage_dir"; then
      if ! linuxgsm_restore_markers "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} version metadata; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Failed to download ${APP} release; running installation untouched"
      exit 1
    fi
    if [[ ! -s "${stage_dir}/linuxgsm.sh" || ! -s "${stage_dir}/lgsm/data/serverlist.csv" ]]; then
      if ! linuxgsm_restore_markers "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} version metadata; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Downloaded ${APP} release is incomplete; running installation untouched"
      exit 1
    fi

    msg_info "Creating Backup"
    if [[ -d "$LINUXGSM_SRC_DIR" ]] && ! cp -a "$LINUXGSM_SRC_DIR" "${backup_dir}/src"; then
      if ! linuxgsm_restore_markers "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} version metadata; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Failed to back up ${APP} source; running installation untouched"
      exit 1
    fi
    msg_ok "Backup Created"

    rm -rf "$LINUXGSM_SRC_DIR"
    chmod 0755 "$stage_dir"
    mv "$stage_dir" "$LINUXGSM_SRC_DIR"
    if [[ ! -f "${HOME:-/root}/.linuxgsm" ]]; then
      msg_error "Resolved ${APP} version marker missing after fetch; rolling back"
      if ! linuxgsm_rollback_and_probe "$backup_dir"; then
        msg_error "Backup retained at ${backup_dir} for recovery"
        exit 1
      fi
      rm -rf "$backup_dir"
      exit 1
    fi
    if ! install -m 0644 "${HOME:-/root}/.linuxgsm" "$LINUXGSM_VERSION_FILE"; then
      msg_error "Failed to write ${APP} version metadata; rolling back"
      if ! linuxgsm_rollback_and_probe "$backup_dir"; then
        msg_error "Backup retained at ${backup_dir} for recovery"
        exit 1
      fi
      rm -rf "$backup_dir"
      exit 1
    fi
    msg_ok "Updated ${APP} source"

    if linuxgsm_probe "$LINUXGSM_LAUNCHER"; then
      rm -rf "$backup_dir"
      msg_ok "Updated successfully!"
      exit 0
    fi
    msg_error "${APP} did not pass the local launcher probe on the updated release; rolling back"
    if ! linuxgsm_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} installed as a command-line tool (no systemd service, no listening socket).${CL}"
echo -e "${INFO}${YW} Each game server chooses its own game/query/RCON ports in its per-instance config.${CL}"
echo -e "${INFO}${YW} Run LinuxGSM as the dedicated linuxgsm user (LinuxGSM refuses root except install/auto-install):${CL}"
echo -e "${TAB}${BGN}su -s /bin/bash linuxgsm${CL}"
echo -e "${INFO}${YW} Then manage servers from that shell:${CL}"
echo -e "${TAB}${BGN}linuxgsm list${CL}"
echo -e "${TAB}${BGN}linuxgsm create <servername>${CL}"
echo -e "${TAB}${BGN}linuxgsm <servername> install${CL}"
echo -e "${TAB}${BGN}linuxgsm <servername> start${CL}"
echo -e "${INFO}${YW} Game installs/updates use upstream SteamCMD/HTTP downloads and apt dependencies on request (network required). Game files, licenses, and per-game ports are operator-managed.${CL}"
echo -e "${INFO}${YW} Instance state and per-instance configs live under ${LINUXGSM_STATE_DIR} (owned by linuxgsm, mode 0700). Per-instance secret templates are seeded mode 0600 by the wrapper on create and hold placeholders only; no credentials are generated or printed by the installer.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update check GameServerManagers/LinuxGSM releases natively, back up the source tree, run a bounded local launcher probe, and roll back to the previous version on failure.${CL}"
