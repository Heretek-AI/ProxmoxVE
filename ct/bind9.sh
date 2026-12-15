#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.isc.org/bind/

APP="BIND9"
var_tags="${var_tags:-network;dns}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing; set the slug explicitly AFTER variables() so core always
# resolves install/bind9-install.sh (cf. ct/weewx.sh).
NSAPP="bind9"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' bind9 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /etc/bind/named.conf.options ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Debian ships the service as named.service (alias bind9.service);
  # resolve the unit that actually exists on this system.
  local BIND9_SERVICE="named"
  if ! systemctl cat named.service >/dev/null 2>&1; then
    BIND9_SERVICE="bind9"
  fi

  # Record the pre-update state so an intentionally stopped service
  # stays stopped; only a running named is restarted and re-probed.
  local was_active=0
  if systemctl is-active --quiet "${BIND9_SERVICE}"; then
    was_active=1
  fi

  msg_info "Updating ${APP} Package Lists"
  $STD apt-get update
  msg_ok "Updated Package Lists"

  msg_info "Upgrading ${APP}"
  # BIND9 comes from Debian's apt archive (pinned via apt at install
  # time, upgraded to the current candidate here).
  # --force-confold keeps the operator's /etc/bind configuration
  # (named.conf.options restrictions, zones in named.conf.local)
  # untouched on upgrade, which is also upstream's documented
  # default choice on upgrade.
  DEBIAN_FRONTEND=noninteractive $STD apt-get \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    install -y --only-upgrade bind9 bind9-dnsutils
  msg_ok "Upgraded ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Restarting Service"
    if ! $STD systemctl restart "${BIND9_SERVICE}"; then
      msg_error "Failed to restart ${BIND9_SERVICE} ${APP}. Check: journalctl -u ${BIND9_SERVICE}"
      exit 1
    fi
    # Bounded dig readiness probe: named must answer on loopback
    # before success is reported (localhost is served locally,
    # no upstream network needed for the probe itself).
    local dig_out=""
    local bind9_deadline=$((SECONDS + 30))
    while ((SECONDS < bind9_deadline)); do
      dig_out="$(dig @127.0.0.1 localhost +short +time=2 +tries=1 2>/dev/null || true)"
      if [[ "${dig_out}" == *"127.0.0.1"* ]]; then
        break
      fi
      sleep 1
    done
    if [[ "${dig_out}" != *"127.0.0.1"* ]]; then
      msg_error "${APP} did not answer dig @127.0.0.1 localhost within 30 seconds after restart. Check: journalctl -u ${BIND9_SERVICE}"
      exit 1
    fi
    msg_ok "Restarted Service"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /etc/bind before updating; see the BIND9 catalogue entry."
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET (proven Sonar-clean pattern; cf.
# ct/weewx.sh). BIND9 serves DNS, not HTTP, so no URL is printed:
# clients are pointed at the container IP on UDP/TCP 53.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _b9_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_b9_done}"
printf -v _b9_dns '%s%s Point DNS clients at this container (UDP/TCP 53):%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_b9_dns}"
printf -v _b9_ip '%s%s%s%s' "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}"
echo -e "${_b9_ip}"
printf -v _b9_warn '%s%s Recursion is restricted to localhost and private RFC1918 ranges by the seeded config. Never open this resolver to the internet; edit the allow-* ranges in /etc/bind/named.conf.options if your LAN differs.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_b9_warn}"
printf -v _b9_paths '%s%s Config: /etc/bind/named.conf.options | Zones: /etc/bind/named.conf.local | Validate: named-checkconf%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_b9_paths}"
