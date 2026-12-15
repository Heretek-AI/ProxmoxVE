#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rishikanthc/Scriberr

APP="Scriberr"
var_tags="${var_tags:-ai;transcription;whisper;audio}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

_SCRIBERR_UPDATE_STOPPED=0
_SCRIBERR_UPDATE_WORK_DIR=''
_SCRIBERR_UPDATE_REPLACED=0
_SCRIBERR_UPDATE_BACKUP_DONE=0

# Restore the pre-update executable, version marker and data after a failed
# replacement. Returns 0 when there is nothing to restore (no replacement
# happened yet, so the binary in place is still the prior one) or when the
# restore completed; returns 1 without touching anything recoverable when
# the backup never completed, so the caller keeps every backup for manual
# recovery. Paths default to the production layout and may be overridden
# (used by the hermetic tests). Backups are removed only after a fully
# successful restore.
_scriberr_update_restore_prior() {
  local exe bak data_dir data_backup env_file env_backup version_file version_backup restore_ok
  exe="${_SCRIBERR_UPDATE_EXE_PATH:-/opt/scriberr/scriberr}"
  bak="${_SCRIBERR_UPDATE_BAK_PATH:-/opt/scriberr/scriberr.bak}"
  data_dir="${_SCRIBERR_UPDATE_DATA_DIR:-/opt/scriberr/data}"
  data_backup="${_SCRIBERR_UPDATE_DATA_BACKUP:-/opt/scriberr_data_backup}"
  env_file="${_SCRIBERR_UPDATE_ENV_PATH:-/opt/scriberr/scriberr.env}"
  env_backup="${_SCRIBERR_UPDATE_ENV_BACKUP:-/opt/scriberr_env_backup}"
  version_file="${_SCRIBERR_UPDATE_VERSION_PATH:-/opt/scriberr/.version}"
  version_backup="${_SCRIBERR_UPDATE_VERSION_BACKUP:-/opt/scriberr_version_backup}"
  restore_ok=1

  if [[ "$_SCRIBERR_UPDATE_REPLACED" != "1" ]]; then
    return 0
  fi
  if [[ "$_SCRIBERR_UPDATE_BACKUP_DONE" != "1" || ! -f "$bak" ]]; then
    return 1
  fi

  systemctl stop scriberr || true
  install -m 0755 "$bak" "${exe}.new" || restore_ok=0
  if [[ "$restore_ok" == "1" ]]; then
    mv "${exe}.new" "$exe" || restore_ok=0
  fi
  if [[ -f "$version_backup" ]]; then
    cp -a "$version_backup" "$version_file" || restore_ok=0
  else
    rm -f -- "$version_file" || restore_ok=0
  fi
  if [[ -d "$data_backup" ]]; then
    rm -rf -- "$data_dir" || restore_ok=0
    cp -a "$data_backup" "$data_dir" || restore_ok=0
  fi
  if [[ -f "$env_backup" ]]; then
    cp -a "$env_backup" "$env_file" || restore_ok=0
  fi

  if [[ "$restore_ok" == "1" ]]; then
    rm -rf -- "$data_backup" "$env_backup" "$version_backup"
    rm -f -- "$bak"
  fi
  [[ "$restore_ok" == "1" ]]
}

