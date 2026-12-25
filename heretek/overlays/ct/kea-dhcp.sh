#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.isc.org/kea/

APP="Kea DHCP"
var_tags="${var_tags:-network;dhcp}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("Kea DHCP" would give "keadhcp"); set the slug explicitly
# AFTER variables() so core always resolves install/kea-dhcp-install.sh.
NSAPP="kea-dhcp"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' isc-kea-dhcp4 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /etc/kea/kea-dhcp4.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # The Debian package ships the service as isc-kea-dhcp4-server.service
  # (the short kea-dhcp4 name is only an alias on some releases);
  # resolve the unit that actually exists on this system.
  local kea_service="isc-kea-dhcp4-server"
  if ! systemctl cat isc-kea-dhcp4-server.service >/dev/null 2>&1; then
    kea_service="kea-dhcp4"
  fi

  # Record the pre-update state so an intentionally stopped service
  # stays stopped; only a running Kea is stopped and re-probed.
  local was_active=0
  if systemctl is-active --quiet "${kea_service}"; then
    was_active=1
  fi

  # The ISC Cloudsmith signing keyring is installed (and fingerprint-
  # verified) by install/kea-dhcp-install.sh. apt verifies the repo
  # signature against it below, before anything is stopped; if the
  # keyring is missing, abort here with the service untouched.
  local kea_keyring="/usr/share/keyrings/isc-kea-3-0-archive-keyring.gpg"
  if [[ ! -f "${kea_keyring}" ]]; then
    msg_error "ISC Kea apt keyring ${kea_keyring} is missing; reinstall ${APP} to restore it."
    exit 1
  fi

  local kea_codename=""
  kea_codename="$(awk -F= '/^VERSION_CODENAME=/{print $2; exit}' /etc/os-release 2>/dev/null || true)"
  if [[ ! "${kea_codename}" =~ ^[a-z][a-z0-9-]*$ ]]; then
    msg_error "Could not determine the Debian codename from /etc/os-release; refusing to update."
    exit 1
  fi

  msg_info "Updating ${APP} Package Lists"
  printf '%s\n' "deb [signed-by=${kea_keyring}] https://dl.cloudsmith.io/public/isc/kea-3-0/deb/debian ${kea_codename} main" >/etc/apt/sources.list.d/isc-kea-3-0.list
  $STD apt-get update
  msg_ok "Updated Package Lists"

  msg_info "Downloading ${APP} Upgrade"
  # Fetch (but do not install) the upgrade before stopping a running
  # server, so a network or repository failure leaves DHCP service up.
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y --download-only --only-upgrade isc-kea-dhcp4 isc-kea-common; then
    msg_error "Failed to download the ${APP} upgrade; the running service was left untouched."
    exit 1
  fi
  msg_ok "Downloaded ${APP} Upgrade"

  msg_info "Checking ${APP} Configuration"
  if ! kea-dhcp4 -t /etc/kea/kea-dhcp4.conf >/dev/null 2>&1; then
    msg_error "${APP} configuration is invalid; refusing to update. Details with: kea-dhcp4 -t /etc/kea/kea-dhcp4.conf"
    exit 1
  fi
  msg_ok "Checked ${APP} Configuration"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    if ! $STD systemctl stop "${kea_service}"; then
      msg_error "Failed to stop ${kea_service}; aborting update."
      exit 1
    fi
    msg_ok "Stopped Service"
  fi

  msg_info "Upgrading ${APP}"
  # Kea comes from ISC's Cloudsmith apt repository (the kea-3-0 LTS
  # branch, keyring installed by the installer). --force-confold keeps
  # the operator's /etc/kea/kea-dhcp4.conf (subnets, pools, options)
  # untouched on upgrade, which is also upstream's documented default
  # choice on upgrade.
  DEBIAN_FRONTEND=noninteractive $STD apt-get \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    install -y --only-upgrade isc-kea-dhcp4 isc-kea-common
  msg_ok "Upgraded ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Restarting Service"
    if ! $STD systemctl start "${kea_service}"; then
      msg_error "Failed to start ${kea_service} ${APP}. Check: journalctl -u ${kea_service}"
      exit 1
    fi
    # Bounded direct-API readiness probe: query the loopback HTTP
    # control socket (seeded at 127.0.0.1:8004 in kea-dhcp4.conf)
    # before success is reported. The kea-ctrl-agent was deprecated
    # in Kea 3.0 and removed in Kea 3.2; each daemon now serves its
    # own direct API, so no control agent is involved.
    local kea_probe_out=""
    local kea_deadline=$((SECONDS + 30))
    while ((SECONDS < kea_deadline)); do
      kea_probe_out="$(curl -sS --max-time 3 -X POST -H 'Content-Type: application/json' -d '{"command":"version-get"}' http://127.0.0.1:8004/ 2>/dev/null || true)"
      if printf '%s' "${kea_probe_out}" | grep -Eq '"result"[[:space:]]*:[[:space:]]*0[,}]'; then
        break
      fi
      sleep 1
    done
    if ! printf '%s' "${kea_probe_out}" | grep -Eq '"result"[[:space:]]*:[[:space:]]*0[,}]'; then
      msg_error "${APP} did not answer the loopback API (127.0.0.1:8004) within 30 seconds after restart. Check: journalctl -u ${kea_service}"
      exit 1
    fi
    msg_ok "Restarted Service"
  fi

  # Version marker is written only after the upgrade (and, for a
  # service that was running, a verified restart) succeeded, so a
  # failed update is retried on the next run instead of being
  # recorded as current.
  local kea_version=""
  kea_version="$(dpkg-query -W -f='${Version}' isc-kea-dhcp4 2>/dev/null || true)"
  if [[ -z "${kea_version}" ]]; then
    msg_error "Could not read the installed isc-kea-dhcp4 version; not writing the version marker."
    exit 1
  fi
  printf '%s\n' "${kea_version}" >"$HOME/.kea-dhcp"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /etc/kea before updating; see the Kea DHCP catalogue entry."
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET (proven Sonar-clean pattern; cf.
# ct/bind9.sh). Kea DHCP serves UDP 67/68, not HTTP, so no URL is
# printed: the container must sit on a LAN bridge (see catalogue).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _kd_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_kd_done}"
printf -v _kd_dhcp '%s%s DHCPv4 listens on UDP 67/68 on the container interface. Attach this container to a LAN bridge (vmbr) and add a subnet4 block in /etc/kea/kea-dhcp4.conf before serving clients:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_kd_dhcp}"
printf -v _kd_ip '%s%s%s%s' "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}"
echo -e "${_kd_ip}"
printf -v _kd_warn '%s%s Only one DHCP server may run per broadcast segment: disable DHCP on your router (or other servers) before enabling Kea here.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_kd_warn}"
printf -v _kd_paths '%s%s Config: /etc/kea/kea-dhcp4.conf | Validate: kea-dhcp4 -t /etc/kea/kea-dhcp4.conf | Leases: /var/lib/kea/kea-leases4.csv%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_kd_paths}"
