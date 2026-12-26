#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/saltcorn/saltcorn

APP="Saltcorn"
var_tags="${var_tags:-nocode;database;lowcode}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
SALTCORN_EMPTY=""
export var_saltcorn_version="${var_saltcorn_version:-${SALTCORN_EMPTY}}"

header_info "$APP"
variables
NSAPP="saltcorn"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /home/saltcorn/.config/.saltcorn || ! -f /etc/systemd/system/saltcorn.service ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned="${SALTCORN_EMPTY}"
  if [[ -n "${var_saltcorn_version:-${SALTCORN_EMPTY}}" && "${var_saltcorn_version}" != "latest" ]]; then
    pinned="${var_saltcorn_version#v}"
  fi

  # Resolve the newest stable @saltcorn/cli on npm (the installed
  # version is pinned in ~/.saltcorn-version by the installer).
  local current_version="${SALTCORN_EMPTY}"
  if [[ -f "$HOME/.saltcorn-version" ]]; then
    current_version="$(cat "$HOME/.saltcorn-version")"
  fi
  local target_version="${SALTCORN_EMPTY}"
  if [[ -n "${pinned}" ]]; then
    target_version="${pinned}"
  else
    target_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://registry.npmjs.org/%40saltcorn%2Fcli/latest | jq -r '.version // empty' 2>/dev/null)" || target_version="${SALTCORN_EMPTY}"
  fi
  if [[ -z "${target_version}" || ! "${target_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve a valid ${APP} version from npm"
    exit 1
  fi
  if [[ "${target_version}" == "${current_version}" ]]; then
    msg_ok "${APP} ${target_version} is already installed."
    exit 0
  fi
  if [[ -n "${current_version}" && "$(printf '%s\n%s\n' "${current_version}" "${target_version}" | sort -V | tail -n 1)" != "${target_version}" ]]; then
    msg_error "Resolved ${APP} ${target_version} is older than installed ${current_version}; refusing to downgrade"
    exit 1
  fi

  msg_info "Stopping ${APP} Service"
  systemctl stop saltcorn
  msg_ok "Stopped ${APP} Service"

  # Snapshot the env file (mode 0600, generated secrets) before any
  # upgrade so a failed update can be recovered by hand. Never
  # auto-restored: restoring over the live database would lose writes
  # accepted since the snapshot.
  local backup_dir="/opt/saltcorn/backups/pre-update-${current_version:-unknown}-$(date +%Y%m%d%H%M%S)"
  mkdir -p "${backup_dir}"
  cp -a /home/saltcorn/.config/.saltcorn "${backup_dir}/.saltcorn" || true
  cp -a /opt/saltcorn/saltcorn.env "${backup_dir}/saltcorn.env" || true
  if [[ -f "$HOME/.saltcorn-version" ]]; then
    cp -a "$HOME/.saltcorn-version" "${backup_dir}/.saltcorn-version" || true
  fi

  msg_info "Updating ${APP} to ${target_version}"
  # The CLI lives under the saltcorn user's npm prefix (~/.local, set
  # at install time); update that copy, not root's global prefix.
  # Skip lifecycle scripts and pass no legacy install flag: current
  # npm rejects unknown flags, and none is needed for this user.
  if ! $STD su - saltcorn -c "NODE_ENV=production npm install -g @saltcorn/cli@${target_version} --ignore-scripts"; then
    msg_error "${APP} update failed; check: journalctl -u saltcorn -n 50 (snapshot: ${backup_dir})"
    exit 1
  fi
  printf '%s\n' "${target_version}" >"$HOME/.saltcorn-version"
  msg_ok "Updated ${APP} to ${target_version}"

  msg_info "Running ${APP} Database Migrations"
  if ! $STD su - saltcorn -c "/home/saltcorn/.local/bin/saltcorn migrate"; then
    msg_error "${APP} migration failed; check: journalctl -u saltcorn -n 50 (snapshot: ${backup_dir})"
    exit 1
  fi
  msg_ok "Ran ${APP} Database Migrations"

  msg_info "Starting ${APP} Service"
  systemctl start saltcorn
  msg_ok "Started ${APP} Service"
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
printf -v _cs_link '%s%s%s%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s Open the URL and register: the first account becomes admin. No default credentials are created.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /home/saltcorn/.config/.saltcorn and /opt/saltcorn/saltcorn.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
