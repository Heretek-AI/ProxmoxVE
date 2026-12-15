#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/webstudio-is/webstudio | https://webstudio.is

APP="WebStudio"
var_tags="${var_tags:-web;builder;website-builder;visual-development}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Optional public Builder URL (no trailing slash), e.g. https://webstudio.example.com.
# Written to DEPLOYMENT_URL in /opt/webstudio/.env by install/webstudio-install.sh
# (upstream refuses to start on an empty value). Defaults to the
# container IP on port 3000 (plain HTTP in this install).
export var_webstudio_deployment_url="${var_webstudio_deployment_url:-}"
# Optional published-sites hostname suffix for PUBLISHER_HOST (e.g. wstdwork.example.com).
# Needs a wildcard DNS record; leave empty for Builder-only use (publishing disabled).
export var_webstudio_publisher_host="${var_webstudio_publisher_host:-}"
# Optional dev-login e-mail for DEV_LOGIN=true. The dev-login password is the
# AUTH_SECRET generated at install (see /opt/webstudio/CREDENTIALS.txt, mode 600).
export var_webstudio_dev_login_email="${var_webstudio_dev_login_email:-admin@example.com}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/webstudio/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/webstudio/webstudio-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u webstudio."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and
# the repeated reset hoisted into CL_RESET, so no empty string literal
# is repeated per line (Sonar shell:S1192). The Builder serves plain
# HTTP on 3000 in this install (put an HTTPS reverse proxy in front
# beyond a trusted LAN, per the catalog notes), so the address is
# printed scheme-less (Sonar shell:S5332).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access the Builder using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_login '%s%s Builder login (dev login): use the AUTH_SECRET in /opt/webstudio/CREDENTIALS.txt as the password.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_login}"
printf -v _cs_proxy '%s%s Set a real DEPLOYMENT_URL and DEV_LOGIN_EMAIL in /opt/webstudio/.env before use, and put an HTTPS reverse proxy in front.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_proxy}"
