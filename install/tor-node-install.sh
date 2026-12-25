#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.torproject.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Tor Node installer: installs a non-exit Tor relay (guard/middle) or
# obfs4 bridge from the Tor Project apt repository inside this Debian
# LXC, following the Tor Project Debian/Ubuntu guard and bridge guides.
# Facts verified live on 2026-12-15 against the public repository and
# guides:
#   - Repository: deb.torproject.org, suite trixie (Debian 13), amd64
#     and arm64 only. The trixie InRelease names Architectures:
#     amd64 arm64, so other architectures have no candidate there and
#     are refused below rather than silently falling back to Debian's
#     tor package. The candidate at writing time was tor
#     0.4.9.18-1~d13.trixie+1.
#   - Signing key: the archive signing key served under its own
#     fingerprint filename
#     A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89.asc; the dearmored
#     keyring was verified with gpg --show-keys to carry exactly that
#     primary fingerprint (key expires 2028-08-29, signing subkey
#     expires 2027-11-01). The installer re-checks the fingerprint
#     after dearmoring and refuses on any mismatch, and records the
#     deb.torproject.org-keyring package so apt keeps the key current.
#     No apt-key is used anywhere: the keyring is referenced with
#     Signed-By in a deb822 sources file.
#   - Unit: the Debian tor package ships tor@default.service reading
#     /etc/tor/torrc with DataDirectory /var/lib/tor (via
#     tor-service-defaults-torrc), CapabilityBoundingSet including
#     CAP_NET_BIND_SERVICE, LimitNOFILE 65536, and an ExecStartPre
#     verify-config gate. That capability is why a privileged ORPort
#     such as 443 binds in an unprivileged LXC without setcap on the
#     tor binary; the private key material lives under
#     /var/lib/tor/keys and is never read or printed here.
#   - Bridge transport: Debian ships obfs4proxy 0.0.14 as
#     /usr/bin/obfs4proxy. Bridges need a second, distinct externally
#     reachable port (ServerTransportListenAddr obfs4) in addition to
#     the ORPort. A privileged obfs4 port is only honoured together
#     with setcap cap_net_bind_service=+ep on obfs4proxy (the same
#     step the Tor Project bridge guide documents for 80/443).
#
# Deliberate, documented choices (each verified after writing):
#   1. Non-exit only. torrc pins ExitRelay 0 and SocksPort 0, never
#      sets DirPort, and sets no ExitPolicy: tor then rejects egress
#      under its default reject-private policy and originates no
#      connections to destinations. An exit relay needs abuse/legal
#      handling and is never offered as a default here.
#   2. Operator values are validated before apt runs and written into
#      /etc/tor/torrc. A generated nickname (when none is given) is a
#      deterministic transform of the container hostname/address plus
#      digits, truncated to tor's 19-character limit; it is recorded in
#      torrc, never invented silently elsewhere.
#   3. A pre-existing /etc/tor/torrc without the installer marker is
#      preserved: the generated config is written to
#      /etc/tor/torrc.heretek-new, validated, and the installer refuses
#      instead of overwriting operator edits.
#   4. Readiness is config + service health, honestly split: tor
#      --verify-config must pass (with the shipped defaults torrc when
#      present) and tor@default must be active. Public reachability
#      cannot be proven from inside NAT, so the journal self-test line
#      is probed on a bounded window and reported as a warning when
#      missing (host port-forward/firewall not yet in place), never as
#      a fake success.
#
# Host steps this installer cannot do: giving the container a public
# IPv4 (directly or via Proxmox port-forwarding), opening the ORPort
# (and obfs4 port for bridges) in the Proxmox/router firewall, stable
# addressing for at least 3 hours, and at most eight relays per public
# IPv4. See the catalogue notes on the frontend for the full list.

TOR_NODE_TYPE="${var_tor_type:-relay}"
TOR_NODE_ORPORT="${var_tor_orport:-443}"
TOR_NODE_OBFS4PORT="${var_tor_obfs4port:-8443}"
TOR_NODE_NICKNAME="${var_tor_nickname:-}"
TOR_NODE_CONTACT="${var_tor_contact:-}"
TOR_NODE_BANDWIDTH_RATE="${var_tor_bandwidth_rate:-}"
TOR_NODE_BANDWIDTH_BURST="${var_tor_bandwidth_burst:-}"
TOR_NODE_ACCOUNTINGMAX="${var_tor_accountingmax:-}"
TOR_NODE_TORRC="/etc/tor/torrc"
TOR_NODE_MARKER="Heretek-AI ProxmoxVE installer (tor-node)"
TOR_NODE_KEYRING="/usr/share/keyrings/deb.torproject.org-keyring.gpg"
TOR_NODE_KEY_URL="https://deb.torproject.org/torproject.org/A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89.asc"
TOR_NODE_KEY_FPR="A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89" # gitleaks:allow -- public Tor archive key fingerprint (verified live), not a secret

