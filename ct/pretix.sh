#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pretix/pretix

APP="pretix"
var_tags="${var_tags:-ticketing;events}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_pretix_version="${var_pretix_version:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("pretix-install"); set the slug explicitly AFTER variables()
# so core always resolves install/pretix-install.sh (cf. ct/albyhub.sh,
# ct/bettershift.sh).
NSAPP="pretix"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/pretix/pretix.cfg || ! -x /var/pretix/venv/bin/gunicorn ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local target="${var_pretix_version:-latest}"

  # pretix publishes no GitHub releases (tags only), so the update path is
  # PyPI-based: pretix-update resolves the target version, downloads the
  # wheels and takes a database backup BEFORE stopping any service, then
  # stops pretix-web/pretix-worker only for the pip swap + migrate/rebuild,
  # restarts previously active services, and writes the version marker
  # only after the /healthcheck/ probe passes (cf. ct/bettershift.sh).
  msg_info "Updating ${APP} to ${target}"
  if ! $STD /usr/local/bin/pretix-update "${target}"; then
    msg_error "${APP} update failed; check: journalctl -u pretix-web -u pretix-worker -n 50"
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
# repeated per line. pretix is served by nginx on port 8000 in front of
# gunicorn (put it behind an HTTPS reverse proxy beyond a trusted LAN,
# per the catalog notes), so the address is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:8000/control/%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First sign-in: admin@localhost - generated password in /root/pretix.creds (pct exec %s -- cat /root/pretix.creds). Change it immediately.%s' "${INFO}" "${YW}" "${CTID}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (database password + Django secret inside, mode 0600): /etc/pretix/pretix.cfg%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
