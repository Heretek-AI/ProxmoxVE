#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jumpserver/jumpserver

APP="JumpServer"
var_tags="${var_tags:-security;pam;bastion;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and
# keyctl. JumpServer is upstream's multi-container Compose stack
# (core/celery/koko/chen/web + PostgreSQL/Redis) running on the
# container's own Docker daemon; see install/jumpserver-install.sh
# for the memlock-ulimit normalization that nested runc requires.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/jumpserver-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="jumpserver"
var_install="${NSAPP}-install"
color
catch_errors

# JumpServer update recovery for the /usr/bin/update path: once the updater
# stops jumpserver.service, any failure must put it back. The updater
# (installed by install/jumpserver-install.sh) downloads and verifies the
# release BEFORE stopping anything and restarts the service on failure via
# its own EXIT trap; the handler below is the second line of defence if this
# script itself fails after the updater delegated the restart. Core's
# on_exit ends with exit, so it must run last; prime $? with the captured
# code before calling it.
_jms_service_stopped=0
jms_restart_service_on_exit() {
  if [[ "$_jms_service_stopped" == "1" ]]; then
    systemctl start jumpserver >/dev/null 2>&1 || true
    _jms_service_stopped=0
  fi
}
jms_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  jms_restart_service_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/jumpserver-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  trap 'jms_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped (cf. ct/humhub.sh).
  local was_active=0
  if systemctl is-active --quiet jumpserver; then
    was_active=1
  fi

  msg_info "Updating ${APP}"
  # The updater stops jumpserver.service itself once the replacement
  # release is verified; arm the recovery trap now so a failure after
  # that stop (here or in the updater) brings the service back.
  _jms_service_stopped=1
  $STD /usr/local/bin/jumpserver-update
  msg_ok "Updated ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start jumpserver
    _jms_service_stopped=0
    msg_ok "Started Service"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up ${APP} before updating; /usr/bin/update backs up the database and config first, see the upstream upgrading guide."
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web UI (https, port 80):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} SSH/SFTP bastion (KoKo) on port 2222:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:2222${CL}"
echo -e "${INFO}${YW} Default login: admin / ChangeMe — change it on first sign-in. Secrets live in /opt/jumpserver/config/config.txt (mode 600).${CL}"
