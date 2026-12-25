#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/murtaza-nasir/speakr

APP="Speakr"
var_tags="${var_tags:-ai;transcription;audio}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/speakr/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/speakr/speakr-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u speakr."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line. Speakr itself serves plaintext HTTP on 8899 (put a
# TLS reverse proxy in front before exposing it beyond a trusted LAN,
# per the catalog notes), so the address is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:8899%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_creds '%s%s Admin credentials (generated at install, mode 600): /opt/speakr/admin.creds%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_creds}"
printf -v _cs_keys '%s%s Add your real API keys in /opt/speakr/.env (mode 600), then restart: systemctl restart speakr%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_keys}"
