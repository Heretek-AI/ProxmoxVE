#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/kurrier-org/kurrier

APP="Kurrier"
var_tags="${var_tags:-email;webmail;caldav;docker}"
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

  if [[ ! -d /opt/kurrier ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if [[ ! -f /opt/kurrier/docker-compose.yml ]]; then
    msg_error "No ${APP} docker-compose.yml Found!"
    exit 1
  fi

  if ! /opt/kurrier/kurrier-update; then
    msg_error "${APP} update failed!"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no string literal is repeated per line. Kurrier itself serves
# plain HTTP on 3000; the installer terminates TLS at nginx on 443
# with a generated self-signed certificate and sets WEB_URL to the
# https address, so the printed signup URL is the https one.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%shttps://%s/auth/signup%s\n%s%s Create the first account in the browser, then connect an email provider in Settings.%s\n%s%s For production, set WEB_URL/DAV_URL with a public domain in /opt/kurrier/.env.%s\n%s%s HTTPS uses a self-signed certificate generated at install (/etc/nginx/ssl/kurrier.crt); replace it with a CA-issued cert for production. The plain-HTTP app port 3000 stays on the container for LAN/proxy setups.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
