#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/etesync/server

APP="EteSync"
var_tags="${var_tags:-sync;encryption;notes;calendar}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_etesync_version="${var_etesync_version:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing; set the slug explicitly AFTER variables() so core always
# resolves install/etesync-install.sh (cf. ct/albyhub.sh, #662/#702/#704).
NSAPP="etesync"
var_install="${NSAPP}-install"
color
catch_errors

# EteSync update recovery for the /usr/bin/update path: once the updater
# (installed by install/etesync-install.sh) stops etesync.service, any
# failure must put it back. The updater fetches and verifies the new
# release tag BEFORE stopping anything and restarts the service on
# failure via its own EXIT trap; the handler below is the second line
# of defence if this script itself fails after the updater delegated
# the restart. Core's on_exit ends with exit, so it must run last;
# prime $? with the captured code before calling it.
_es_service_stopped=0
es_restart_service_on_exit() {
  if [[ "$_es_service_stopped" == "1" ]]; then
    systemctl start etesync >/dev/null 2>&1 || true
    _es_service_stopped=0
  fi
}
es_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  es_restart_service_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/etesync-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /opt/etesync/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'es_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped (cf. ct/albyhub.sh).
  local was_active=0
  if systemctl is-active --quiet etesync; then
    was_active=1
    _es_service_stopped=1
  fi

  local target=""
  if [[ -n "${var_etesync_version:-}" && "${var_etesync_version}" != "latest" ]]; then
    target="v${var_etesync_version#v}"
  else
    target="latest"
  fi

  msg_info "Updating ${APP} to ${target}"
  # etesync-update fetches the upstream tags and verifies the target
  # commit BEFORE stopping etesync.service, then swaps the checkout,
  # syncs dependencies (uv sync --no-dev), migrates, collects static
  # files and restarts the service on failure. Upstream publishes git
  # tags but no GitHub releases, so the update is tag-based.
  if ! $STD /usr/local/bin/etesync-update "${target}"; then
    msg_error "Failed to update ${APP}; see journalctl -u etesync"
    exit 1
  fi
  msg_ok "Updated ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start etesync
    if ! systemctl is-active --quiet etesync; then
      msg_error "${APP} did not start after update; check: journalctl -u etesync"
      exit 1
    fi
    _es_service_stopped=0
    msg_ok "Started Service"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /var/lib/etesync (db.sqlite3, media/ and secret.txt) before updating; see the EteSync catalogue entry."
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8000${CL}"
echo -e "${INFO}${YW} Create the admin user inside the container (interactive):${CL}"
echo -e "${TAB}${GATEWAY}runuser -u etesync -- env HOME=/var/lib/etesync ETEBASE_EASY_CONFIG_PATH=/etc/etebase-server/etebase-server.ini /opt/etesync/.venv/bin/python /opt/etesync/manage.py createsuperuser${CL}"
echo -e "${INFO}${YW} Then create EteSync users at ${IP}:8000/admin/ and point the apps at this server (Advanced setting).${CL}"
echo -e "${INFO}${YW} Config: /etc/etebase-server/etebase-server.ini | Data: /var/lib/etesync${CL}"