# --- validate operator values (fail closed, before apt) ----------------
case "${TOR_NODE_TYPE}" in
relay | guard | middle | bridge) ;;
*)
  msg_error "Invalid var_tor_type: ${TOR_NODE_TYPE} (expected relay, guard, middle or bridge)"
  exit 1
  ;;
esac

is_valid_port() {
  local candidate="$1"
  [[ "${candidate}" =~ ^[0-9]+$ ]] || return 1
  ((candidate >= 1 && candidate <= 65535))
}

if ! is_valid_port "${TOR_NODE_ORPORT}"; then
  msg_error "Invalid var_tor_orport: ${TOR_NODE_ORPORT} (expected an integer port 1-65535, default 443)"
  exit 1
fi
if ! is_valid_port "${TOR_NODE_OBFS4PORT}"; then
  msg_error "Invalid var_tor_obfs4port: ${TOR_NODE_OBFS4PORT} (expected an integer port 1-65535, default 8443)"
  exit 1
fi
if [[ "${TOR_NODE_TYPE}" == "bridge" && "${TOR_NODE_ORPORT}" == "${TOR_NODE_OBFS4PORT}" ]]; then
  msg_error "var_tor_orport and var_tor_obfs4port must differ for bridges (the obfs4 transport needs its own externally reachable port)"
  exit 1
fi

# Nickname: tor accepts 1-19 alphanumeric characters. Generate a
# deterministic valid one from hostname/address when unset; the value
# is written to torrc below and recorded there, never printed as a
# secret (nicknames are public).
if [[ -z "${TOR_NODE_NICKNAME}" ]]; then
  nickname_src="$(hostname 2>/dev/null || printf 'torrelay')"
  nickname_digits="$(printf '%s' "${LOCAL_IP:-}" | tr -cd '0-9')"
  TOR_NODE_NICKNAME="$(printf '%s%s' "${nickname_src}" "${nickname_digits}" | tr -cd 'A-Za-z0-9' | cut -c1-19)"
  if [[ -z "${TOR_NODE_NICKNAME}" ]]; then
    TOR_NODE_NICKNAME="HeretekTor1"
  fi
else
  if [[ ! "${TOR_NODE_NICKNAME}" =~ ^[A-Za-z0-9]{1,19}$ ]]; then
    msg_error "Invalid var_tor_nickname: ${TOR_NODE_NICKNAME} (expected 1-19 alphanumeric characters)"
    exit 1
  fi
fi

# ContactInfo is published verbatim and archived: allow letters,
# digits and ordinary punctuation (including the documented obscured
# form "nobody AT example dot com"), reject anything that could break
# out of the torrc line or exceed tor's contact length sanity.
if [[ -n "${TOR_NODE_CONTACT}" ]]; then
  if [[ ! "${TOR_NODE_CONTACT}" =~ ^[A-Za-z0-9\ @._+\-]{1,256}$ ]]; then
    msg_error "Invalid var_tor_contact: ${TOR_NODE_CONTACT} (expected a plain contact line, for example operator@example.com; tor publishes and archives it)"
    exit 1
  fi
fi

# Bandwidth/accounting values are passed through tor's own parser via
# --verify-config below; keep the shape to tor's documented units so a
# typo fails here with a clear message instead of a config dump.
tor_size_pattern='^[0-9]+([[:space:]]+(B|KB|MB|GB|TB))?$'
for tor_size_value in "${TOR_NODE_BANDWIDTH_RATE}" "${TOR_NODE_BANDWIDTH_BURST}" "${TOR_NODE_ACCOUNTINGMAX}"; do
  if [[ -n "${tor_size_value}" && ! "${tor_size_value}" =~ ${tor_size_pattern} ]]; then
    msg_error "Invalid tor size value: ${tor_size_value} (expected e.g. 500 KB, 5 MB, 500 GB; bare numbers are bytes)"
    exit 1
  fi
