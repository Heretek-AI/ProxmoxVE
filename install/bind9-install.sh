#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.isc.org/bind/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# EMPTY is the single empty string reused in this script; it
# keeps empty literals out of the command substitutions below.
EMPTY=""

# BIND9 is installed from Debian's apt archive (the bind9 package,
# currently 9.20.x on trixie): the version is pinned via apt by
# resolving the archive candidate and installing that exact
# version string, so the installed build is reproducible from the
# archive state at install time. bind9-dnsutils provides dig,
# used for the readiness probe below and by operators to test
# the resolver. The Debian package installs the service as
# named.service (alias bind9.service) and ships an AppArmor
# profile at /etc/apparmor.d/usr.sbin.named.
#
# The seeded /etc/bind/named.conf.options is only written on a
# fresh install (no operator config existed before apt ran), so
# a reinstall never clobbers local edits. Record that state
# BEFORE apt: the package's first install seeds the stock file
# itself, so a check after apt cannot distinguish a fresh
# install from a carried-over operator configuration.
BIND9_OPTIONS_PREEXISTED="0"
if [[ -f /etc/bind/named.conf.options ]]; then
  BIND9_OPTIONS_PREEXISTED="1"
fi

msg_info "Installing BIND9"
bind9_candidate="$(apt-cache policy bind9 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
if [[ -z "${bind9_candidate}" || "${bind9_candidate}" == "(none)" ]]; then
  msg_error "No bind9 candidate offered by the configured apt sources; refusing to continue."
  exit 1
fi
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "bind9=${bind9_candidate}" bind9-dnsutils
printf '%s\n' "$(dpkg-query -W -f='${Version}' bind9 2>/dev/null || printf '%s' "${EMPTY}")" >"$HOME/.bind9"
msg_ok "Installed BIND9"

msg_info "Configuring BIND9"
if ! dpkg-query -W -f='${Status}' bind9 2>/dev/null | grep -q "install ok installed"; then
  msg_error "bind9 package is not installed; aborting"
  exit 1
fi

# Debian ships the service as named.service (alias bind9.service);
# resolve the unit that actually exists on this system.
BIND9_SERVICE="named"
if ! systemctl cat named.service >/dev/null 2>&1; then
  BIND9_SERVICE="bind9"
fi

# Seed the restricted options file only when no operator config
# existed before apt ran (BIND9_OPTIONS_PREEXISTED above). The
# stock Debian file only sets the working directory and leaves
# recursion unrestricted (BIND's default allow-query mirrors
# allow-recursion, which defaults open), so a fresh install
# replaces it with the LAN-restricted seed below. The rest of
# the Debian layout is kept untouched: named.conf includes
# named.conf.options, named.conf.local (operator zones) and
# named.conf.root-hints.
if [[ "${BIND9_OPTIONS_PREEXISTED}" != "1" ]]; then
  msg_info "Writing default BIND9 configuration"
  mkdir -p /etc/bind
  cat <<'EOF' >/etc/bind/named.conf.options
// BIND9 options seeded by the Heretek-AI ProxmoxVE installer.
// Validate after edits with: named-checkconf
// Then restart the service: systemctl restart named
// (Debian ships an AppArmor profile for named at
// /etc/apparmor.d/usr.sbin.named; if named fails to start,
// check journalctl -u named for denials.)
//
// SECURITY: recursion below is restricted to localhost and the
// private RFC1918 ranges. Never widen allow-query /
// allow-recursion / allow-query-cache to the internet: an open
// resolver will be abused for reflection/amplification attacks.
// Edit the ranges if your LAN differs, then re-validate.

options {
	directory "/var/cache/bind";
	dnssec-validation auto;
	auth-nxdomain no;
	listen-on-v6 { any; };

	recursion yes;
	allow-query { localhost; 10.0.0.0/8; 172.16.0.0/12; 192.168.0.0/16; };
	allow-recursion { localhost; 10.0.0.0/8; 172.16.0.0/12; 192.168.0.0/16; };
	allow-query-cache { localhost; 10.0.0.0/8; 172.16.0.0/12; 192.168.0.0/16; };

	// Forwarding to public resolvers (seeded default). Remove
	// this block to recurse independently via the root hints
	// instead; external resolution needs egress either way.
	forwarders { 1.1.1.1; 8.8.8.8; };
};
EOF
  # The package owns the bind group for /etc/bind (named runs
  # unprivileged); keep the seed group-readable by it. If the
  # group is absent, fall back to world-readable like the stock
  # file so named can still read it.
  if chgrp bind /etc/bind/named.conf.options 2>/dev/null; then
    chmod 640 /etc/bind/named.conf.options
  else
    chmod 644 /etc/bind/named.conf.options
  fi
  msg_ok "Wrote default BIND9 configuration to /etc/bind/named.conf.options"
fi

# Validate the effective configuration (seeded, or a preserved
# operator file on reinstall) before (re)starting anything, so
# an invalid edit surfaces here instead of as a dead service.
if ! named-checkconf /etc/bind/named.conf >/dev/null 2>&1; then
  msg_error "BIND9 configuration is invalid. Details with: named-checkconf /etc/bind/named.conf"
  exit 1
fi
msg_ok "BIND9 configuration is valid"

# One readiness query: pass when dig prints a full DNS response
# header (any status code). A working named proves itself by
# answering at all; the reply code alone decides health, not the
# answer content, so a SERVFAIL from an unreachable forwarder
# still shows the daemon is serving. Communication errors carry
# no status header and fail the check. Names carry a trailing
# dot so the resolver search list can never rewrite them.
bind9_named_answers() {
  local probe_name="$1"
  local probe_type="$2"
  local probe_class="$3"
  local probe_out
  probe_out="$(dig @127.0.0.1 "${probe_name}" "${probe_type}" "${probe_class}" +time=2 +tries=1 2>&1 || printf '%s' "${EMPTY}")"
  [[ "${probe_out}" == *"status:"* ]]
}

bind9_probe_once() {
  bind9_named_answers "localhost." "A" "IN" || bind9_named_answers "version.bind." "TXT" "CH"
}

msg_info "Starting BIND9 Service"
$STD systemctl enable -q "${BIND9_SERVICE}"
if ! $STD systemctl restart "${BIND9_SERVICE}"; then
  msg_error "Failed to restart ${BIND9_SERVICE}. Check: journalctl -u ${BIND9_SERVICE}"
  exit 1
fi

# Bounded readiness probe: named must be active and answer a
# DNS query on loopback before success is reported. Both probe
# names are served locally by named itself, so no upstream
# network is needed. dig ships in bind9-dnsutils, installed
# above. The 60 second bound leaves room for a loaded host;
# a failed unit exits the wait at once with its journal shown.
bind9_healthy=0
bind9_deadline=$((SECONDS + 60))
while ((SECONDS < bind9_deadline)); do
  if systemctl is-active --quiet "${BIND9_SERVICE}" && bind9_probe_once; then
    bind9_healthy=1
    break
  fi
  if systemctl is-failed --quiet "${BIND9_SERVICE}"; then
    break
  fi
  sleep 2
done
if [[ "${bind9_healthy}" -ne 1 ]]; then
  journalctl -u "${BIND9_SERVICE}" -n 20 --no-pager || true
  msg_error "BIND9 did not answer a DNS query on 127.0.0.1 within 60 seconds. Check: journalctl -u ${BIND9_SERVICE}"
  exit 1
fi
msg_ok "BIND9 is healthy (${LOCAL_IP:-127.0.0.1}:53)"

motd_ssh
customize
cleanup_lxc
