#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Mailu/Mailu

APP="Mailu"
var_tags="${var_tags:-mail;smtp;imap;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# Mailu's front (nginx) container also binds the privileged mail ports
# (25/80/443/465/587/993/...) inside this container's own network
# namespace — an LXC owns its namespace, so no Proxmox host port
# forwarding or host networking is involved.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All default empty on purpose: the install script falls back to a
# placeholder domain/hostname and the pinned Mailu release, and an
# empty var_mailu_version inside the container means "latest" to
# update_script — a pinned default here would be re-exported every
# time /usr/bin/update re-sources this script and updates would
# never move past the pin.
export var_mailu_domain="${var_mailu_domain:-}"
export var_mailu_hostname="${var_mailu_hostname:-}"
export var_mailu_version="${var_mailu_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mailu-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mailu"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/mailu/docker-compose.yml || ! -x /usr/local/bin/mailu-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # mailu-update resolves the newest Mailu release (or the pinned
  # var_mailu_version when the operator sets one), moves only the
  # MAILU_VERSION pin in /opt/mailu/mailu.env, pulls the new images
  # and recreates the stack — upstream's documented update path
  # (docker compose pull && docker compose up -d). The generated
  # secrets in mailu.env and the data under /opt/mailu are never
  # rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/mailu-update "${var_mailu_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u mailu and docker compose -f /opt/mailu/docker-compose.yml logs. Back up /opt/mailu (mailu.env, certs, data, mail) before retrying."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args)
# and the repeated reset hoisted into CL_RESET, so no empty
# string literal is repeated per line.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access the web interface using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
mailu_url_host="${var_mailu_hostname:-${IP}}"
if [[ "${mailu_url_host}" == *:* && "${mailu_url_host}" != \[*\] ]]; then
  mailu_url_host="[${mailu_url_host}]"
fi
printf -v _cs_admin '%s%s%shttps://%s/admin%s' "${TAB}" "${GATEWAY}" "${BGN}" "${mailu_url_host}" "${CL_RESET}"
echo -e "${_cs_admin}"
printf -v _cs_webmail '%s%s Webmail (if enabled) is at https://%s/webmail%s' "${INFO}" "${YW}" "${mailu_url_host}" "${CL_RESET}"
echo -e "${_cs_webmail}"
printf -v _cs_first '%s%s Create the first administrator inside the container:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_flask '%sdocker compose -p mailu --project-directory /opt/mailu exec admin flask mailu admin me <your-domain> %s%s' "${TAB}" "'<strong-password>'" "${CL_RESET}"
echo -e "${_cs_flask}"
