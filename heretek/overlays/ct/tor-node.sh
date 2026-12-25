#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.torproject.org/

APP="Tor Node"
var_tags="${var_tags:-network;tor;relay}"
# Honest sizing for a non-exit relay/bridge: the Tor Project minimum is
# 512 MB-1 GB RAM, a stable public IPv4 address with at least 10 Mbit/s
# up/down (16 Mbit/s recommended, 100 GByte/month outbound), 24/7 uptime
# and 7000 concurrent connections. This floors the container at 1 vCPU /
# 1024 MB / 8 GB so the instance can accept its filesystem cache and
# directory data without OOM; raise var_ram on a busy host.
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_tor_type selects the server role: relay|guard|middle (non-exit
# relay; guard and middle are the same torrc shape, kept as operator
# labels) or bridge (additionally installs obfs4proxy and an obfs4
# transport listener). var_tor_orport is the externally reachable ORPort
# (default 443), var_tor_obfs4port the distinct obfs4 transport port for
# bridges (default 8443; privileged values are only accepted together
# with the obfs4proxy capability step documented in the JSON notes).
# var_tor_nickname is the published relay handle ([A-Za-z0-9]{1,19});
# empty generates a valid one at install time and records it in torrc.
# var_tor_contact is the published ContactInfo line (use an abuse/
# operator address you actually monitor; it is archived and indexed).
# var_tor_bandwidth_rate / _burst are RelayBandwidthRate /
# RelayBandwidthBurst values such as "5 MB" (empty = no cap; tor
# requires at least 20 KB when set). var_tor_accountingmax is an
# optional AccountingMax such as "500 GB" for metered links (empty =
# no monthly cap).
export var_tor_type="${var_tor_type:-relay}"
export var_tor_orport="${var_tor_orport:-443}"
export var_tor_obfs4port="${var_tor_obfs4port:-8443}"
export var_tor_nickname="${var_tor_nickname:-}"
export var_tor_contact="${var_tor_contact:-}"
export var_tor_bandwidth_rate="${var_tor_bandwidth_rate:-}"
export var_tor_bandwidth_burst="${var_tor_bandwidth_burst:-}"
export var_tor_accountingmax="${var_tor_accountingmax:-}"

header_info "$APP"
variables
NSAPP="tor-node"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' tor 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /etc/tor/torrc ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/tor-node-update ]]; then
    msg_error "Tor Node updater not found at /usr/local/bin/tor-node-update; reinstall ${APP}."
    exit 1
  fi

  # tor-node-update backs up /etc/tor/torrc (timestamped, under
  # /root) before running apt-get upgrade for tor (and obfs4proxy on
  # bridges), restarts tor@default only when it was running, and gates
  # success on the same verify-config + is-active + journal-reachability
  # probes the installer uses. On probe failure it restores the torrc
  # backup, restarts, and re-probes before reporting failure.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/tor-node-update; then
    msg_error "Updating ${APP} failed (see output above; the updater restores the torrc backup on failure). Check: journalctl -u tor@default -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Tor relay/bridge running as tor@default (non-exit: ExitRelay 0, no SOCKS listener, no DirPort). ORPort is the configured external port (default 443); for bridges the obfs4 transport port (default 8443) must also be reachable. Configuration: /etc/tor/torrc; data and identity keys: /var/lib/tor (back up /var/lib/tor/keys privately - the private identity key is never printed).${CL}"
echo -e "${INFO}${YW} Reachability is a host step this script cannot do for you: the ORPort (and the obfs4 port on bridges) needs a public IPv4 address (direct or via Proxmox host port-forward/firewall) reachable from the internet and stable for at least 3 hours, with at most eight relays per public IPv4. Allow the ports in the Proxmox host firewall; tor logs the outside-reachability self-test when it succeeds (journalctl -u tor@default). Until then the relay publishes nothing and the bridge line connects nobody.${CL}"