# Readiness gate for the replacement binary. `systemctl start` on a
# Type=simple unit returns as soon as the process forks; it does not wait
# for Scriberr to finish initializing, so a binary that exits during
# startup still reports a successful start. Poll the loopback
# registration-status endpoint (the same probe the installer bootstrap
# uses) until it answers 200, bounded by SCRIBERR_UPDATE_READY_TIMEOUT
# (default 1800s, matching the installer bootstrap budget for the
# first-start environment downloads). A service that goes inactive three
# polls in a row (crash-looping under Restart=on-failure) fails fast
# instead of burning the whole budget. Returns non-zero -> the caller
# exits non-zero with the recovery flags still set, so the EXIT trap
# restores the prior binary/data/env and restarts it.
#
# The probe port is the effective service port: the systemd unit loads
# scriberr.env via EnvironmentFile, so an operator's PORT=9090 there is
# what Scriberr binds. Probing the compiled-in 8080 would wait out the
# full budget and roll back a healthy replacement. The last PORT=
# assignment in the env file wins (systemd EnvironmentFile semantics,
# including leading whitespace and whitespace before `=`); quoted values
# are unquoted; SCRIBERR_UPDATE_PORT overrides for tests; unset/invalid
# falls back to 8080.
scriberr_update_ready() {
  local timeout="${SCRIBERR_UPDATE_READY_TIMEOUT:-1800}"
  local deadline=$((SECONDS + timeout)) inactive=0 code
  local curl_max="${SCRIBERR_UPDATE_READY_CURL_TIMEOUT:-10}"
  local poll_sleep="${SCRIBERR_UPDATE_READY_SLEEP:-2}"
  local port="${SCRIBERR_UPDATE_PORT:-}" env_file="${_SCRIBERR_UPDATE_ENV_PATH:-/opt/scriberr/scriberr.env}"
  if [[ -z "$port" && -r "$env_file" ]]; then
    port=$(awk -F= '/^[[:space:]]*PORT[[:space:]]*=/{value=$2} END{print value}' "$env_file" 2>/dev/null || true)
    port="${port#"${port%%[![:space:]]*}"}"
    port="${port%"${port##*[![:space:]]}"}"
    port="${port%\"}"
    port="${port#\"}"
    port="${port%\'}"
    port="${port#\'}"
  fi
  if [[ ! "$port" =~ ^[0-9]+$ ]]; then
    port=8080
  fi
  while ((SECONDS < deadline)); do
    if ! systemctl is-active --quiet scriberr; then
      inactive=$((inactive + 1))
      if ((inactive >= 3)); then
        return 1
      fi
    else
      inactive=0
    fi
    code=$(curl -s -o /dev/null -w '%{http_code}' -m "$curl_max" "http://127.0.0.1:${port}/api/v1/auth/registration-status" || true)
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep "$poll_sleep"
  done
  return 1
}

# Restart-on-failure safety net for update_script(). Registered as the EXIT
# trap while the update runs, so EVERY exit after the service has been
# stopped (backup, download, checksum, extract, install, start — including
# `set -e` aborts from catch_errors() and explicit `exit 1` paths) restarts
# the service before control returns to the framework's on_exit handler.
# Callers must not duplicate these restarts: the flag is cleared as soon as
# the service has been started again, so the trap fires at most once.
_scriberr_update_exit_trap() {
  local rc=$?
  # Cleanup must not abort halfway: disable errexit/ERR for the handler.
  set +e
  trap - EXIT ERR
  if [[ "$_SCRIBERR_UPDATE_STOPPED" == "1" ]]; then
    msg_error "Update failed (exit ${rc}); restoring ${APP} Service"
    if _scriberr_update_restore_prior; then
      systemctl start scriberr || true
    else
      msg_error "${APP} update recovery failed; backups kept for manual recovery"
    fi
    _SCRIBERR_UPDATE_STOPPED=0
  fi
  if [[ -n "$_SCRIBERR_UPDATE_WORK_DIR" ]]; then
    rm -rf -- "$_SCRIBERR_UPDATE_WORK_DIR"
    _SCRIBERR_UPDATE_WORK_DIR=''
  fi
  # Chain to the framework EXIT handler (on_exit from catch_errors, if any).
  # on_exit reads the exit code from $?, so leave $? == rc immediately
  # before calling it; on_exit then exits the shell itself with that code.
  if declare -f on_exit >/dev/null 2>&1; then
    (exit "$rc")
    on_exit
  fi
  exit "$rc"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/scriberr/scriberr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local arch asset tag latest_version current_version expected
  case "$(uname -m)" in
  x86_64) arch="x86_64" ;;
  aarch64 | arm64) arch="arm64" ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    exit 1
    ;;
  esac
  asset="Scriberr_Linux_${arch}.tar.gz"

  tag="${SCRIBERR_VERSION:-}"
  if [[ -z "$tag" ]]; then
    tag=$(basename "$(curl -fsSLI --proto '=https' --proto-redir '=https' -o /dev/null -w '%{url_effective}' "https://github.com/rishikanthc/Scriberr/releases/latest")")
  fi
  latest_version="${tag#v}"
  current_version=$(/opt/scriberr/scriberr -version 2>/dev/null | awk 'NR==1{print $2}')
  if [[ "$current_version" == "$latest_version" ]]; then
    msg_ok "${APP} is already up to date (${tag})"
    exit
  fi

  # Safety net: arm the restart-on-failure trap BEFORE stopping the
  # service. The download, checksum verification and extraction below also
  # run before the stop, so a failure there never interrupts the service.
  _SCRIBERR_UPDATE_STOPPED=0
  _SCRIBERR_UPDATE_WORK_DIR=''
  _SCRIBERR_UPDATE_REPLACED=0
  _SCRIBERR_UPDATE_BACKUP_DONE=0
  trap _scriberr_update_exit_trap EXIT

  msg_info "Downloading ${APP} ${tag}"
  _SCRIBERR_UPDATE_WORK_DIR=$(mktemp -d)
  if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$_SCRIBERR_UPDATE_WORK_DIR/$asset" \
    "https://github.com/rishikanthc/Scriberr/releases/download/${tag}/${asset}"; then
    msg_error "Failed to download ${asset}"
    exit 1
  fi
  if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$_SCRIBERR_UPDATE_WORK_DIR/checksums.txt" \
    "https://github.com/rishikanthc/Scriberr/releases/download/${tag}/checksums.txt"; then
    msg_error "Failed to download checksums.txt"
    exit 1
  fi
  expected=$(awk -v asset="$asset" '$2 == asset {print $1}' "$_SCRIBERR_UPDATE_WORK_DIR/checksums.txt")
  if [[ -z "$expected" ]] || ! echo "${expected}  ${_SCRIBERR_UPDATE_WORK_DIR}/${asset}" | sha256sum -c --quiet -; then
    msg_error "Checksum verification failed for ${asset}"
    exit 1
  fi
  mkdir -p "$_SCRIBERR_UPDATE_WORK_DIR/extract"
  tar -xzf "$_SCRIBERR_UPDATE_WORK_DIR/$asset" -C "$_SCRIBERR_UPDATE_WORK_DIR/extract"
  msg_ok "Downloaded ${APP} ${tag}"

  # The service is stopped only now that the new binary is verified and
  # extracted; the EXIT trap covers every failure from here on.
  msg_info "Stopping ${APP} Service"
  _SCRIBERR_UPDATE_STOPPED=1
  systemctl stop scriberr
  msg_ok "Stopped ${APP} Service"

  msg_info "Backing up ${APP} Data"
  rm -rf /opt/scriberr_data_backup /opt/scriberr_env_backup /opt/scriberr_version_backup
  cp -a /opt/scriberr/data /opt/scriberr_data_backup
  cp -a /opt/scriberr/scriberr.env /opt/scriberr_env_backup 2>/dev/null || true
  if [[ -f /opt/scriberr/.version ]]; then
    cp -a /opt/scriberr/.version /opt/scriberr_version_backup
  fi
  cp -a /opt/scriberr/scriberr /opt/scriberr/scriberr.bak
  _SCRIBERR_UPDATE_BACKUP_DONE=1
  msg_ok "Backed up ${APP} Data"

  msg_info "Updating ${APP} to ${tag}"
  install -m 0755 "$_SCRIBERR_UPDATE_WORK_DIR/extract/scriberr" /opt/scriberr/scriberr.new
  _SCRIBERR_UPDATE_REPLACED=1
  mv /opt/scriberr/scriberr.new /opt/scriberr/scriberr
  printf '%s\n' "$tag" >/opt/scriberr/.version
  msg_ok "Updated ${APP} to ${tag}"

  msg_info "Starting ${APP} Service"
  systemctl start scriberr
  # A Type=simple start returns at fork, before initialization: require
  # readiness before dropping recovery copies (trap restores on failure).
  if ! scriberr_update_ready; then
    msg_error "New ${APP} did not become ready; restoring the previous version"
    exit 1
  fi
  _SCRIBERR_UPDATE_STOPPED=0
  _SCRIBERR_UPDATE_REPLACED=0
  _SCRIBERR_UPDATE_BACKUP_DONE=0
  msg_ok "Started ${APP} Service"

  rm -rf -- "$_SCRIBERR_UPDATE_WORK_DIR"
  _SCRIBERR_UPDATE_WORK_DIR=''
  rm -rf /opt/scriberr_data_backup /opt/scriberr_env_backup /opt/scriberr_version_backup
  rm -f /opt/scriberr/scriberr.bak
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%shttp://%s:8080%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s The first start downloads the Python environments and models (several GB) and can take a while. Follow it with: journalctl -fu scriberr%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_creds '%s%s Initial administrator credentials (created locally during install, never exposed pre-registered): cat ~/scriberr.creds%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_creds}"
printf -v _cs_conf '%s%s Configuration: /opt/scriberr/scriberr.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