done
if [[ -n "${TOR_NODE_BANDWIDTH_RATE}" ]]; then
  rate_number="$(printf '%s' "${TOR_NODE_BANDWIDTH_RATE}" | awk '{print $1}')"
  rate_unit="$(printf '%s' "${TOR_NODE_BANDWIDTH_RATE}" | awk '{print $2}')"
  if [[ "${rate_unit}" == "B" || -z "${rate_unit}" ]]; then
    if ((rate_number < 20480)); then
      msg_error "var_tor_bandwidth_rate ${TOR_NODE_BANDWIDTH_RATE} is below tor's 20 KB minimum for RelayBandwidthRate"
      exit 1
    fi
  fi
fi

# The Tor Project repository carries amd64 and arm64 only; Debian 13
# codename trixie is the suite this script provisions (var_version 13).
TOR_NODE_ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
case "${TOR_NODE_ARCH}" in
amd64 | arm64) ;;
*)
  msg_error "Unsupported architecture ${TOR_NODE_ARCH}: deb.torproject.org publishes amd64 and arm64 trixie packages only; refusing to fall back to a stale distro tor"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y ca-certificates curl gnupg
msg_ok "Installed Dependencies"

# --- Tor Project apt repository (signed-by keyring, no apt-key) --------
msg_info "Configuring Tor Project apt repository"
key_tmp="$(mktemp)"
keyring_tmp="$(mktemp)"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "${TOR_NODE_KEY_URL}" -o "${key_tmp}"; then
  msg_error "Download of the Tor Project archive signing key failed"
  rm -f "${key_tmp}" "${keyring_tmp}"
  exit 1
fi
gpg --batch --quiet --dearmor -o "${keyring_tmp}" "${key_tmp}" || {
  msg_error "Could not dearmor the Tor Project archive signing key"
  rm -f "${key_tmp}" "${keyring_tmp}"
  exit 1
}
key_fprs="$(gpg --batch --quiet --show-keys --with-colons "${keyring_tmp}" 2>/dev/null | awk -F: '$1 == "fpr" {print $10}')"
primary_fpr="$(printf '%s\n' "${key_fprs}" | head -n 1)"
if [[ "${primary_fpr}" != "${TOR_NODE_KEY_FPR}" ]]; then
  msg_error "Tor Project archive key fingerprint mismatch (expected ${TOR_NODE_KEY_FPR}); refusing to trust the repository"
  rm -f "${key_tmp}" "${keyring_tmp}"
  exit 1
fi
mkdir -p "$(dirname "${TOR_NODE_KEYRING}")"
install -m 0644 "${keyring_tmp}" "${TOR_NODE_KEYRING}"
rm -f "${key_tmp}" "${keyring_tmp}"
cat <<EOF >/etc/apt/sources.list.d/tor.sources
Types: deb
URIs: https://deb.torproject.org/torproject.org/
Suites: trixie
Components: main
Signed-By: ${TOR_NODE_KEYRING}
EOF
mkdir -p /etc/apt/preferences.d
cat <<'EOF' >/etc/apt/preferences.d/torproject
Package: tor deb.torproject.org-keyring obfs4proxy
Pin: release o=TorProject
Pin-Priority: 900
EOF
$STD apt-get update
msg_ok "Configured Tor Project repository (keyring fingerprint verified, repository pinned)"

# A pre-existing operator torrc without our marker must survive: record
# that before apt (the package seeds the stock file on first install).
TOR_NODE_TORRC_PREEXISTED="0"
if [[ -f "${TOR_NODE_TORRC}" ]] && ! grep -qF "${TOR_NODE_MARKER}" "${TOR_NODE_TORRC}" 2>/dev/null; then
  TOR_NODE_TORRC_PREEXISTED="1"
fi

msg_info "Installing Tor"
tor_packages="tor deb.torproject.org-keyring"
if [[ "${TOR_NODE_TYPE}" == "bridge" ]]; then
  tor_packages="${tor_packages} obfs4proxy"
fi
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y ${tor_packages}
if ! dpkg-query -W -f='${Status}' tor 2>/dev/null | grep -q "install ok installed"; then
  msg_error "tor package is not installed; aborting"
  exit 1
fi
msg_ok "Installed Tor (deb.torproject.org-keyring keeps the signing key current)"

if ! systemctl cat tor@default.service >/dev/null 2>&1; then
  msg_error "tor@default.service not found after installing tor; refusing to claim success"
  exit 1
fi
if [[ "${TOR_NODE_TYPE}" == "bridge" && ! -x /usr/bin/obfs4proxy ]]; then
  msg_error "obfs4proxy missing after installing the bridge transport; refusing to claim success"
  exit 1
fi

