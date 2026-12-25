#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://weewx.com

APP="WeeWX"
var_tags="${var_tags:-weather;monitoring;sensors;iot}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing; set the slug explicitly AFTER variables() so core always
# resolves install/weewx-install.sh (cf. ct/etesync.sh).
NSAPP="weewx"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' weewx 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /etc/weewx/weewx.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Record the pre-update state so an intentionally running service is
  # verified afterwards. The upstream package postinst stops the old
  # daemon before upgrading and starts the new one after; a service the
  # operator had stopped is left as the package leaves it.
  local was_active=0
  if systemctl is-active --quiet weewx; then
    was_active=1
  fi

  msg_info "Updating ${APP} Package Lists"
  $STD apt-get update
  msg_ok "Updated Package Lists"

  msg_info "Upgrading ${APP}"
  # The installer adds upstream's apt repository (weewx.com/apt/python3,
  # signed-by /etc/apt/keyrings/weewx.gpg) — upgrades keep flowing from
  # there. --force-confold keeps the operator's /etc/weewx/weewx.conf
  # (station stanza, uploads, credentials) untouched, which is also
  # upstream's documented default choice on upgrade.
  DEBIAN_FRONTEND=noninteractive $STD apt-get \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    install -y --only-upgrade weewx
  msg_ok "Upgraded ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    $STD systemctl restart weewx
    if ! systemctl is-active --quiet weewx; then
      msg_error "${APP} did not start after update; check: journalctl -u weewx"
      exit 1
    fi
    msg_ok "Started Service"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /etc/weewx/weewx.conf and /var/lib/weewx before updating; see the WeeWX catalogue entry."
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET (proven Sonar-clean pattern; cf.
# ct/bettershift.sh). WeeWX serves no HTTP of its own, so no address is
# printed: the reports are static files inside the container.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _wx_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_wx_done}"
printf -v _wx_reports '%s%s WeeWX has no web interface of its own: it generates static reports at /var/www/html/weewx/index.html inside the container (first report after the first archive interval, ~5 minutes).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_wx_reports}"
printf -v _wx_serve '%s%s Serve that directory from your own web server (or a reverse proxy) to publish the reports; see the WeeWX catalogue entry.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_wx_serve}"
printf -v _wx_sim '%s%s It runs with the simulator driver by default (synthetic data, no station needed).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_wx_sim}"
printf -v _wx_edit '%s%sBefore real data can flow, edit the station stanza in /etc/weewx/weewx.conf (station_type + driver + hardware options), or run: weectl station reconfigure%s' "${TAB}" "${GATEWAY}" "${CL_RESET}"
echo -e "${_wx_edit}"
printf -v _wx_paths '%s%s Config: /etc/weewx/weewx.conf | Data: /var/lib/weewx | Reports: /var/www/html/weewx%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_wx_paths}"
