#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mopidy.com

APP="Mopidy"
var_tags="${var_tags:-media;music;mpd;streaming}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing; set the slug explicitly AFTER variables() so core always
# resolves install/mopidy-install.sh (cf. ct/weewx.sh).
NSAPP="mopidy"
var_install="${NSAPP}-install"
color
catch_errors

# Bounded web probe: the bundled mopidy-http server answers on 6680
# and serves the "Mopidy" client-list page at /. Used after an update
# restart; loopback only, never the LAN address.
mopidy_web_probe() {
  curl -fsSL --max-time 3 "http://127.0.0.1:6680/" 2>/dev/null | grep -q "<title>Mopidy</title>"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' mopidy 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /etc/mopidy/mopidy.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Record the pre-update state so a service the operator had stopped
  # stays stopped. The package postinst (mopidy/daemon=true, seeded by
  # the installer) starts the daemon on upgrade; restore the stopped
  # state afterwards when it was not running.
  local was_active=0
  if systemctl is-active --quiet mopidy; then
    was_active=1
  fi

  msg_info "Updating ${APP} Package Lists"
  $STD apt-get update
  msg_ok "Updated Package Lists"

  msg_info "Upgrading ${APP}"
  # The installer adds upstream's apt repository (apt.mopidy.com trixie,
  # deb822 signed-by /etc/apt/keyrings/mopidy-archive-keyring.gpg) —
  # upgrades keep flowing from there. --force-confold keeps the
  # operator's /etc/mopidy/mopidy.conf (music dirs, credentials for any
  # extensions added later) untouched.
  DEBIAN_FRONTEND=noninteractive $STD apt-get \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    install -y --only-upgrade mopidy mopidy-mpd
  msg_ok "Upgraded ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    $STD systemctl restart mopidy
    # Bounded startup check: the web UI must answer and serve its
    # client-list page before the update is reported successful.
    local healthy=0
    local attempt
    for attempt in $(seq 1 30); do
      if mopidy_web_probe; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "${APP} web UI did not answer after update; check: journalctl -u mopidy"
      exit 1
    fi
    msg_ok "Started Service"
  else
    $STD systemctl stop mopidy
    msg_ok "Service was not running and stays stopped"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /etc/mopidy/mopidy.conf and /var/lib/mopidy before updating; see the Mopidy catalogue entry."
  exit 0
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET (proven Sonar-clean pattern; cf.
# ct/weewx.sh). Mopidy has no authentication of its own: the HTTP
# (6680) and MPD (6600) listeners accept anyone who can reach them.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _mp_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_mp_done}"
printf -v _mp_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_mp_url}"
printf -v _mp_addr '%s%shttp://%s:6680%s' "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}"
echo -e "${_mp_addr}"
printf -v _mp_mpd '%s%s MPD (mopidy-mpd): %s:6600 - no password by default; keep both listeners on a trusted LAN only.%s' "${INFO}" "${YW}" "${IP}" "${CL_RESET}"
echo -e "${_mp_mpd}"
printf -v _mp_paths '%s%s Config: /etc/mopidy/mopidy.conf | Music: /srv/music | Data: /var/lib/mopidy | Logs: journalctl -u mopidy%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_mp_paths}"