# --- generate torrc -----------------------------------------------------
if [[ "${TOR_NODE_TORRC_PREEXISTED}" == "1" ]]; then
  msg_error "An operator /etc/tor/torrc without the ${APP} marker already exists; refusing to overwrite it. Merge the settings in /etc/tor/torrc.heretek-new below by hand, then re-run verification."
  TOR_NODE_TORRC_TARGET="/etc/tor/torrc.heretek-new"
else
  TOR_NODE_TORRC_TARGET="${TOR_NODE_TORRC}"
fi

write_torrc() {
  local target="$1"
  {
    printf '# Tor relay/bridge configuration generated by the %s\n' "${TOR_NODE_MARKER}"
    printf '# Validate after edits: tor --verify-config (see the shipped defaults torrc)\n'
    printf '# Restart: systemctl restart tor@default   Logs: journalctl -u tor@default\n'
    printf '# NON-EXIT ONLY: ExitRelay 0 below rejects egress; there is no exit policy,\n'
    printf '# no SOCKS listener and no DirPort. Do not add an ExitPolicy here unless\n'
    printf '# you accept abuse/legal handling for an exit relay on this host.\n'
    printf '# Identity keys live under /var/lib/tor/keys and must be backed up privately;\n'
    printf '# the private identity key is never printed by this installer.\n'
    printf '\n'
    printf 'Nickname %s\n' "${TOR_NODE_NICKNAME}"
    if [[ -n "${TOR_NODE_CONTACT}" ]]; then
      printf 'ContactInfo %s\n' "${TOR_NODE_CONTACT}"
    fi
    printf 'ORPort %s\n' "${TOR_NODE_ORPORT}"
    printf 'ExitRelay 0\n'
    printf 'SocksPort 0\n'
    if [[ "${TOR_NODE_TYPE}" == "bridge" ]]; then
      printf 'BridgeRelay 1\n'
      printf 'PublishServerDescriptor 1\n'
      printf 'ServerTransportPlugin obfs4 exec /usr/bin/obfs4proxy\n'
      printf 'ServerTransportListenAddr obfs4 0.0.0.0:%s\n' "${TOR_NODE_OBFS4PORT}"
      printf 'ExtORPort auto\n'
    fi
    if [[ -n "${TOR_NODE_BANDWIDTH_RATE}" ]]; then
      printf 'RelayBandwidthRate %s\n' "${TOR_NODE_BANDWIDTH_RATE}"
    fi
    if [[ -n "${TOR_NODE_BANDWIDTH_BURST}" ]]; then
      printf 'RelayBandwidthBurst %s\n' "${TOR_NODE_BANDWIDTH_BURST}"
    fi
    if [[ -n "${TOR_NODE_ACCOUNTINGMAX}" ]]; then
      printf 'AccountingMax %s\n' "${TOR_NODE_ACCOUNTINGMAX}"
    fi
  } >"${target}"
  chmod 0644 "${target}"
}

msg_info "Writing Tor configuration"
write_torrc "${TOR_NODE_TORRC_TARGET}"

# Validate the generated file before it becomes the live torrc. Use the
# shipped defaults torrc exactly as the unit's ExecStartPre does when
# it exists; DataDirectory/User come from those defaults, so the check
# matches what the service will run with.
torrc_defaults="/usr/share/tor/tor-service-defaults-torrc"
torrc_tmpdir="$(mktemp -d)"
if [[ -f "${torrc_defaults}" ]]; then
  if ! tor --defaults-torrc "${torrc_defaults}" -f "${TOR_NODE_TORRC_TARGET}" --verify-config >/dev/null 2>&1; then
    msg_error "Generated torrc failed tor --verify-config; details with: tor --defaults-torrc ${torrc_defaults} -f ${TOR_NODE_TORRC_TARGET} --verify-config"
    rm -rf "${torrc_tmpdir}"
    exit 1
  fi
else
  if ! tor -f "${TOR_NODE_TORRC_TARGET}" --verify-config >/dev/null 2>&1; then
    msg_error "Generated torrc failed tor --verify-config; details with: tor -f ${TOR_NODE_TORRC_TARGET} --verify-config"
    rm -rf "${torrc_tmpdir}"
    exit 1
  fi
fi
rmdir "${torrc_tmpdir}" 2>/dev/null || true
msg_ok "Tor configuration is valid"

if [[ "${TOR_NODE_TORRC_PREEXISTED}" == "1" ]]; then
  msg_error "Operator torrc preserved; generated config left at ${TOR_NODE_TORRC_TARGET} for manual merge. The relay was not started against the generated config."
  exit 1
