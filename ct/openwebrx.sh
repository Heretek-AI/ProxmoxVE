#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://luarvique.github.io/ppa/

APP="OpenWebRX+"
var_tags="${var_tags:-hamradio;sdr;radio}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/openwebrx-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="openwebrx"
var_install="${NSAPP}-install"
color
catch_errors

# Update recovery for the /usr/bin/update path: once the updater stops
# openwebrx.service, any failure must put it back with the per-attempt
# config/data backup. The package indexes are fetched and the candidate
# version verified BEFORE anything is stopped, and the version marker
# is written only after the updated service passes its bounded
# readiness probe. Core's on_exit ends with exit, so it must run last;
# prime $? with the captured code before calling it.
_owrx_service_stopped=0
_owrx_backup_dir=""

owrx_restore_backup() {
  if [[ -n "${_owrx_backup_dir:-}" && -d "${_owrx_backup_dir}" ]]; then
    if [[ -f "${_owrx_backup_dir}/openwebrx.conf" ]]; then
      cp -a "${_owrx_backup_dir}/openwebrx.conf" /etc/openwebrx/openwebrx.conf 2>/dev/null || true
    fi
    local backup_file
    for backup_file in settings.json users.json bookmarks.json; do
      if [[ -f "${_owrx_backup_dir}/${backup_file}" ]]; then
        cp -a "${_owrx_backup_dir}/${backup_file}" "/var/lib/openwebrx/${backup_file}" 2>/dev/null || true
      fi
    done
  fi
}

owrx_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on a failing
  # command before on_exit runs; disable it first.
  set +e
  if [[ "$ec" -ne 0 && "${_owrx_service_stopped:-0}" == "1" ]]; then
    systemctl stop openwebrx >/dev/null 2>&1 || true
    owrx_restore_backup
    systemctl start openwebrx >/dev/null 2>&1 || true
    _owrx_service_stopped=0
  fi
  (exit "$ec")
  on_exit
}

owrx_wait_ready() {
  # Bounded readiness probe: service active AND port 8073 accepting
  # connections, within a fixed 120s deadline.
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet openwebrx; then
      if (exec 3<>"/dev/tcp/127.0.0.1/8073") 2>/dev/null; then
        return 0
      fi
    fi
    sleep 2
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg -s openwebrx &>/dev/null; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'owrx_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped (cf. ct/jumpserver.sh).
  local was_active=0
  if systemctl is-active --quiet openwebrx; then
    was_active=1
  fi

  # Fetch and verify BEFORE stopping anything: apt-get update refreshes
  # the signed index, then the candidate is compared with the installed
  # version. Any failure here leaves the running service untouched.
  msg_info "Refreshing ${APP} Package Indexes"
  if ! $STD apt-get update; then
    msg_error "Failed to refresh package indexes; ${APP} left running."
    exit 1
  fi
  msg_ok "Refreshed Package Indexes"

  local candidate installed
  candidate="$(apt-cache policy openwebrx 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  installed="$(dpkg-query -W -f='${Version}' openwebrx 2>/dev/null || echo '')"
  if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
    msg_error "OpenWebRX+ repository offered no openwebrx candidate; ${APP} left running."
    exit 1
  fi
  if [[ "$candidate" == "$installed" ]]; then
    msg_ok "No update required. ${APP} is already at ${installed}."
    exit 0
  fi

  # Candidate verified: only now stop the service for the upgrade.
  msg_info "Stopping Service"
  if ! systemctl stop openwebrx; then
    msg_error "Failed to stop ${APP}; aborting update."
    exit 1
  fi
  _owrx_service_stopped=1
  msg_ok "Stopped Service"

  # Per-attempt backup (unique directory per update attempt), taken
  # with the service stopped so the data files are consistent. It is
  # removed only after the updated service passes its readiness probe;
  # the EXIT trap restores it on any failure after the stop.
  _owrx_backup_dir="$(mktemp -d /var/lib/openwebrx/.update-backup.XXXXXX)"
  if [[ -z "$_owrx_backup_dir" || ! -d "$_owrx_backup_dir" ]]; then
    msg_error "Failed to create update backup directory; aborting update."
    exit 1
  fi
  if [[ -f /etc/openwebrx/openwebrx.conf ]]; then
    if ! cp -a /etc/openwebrx/openwebrx.conf "${_owrx_backup_dir}/openwebrx.conf"; then
      msg_error "Failed to back up OpenWebRX+ configuration; aborting update."
      exit 1
    fi
  fi
  local data_file
  for data_file in settings.json users.json bookmarks.json; do
    if [[ -f "/var/lib/openwebrx/${data_file}" ]]; then
      if ! cp -a "/var/lib/openwebrx/${data_file}" "${_owrx_backup_dir}/${data_file}"; then
        msg_error "Failed to back up ${data_file}; aborting update."
        exit 1
      fi
    fi
  done
  msg_ok "Backed up Data"

  msg_info "Updating ${APP} to ${candidate}"
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "openwebrx=${candidate}"; then
    msg_error "Failed to install ${APP} ${candidate}; restoring backup and restarting."
    exit 1
  fi
  msg_ok "Updated ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    if ! systemctl start openwebrx; then
      msg_error "Failed to start ${APP} after update; restoring backup and restarting."
      exit 1
    fi
    # Bounded startup check: keep the backup and the previous marker
    # until the updated service proves it starts. A failed probe exits
    # nonzero, and the EXIT trap restores the backup and restarts.
    # The marker is written only after this verified start.
    if ! owrx_wait_ready; then
      msg_error "${APP} did not become ready on port 8073 within 120s after update; restoring backup and restarting. Check: journalctl -u openwebrx -n 100"
      exit 1
    fi
    _owrx_service_stopped=0
    printf '%s\n' "${candidate}" >"$HOME/.openwebrx"
    msg_ok "Started Service"
  else
    msg_ok "Service was not running and stays stopped. Start it with: systemctl start openwebrx"
  fi
  rm -rf "${_owrx_backup_dir}"
  _owrx_backup_dir=""
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL (port 8073):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8073${CL}"
echo -e "${INFO}${YW} Create the admin account on first visit, then configure your SDR device in the settings.${CL}"
echo -e "${INFO}${YW} An SDR receiver (USB RTL-SDR etc.) must be passed through to this container, or use a network SDR (rtl_tcp) - see the OpenWebRX+ notes on the website for the host-side USB passthrough steps.${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u openwebrx -f${CL}"