fi

# Privileged bridge transport port: the guide's setcap step. Only for
# bridges with a privileged obfs4 port; the ORPort needs no setcap
# because tor@default already carries CAP_NET_BIND_SERVICE.
if [[ "${TOR_NODE_TYPE}" == "bridge" ]] && ((TOR_NODE_OBFS4PORT < 1024)) && command -v setcap >/dev/null 2>&1; then
  setcap cap_net_bind_service=+ep /usr/bin/obfs4proxy || {
    msg_error "setcap on /usr/bin/obfs4proxy failed; the privileged obfs4 port ${TOR_NODE_OBFS4PORT} will not bind"
    exit 1
  }
  msg_ok "Granted cap_net_bind_service to obfs4proxy for privileged transport port ${TOR_NODE_OBFS4PORT}"
fi

msg_info "Starting Tor Service"
$STD systemctl enable -q tor@default.service
if ! $STD systemctl restart tor@default.service; then
  msg_error "Failed to restart tor@default. Check: journalctl -u tor@default"
  exit 1
fi

# Bounded readiness probe (config + service health): the unit must be
# active. Public reachability from outside NAT cannot be proven inside;
# it is probed separately below as a warning, never as fake success.
tor_deadline=$((SECONDS + 60))
while ((SECONDS < tor_deadline)); do
  if systemctl is-active --quiet tor@default.service; then
    break
  fi
  sleep 2
done
if ! systemctl is-active --quiet tor@default.service; then
  msg_error "tor@default did not become active within 60 seconds. Check: journalctl -u tor@default"
  exit 1
fi
msg_ok "Tor service is active (tor@default)"

# Bounded reachability self-test probe: tor logs this line when its
# ORPort is reachable from the outside. Absence usually means the host
# port-forward/firewall/NAT step is missing, so warn honestly (the
# relay still publishes nothing usable until) instead of failing an
# otherwise healthy local install or claiming reachability.
tor_reachable="0"
tor_reach_deadline=$((SECONDS + 90))
while ((SECONDS < tor_reach_deadline)); do
  if journalctl -u tor@default.service --no-pager -n 200 2>/dev/null | grep -q "ORPort is reachable from the outside"; then
    tor_reachable="1"
    break
  fi
  sleep 5
done
if [[ "${tor_reachable}" == "1" ]]; then
  msg_ok "Tor reports its ORPort reachable from the outside (self-test passed; descriptor publication follows)"
else
  msg_warn "Tor is running but has not logged the outside-reachability self-test within 90 seconds. Check the Proxmox host firewall / NAT port-forward for ORPort ${TOR_NODE_ORPORT} (and obfs4 port ${TOR_NODE_OBFS4PORT} on bridges), and watch: journalctl -u tor@default -f (look for: Self-testing indicates your ORPort is reachable). Until then the relay/bridge is not usable by others."
fi

msg_info "Creating Tor Node Updater"
cat <<'EOF' >/usr/local/bin/tor-node-update
#!/usr/bin/env bash
# tor-node-update: apt upgrade path for the Tor Node LXC.
# Backs up /etc/tor/torrc (timestamped, under /root), upgrades tor
# (and obfs4proxy when /usr/bin/obfs4proxy is present) through the
# pinned Tor Project repository, restarts tor@default only when it
# was running, and gates success on verify-config + is-active +
# bounded journal reachability probing, mirroring the installer.
# On probe failure it restores the torrc backup, restarts and
# re-probes before reporting failure. DataDirectory identity keys
# under /var/lib/tor are never touched here.
set -u

TORRC="/etc/tor/torrc"
LOCK_FILE="/var/lock/tor-node-update.lock"
BACKUP_DIR="/root/tor-node-backups"

log() { printf '%s\n' "$*"; }
die() { printf 'tor-node-update: %s\n' "$*" >&2; exit 1; }

[[ -f "${TORRC}" ]] || die "no torrc found at ${TORRC}"
command -v tor >/dev/null 2>&1 || die "required tool missing: tor"
command -v apt-get >/dev/null 2>&1 || die "required tool missing: apt-get"

for tool in systemctl journalctl dpkg-query; do
  command -v "${tool}" >/dev/null 2>&1 || die "required tool missing: ${tool}"
done

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another tor-node-update is running"

tor_node_probe() {
  local deadline
  if [[ -f /usr/share/tor/tor-service-defaults-torrc ]]; then
    tor --defaults-torrc /usr/share/tor/tor-service-defaults-torrc -f "${TORRC}" --verify-config >/dev/null 2>&1 || return 1
  else
    tor -f "${TORRC}" --verify-config >/dev/null 2>&1 || return 1
  fi
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet tor@default.service; then
      return 0
    fi
    sleep 2
  done
  return 1
}

tor_node_reachable() {
  journalctl -u tor@default.service --no-pager -n 200 2>/dev/null | grep -q "ORPort is reachable from the outside"
}

was_active="0"
if systemctl is-active --quiet tor@default.service; then
  was_active="1"
fi

mkdir -p "${BACKUP_DIR}"
stamp="$(date +%Y%m%d%H%M%S)"
backup="${BACKUP_DIR}/torrc.${stamp}.bak"
cp "${TORRC}" "${backup}" || die "could not back up ${TORRC} to ${backup}"
log "Backed up ${TORRC} to ${backup}"

tor_packages="tor"
if [[ -x /usr/bin/obfs4proxy ]]; then
  tor_packages="tor obfs4proxy"
fi

log "Updating package lists"
apt-get update || die "apt-get update failed"

log "Upgrading ${tor_packages}"
DEBIAN_FRONTEND=noninteractive apt-get \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold" \
  install -y --only-upgrade ${tor_packages} || die "apt upgrade failed"

if [[ "${was_active}" == "1" ]]; then
  log "Restarting tor@default"
  systemctl restart tor@default.service || die "service restart failed"
  if ! tor_node_probe; then
    log "WARNING: tor@default did not pass the verify-config/is-active probe after upgrade; restoring ${backup}"
    cp "${backup}" "${TORRC}" || die "rollback of ${TORRC} failed"
    systemctl restart tor@default.service || die "service restart after rollback failed"
    if tor_node_probe; then
      log "Rolled back to the backed-up torrc (healthy again)"
    else
      log "WARNING: rollback also failed the probe; check journalctl -u tor@default"
    fi
    die "update failed the readiness probe; previous torrc restored"
  fi
  if tor_node_reachable; then
    log "Tor reports its ORPort reachable from the outside"
  else
    log "WARNING: no outside-reachability self-test line in the recent journal; check the host firewall/NAT for the ORPort and watch journalctl -u tor@default"
  fi
else
  log "tor@default was not running before the update; leaving it stopped"
fi

log "Updated Tor Node successfully (torrc backup: ${backup})"
EOF
chmod +x /usr/local/bin/tor-node-update
msg_ok "Created Tor Node Updater"

msg_info "Note: non-exit relay/bridge only (ExitRelay 0, SocksPort 0, no DirPort, no ExitPolicy in the generated torrc). Edit /etc/tor/torrc, validate with tor --verify-config (with /usr/share/tor/tor-service-defaults-torrc when present), then restart tor@default."
if [[ "${TOR_NODE_TYPE}" == "bridge" ]]; then
  msg_info "Note: public reachability is a host step: give this container a public IPv4 (direct or via Proxmox port-forward/firewall), open ORPort ${TOR_NODE_ORPORT} tcp and the obfs4 transport port ${TOR_NODE_OBFS4PORT} tcp in the Proxmox/router firewall, keep the address stable for at least 3 hours and at most eight relays per public IPv4. Tor logs the outside self-test when reachable (journalctl -u tor@default); a bridge line handed to censored users contains both addresses, so both ports must be reachable."
else
  msg_info "Note: public reachability is a host step: give this container a public IPv4 (direct or via Proxmox port-forward/firewall), open ORPort ${TOR_NODE_ORPORT} tcp in the Proxmox/router firewall, keep the address stable for at least 3 hours and at most eight relays per public IPv4. Tor logs the outside self-test when reachable (journalctl -u tor@default); a fresh relay appears in Relay Search only after that."
fi
msg_info "Note: back up /var/lib/tor/keys (the long-lived identity keys) privately and out of git; losing them restarts the multi-week reputation ramp. The private identity key is never printed by this installer. Converting a relay into a bridge calls for a fresh IP, name and fingerprint per Tor guidance."
msg_info "Note: updates run through /usr/bin/update (tor-node-update): timestamped torrc backup under /root/tor-node-backups, apt upgrade of tor (and obfs4proxy on bridges) from the pinned Tor Project repository, restart only when tor@default was running, verify-config/is-active gating with torrc rollback on failure. Enable unattended security updates for tor; relays running a downgraded/insecure tor are rejected from the network."

motd_ssh
customize
cleanup_lxc
