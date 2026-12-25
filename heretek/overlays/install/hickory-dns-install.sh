#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hickory-dns/hickory-dns

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Hickory DNS settings. All values can be preset for unattended installs.
#   HICKORY_DNS_VERSION   Tap package version (default: "latest", resolved
#                         dynamically from homebrew-tap pkg/packages.json
#                         or override with an explicit version string).
#   HICKORY_DNS_HOST      IPv4 listen address written to the config as
#                         listen_addrs_ipv4 (default: var_hickory_dns_host
#                         from the ct script, else 127.0.0.1, the tap
#                         formula service bind. Upstream defaults to
#                         0.0.0.0. The server speaks plain DNS over UDP
#                         and TCP with no DoT/DoH listener.)
#   HICKORY_DNS_PORT      Listen port (default: var_hickory_dns_port from
#                         the ct script, else 18053, the tap registry
#                         port; upstream's DNS default is 53)
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Optional tap release base override (unset by
#                         default; tap-pkg.func resolves hickory-dns-<version>)
# The tap package is the upstream hickory-dns Rust server binary built
# from source by Heretek-AI/homebrew-tap (portable x86-64-v2 build;
# upstream publishes no binary release assets), plus the pristine
# loopback forwarding sample share/hickory-dns/named.toml. The installer
# seeds the editable config once at the stable path
# /opt/hickory-dns/etc/hickory-dns/named.toml (outside the versioned tap
# keg, so 'current' swaps never orphan it) from the packaged sample, or a
# builtin template matching the formula sample when the sample is absent,
# and never overwrites an existing config: it may carry operator
# forwarders or zone credentials, so it is mode 0600. The seeded default
# forwards the root zone to 8.8.8.8 over both UDP and TCP; replace the
# forwarders and add local zones as needed, then restart the service.
# The service runs hickory-dns -c <config> -z <var dir> as the unprivileged
# nobody account (systemd User=/Group=), mirroring the formula service
# block. Starting as root makes the binary drop privileges itself, and its
# default group is 'nobody', which does not exist on Debian (the group is
# 'nogroup'), so it dies with "unable to lookup group 'nobody'". Install
# and update gate on a bounded DNS probe
# (a root NS query over UDP that accepts any well-formed reply for the
# transaction, including SERVFAIL when the upstream forwarder is not
# reachable), and updates roll back to the previous tap keg when
# validation, restart, or the probe fails after the active keg changed.
HICKORY_DNS_VERSION="${HICKORY_DNS_VERSION:-0.26.4_1}"
# Pinned immutable homebrew-tap release (formula pruned in M4; release retained for smoke baseline).
TAP_RELEASE_BASE="${TAP_RELEASE_BASE:-https://github.com/Heretek-AI/homebrew-tap/releases/download/hickory-dns-0.26.4_1}"
HICKORY_DNS_HOST="${HICKORY_DNS_HOST:-${var_hickory_dns_host:-127.0.0.1}}"
HICKORY_DNS_PORT="${HICKORY_DNS_PORT:-${var_hickory_dns_port:-18053}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable editable config outside the versioned tap keg. It mirrors the
# formula etc/hickory-dns/named.toml path but survives 'current' swaps,
# which would orphan a config kept inside the keg.
HICKORY_DNS_CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"
HICKORY_DNS_VAR_DIR="/opt/hickory-dns/var/hickory-dns"
HICKORY_DNS_SAMPLE_CONFIGS=("/opt/hickory-dns/current/share/hickory-dns/named.toml" "/opt/hickory-dns/current/etc/hickory-dns/named.toml")
HICKORY_DNS_SERVICE_FILE="/etc/systemd/system/hickory-dns.service"

# The unprivileged account the service runs as, resolved from the target
# instead of assumed: Debian ships user 'nobody' in group 'nogroup' (there
# is no 'nobody' group), while other distros use a 'nobody' group. Fall
# Only a group that actually resolves on the target is accepted; there
# is no primary-group fallback, which could silently pick an unrelated
# group sharing the user's GID. Resolved lazily (not at
# source time) so update paths and tests can stub getent.
hickory_dns_service_user() {
  if getent passwd nobody >/dev/null 2>&1; then
    printf '%s\n' "nobody"
    return 0
  fi
  return 1
}

hickory_dns_service_group() {
  if getent group nogroup >/dev/null 2>&1; then
    printf '%s\n' "nogroup"
    return 0
  fi
  if getent group nobody >/dev/null 2>&1; then
    printf '%s\n' "nobody"
    return 0
  fi
  return 1
}

# Resolve the service account once per run and report it. Prints
# "<user> <group>" on stdout; returns nonzero when neither resolves, so
# callers fail closed instead of writing a unit systemd cannot start.
hickory_dns_resolve_service_account() {
  local user="" group=""
  user="$(hickory_dns_service_user)" || return 1
  group="$(hickory_dns_service_group "$user")" || return 1
  if [[ -z "$user" || -z "$group" ]]; then
    return 1
  fi
  printf '%s %s\n' "$user" "$group"
}

# Give the runtime account ownership of the config, its parent directory,
# and the var tree so it can read its config and write zone/state files
# while modes stay restrictive (0600/0700): ownership, not widened modes.
# Parent directories that are shared container paths (/opt, /opt/hickory-dns)
# stay root-owned; only the leaf config directory needs service access.
hickory_dns_apply_service_ownership() {
  local user="$1" group="$2"
  chown "$user:$group" "$HICKORY_DNS_CONFIG_FILE" "$(dirname "$HICKORY_DNS_CONFIG_FILE")" || return 1
  chown -R "$user:$group" "$HICKORY_DNS_VAR_DIR" || return 1
}

# (Re)write the systemd unit to run as the resolved unprivileged account.
# Running via systemd User=/Group= means the process never starts as root,
# so the binary's own root-only privilege drop (which defaults to group
# 'nobody' and fails on Debian) is skipped. Arguments are the resolved
# user and group; callers pass the output of
# hickory_dns_resolve_service_account.
hickory_dns_write_service_unit() {
  local user="$1" group="$2"
  cat <<EOF >"$HICKORY_DNS_SERVICE_FILE"
[Unit]
Description=Hickory DNS authoritative, forwarding and stub resolver
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$user
Group=$group
ExecStart=/usr/local/bin/hickory-dns -c ${HICKORY_DNS_CONFIG_FILE} -z ${HICKORY_DNS_VAR_DIR}
WorkingDirectory=${HICKORY_DNS_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

# Loopback, wildcard, or a dotted-quad IPv4 address with each octet in
# range. Anything else (host names, IPv6 literals, paths, whitespace,
# leading-zero octets) is refused before it can reach the config file;
# listen_addrs_ipv4 takes IPv4 literals only.
hickory_dns_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if [[ "$octet" == 0?* && "$octet" != "0" ]]; then
        return 1
      fi
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

hickory_dns_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the checks below apply.
    ;;
  esac
  if [[ "$port" == 0?* ]]; then
    msg_error "${name} must not have leading zeros: $port"
    return 1
  fi
  # Reject overlong decimal strings before Bash arithmetic conversion:
  # Bash wraps integers wider than 64 bits, so 18446744073709551669 would
  # otherwise become 53 and pass the range check.
  if ((${#port} > 5)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! hickory_dns_host_valid "$HICKORY_DNS_HOST"; then
  msg_error "Invalid HICKORY_DNS_HOST value: $HICKORY_DNS_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or a LAN address)"
  exit 1
fi
if ! hickory_dns_port_valid HICKORY_DNS_PORT "$HICKORY_DNS_PORT"; then
  exit 1
fi
HICKORY_DNS_PORT=$((10#$HICKORY_DNS_PORT))
if [[ ! "$HICKORY_DNS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$HICKORY_DNS_VERSION" == *".."* ]]; then
  msg_error "Invalid HICKORY_DNS_VERSION value: $HICKORY_DNS_VERSION (expected latest or an exact version such as 0.26.4)"
  exit 1
fi

# First listen_addrs_ipv4 entry from the editable config, falling back to
# the tap formula loopback bind 127.0.0.1 when unset or malformed.
hickory_dns_config_host() {
  local host=""
  if [[ -s "$HICKORY_DNS_CONFIG_FILE" ]]; then
    host="$(sed -n 's/^[[:space:]]*listen_addrs_ipv4[[:space:]]*=[[:space:]]*\[[[:space:]]*"\([0-9.]*\)".*/\1/p' "$HICKORY_DNS_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$host" in
  '' | *[!0-9.]*)
    host="127.0.0.1"
    ;;
  *)
    # Dotted-quad IPv4 check; malformed values fall back to loopback.
    if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
      local octet
      for octet in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
        if ((10#$octet > 255)); then
          host="127.0.0.1"
          break
        fi
      done
    else
      host="127.0.0.1"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

hickory_dns_config_port() {
  local port=""
  if [[ -s "$HICKORY_DNS_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*listen_port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$HICKORY_DNS_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18053"
    ;;
  *)
    # Bound the digit count before Bash arithmetic conversion: an
    # overlong decimal such as 18446744073709551669 wraps modulo 2^64
    # to 53 and would otherwise pass the range check.
    if ((${#port} > 5)); then
      port="18053"
    else
      port=$((10#$port))
      if ((port < 1 || port > 65535)); then
        port="18053"
      fi
    fi
    ;;
  esac
  printf '%s\n' "$port"
}

# Probe host for a configured bind: the wildcard bind 0.0.0.0 is probed
# over loopback; explicit loopback and specific LAN binds are probed at
# the configured address.
hickory_dns_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded DNS liveness probe: send a root NS query over UDP and accept
# any well-formed reply for that transaction (including SERVFAIL when the
# upstream forwarder is unreachable), which proves hickory-dns is serving
# on the configured bind. The script exits nonzero on timeout or a bad or
# missing response.
hickory_dns_dns_once() {
  local host="$1" port="$2"
  python3 - "$host" "$port" >/dev/null 2>&1 <<'PY'
import socket
import struct
import sys

host = sys.argv[1]
port = int(sys.argv[2])
query = struct.pack("!HHHHHH", 0x4844, 0x0100, 1, 0, 0, 0) + b"\x00" + struct.pack("!HH", 2, 1)
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(8)
try:
    sock.sendto(query, (host, port))
    response, _ = sock.recvfrom(512)
except OSError:
    raise RuntimeError("dns probe request failed")
finally:
    sock.close()
if len(response) < 12 or response[:2] != query[:2] or not (response[2] & 0x80):
    raise RuntimeError("invalid dns probe response")
PY
}

hickory_dns_wait_for_dns() {
  local probe_host port deadline
  probe_host="$(hickory_dns_probe_host "$(hickory_dns_config_host)")"
  port="$(hickory_dns_config_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if hickory_dns_dns_once "$probe_host" "$port"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Patch a seeded copy of the packaged sample (or the builtin fallback
# below) with the validated install-time listener values. Every value
# reaching sed here is a validated IPv4 literal or integer, so none can
# contain the | delimiter, an ampersand, or a backslash.
hickory_dns_patch_config() {
  sed -i \
    -e "s|^[[:space:]]*listen_addrs_ipv4[[:space:]]*=.*|listen_addrs_ipv4 = [\"${HICKORY_DNS_HOST}\"]|" \
    -e "s|^[[:space:]]*listen_port[[:space:]]*=.*|listen_port = ${HICKORY_DNS_PORT}|" \
    "$HICKORY_DNS_CONFIG_FILE"
}

# Seed the editable config once. Prefer the packaged sample from the tap
# keg (share/hickory-dns/named.toml is the pristine pkgshare sample);
# fall back to a builtin template matching the formula sample when the
# sample is absent. Never overwrite an existing file: upgrades and
# reinstalls must preserve operator edits.
hickory_dns_seed_config() {
  if [[ -e "$HICKORY_DNS_CONFIG_FILE" ]]; then
    return 0
  fi
  local sample="" candidate
  mkdir -p "$(dirname "$HICKORY_DNS_CONFIG_FILE")" "$HICKORY_DNS_VAR_DIR"
  chmod 700 "$(dirname "$HICKORY_DNS_CONFIG_FILE")" "$HICKORY_DNS_VAR_DIR"
  for candidate in "${HICKORY_DNS_SAMPLE_CONFIGS[@]}"; do
    if [[ -s "$candidate" ]]; then
      sample="$candidate"
      break
    fi
  done
  (
    umask 077
    if [[ -n "$sample" ]]; then
      cp "$sample" "$HICKORY_DNS_CONFIG_FILE"
    else
      cat >"$HICKORY_DNS_CONFIG_FILE" <<EOF
# Editable Hickory DNS configuration (seeded from the tap formula sample).
# Loopback by default on unprivileged port 18053; upstream defaults to
# 0.0.0.0:53. Replace the 8.8.8.8 forwarder with your own resolvers and
# add local zones as needed, then: systemctl restart hickory-dns
listen_addrs_ipv4 = ["127.0.0.1"]
listen_port = 18053

[[zones]]
zone = "."
zone_type = "External"

[zones.stores]
type = "forward"

[[zones.stores.name_servers]]
ip = "8.8.8.8"
connections = [
    { protocol = { type = "udp" } },
    { protocol = { type = "tcp" } },
]

[zones.stores.options]
timeout = 5
EOF
    fi
  )
  hickory_dns_patch_config
  if [[ "$(hickory_dns_config_host)" != "$HICKORY_DNS_HOST" || "$(hickory_dns_config_port)" != "$HICKORY_DNS_PORT" ]]; then
    msg_error "Seeded config ${HICKORY_DNS_CONFIG_FILE} does not carry the requested listener ${HICKORY_DNS_HOST}:${HICKORY_DNS_PORT}; refusing a mismatched bind."
    return 1
  fi
  chmod 600 "$HICKORY_DNS_CONFIG_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

msg_info "Installing Hickory DNS from the homebrew-tap standalone release"
if ! tap_pkg_install hickory-dns "$HICKORY_DNS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of hickory-dns failed (nothing was activated). The standalone package must be published in the selected release (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=hickory-dns); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE:-default} and retry."
  exit 1
fi
if [[ ! -x /opt/hickory-dns/current/bin/hickory-dns ]]; then
  msg_error "Tap package activated but /opt/hickory-dns/current/bin/hickory-dns is missing or not executable."
  exit 1
fi
if ! version_output="$(/opt/hickory-dns/current/bin/hickory-dns --version 2>&1)"; then
  msg_error "Hickory DNS binary failed its --version execution probe on this host (missing CPU feature?): ${version_output}"
  tap_pkg_rollback hickory-dns >/dev/null 2>&1 || true
  exit 1
fi
ln -sf /opt/hickory-dns/current/bin/hickory-dns /usr/local/bin/hickory-dns
msg_ok "Installed Hickory DNS from the tap (${version_output})"

msg_info "Seeding Hickory DNS configuration and state directory"
mkdir -p "$HICKORY_DNS_VAR_DIR"
chmod 700 "$HICKORY_DNS_VAR_DIR"
if [[ -e "$HICKORY_DNS_CONFIG_FILE" ]]; then
  # Never overwrite an existing config: operator edits to listeners,
  # forwarders, zones, or credentials must survive reinstalls.
  msg_info "Existing ${HICKORY_DNS_CONFIG_FILE} preserved; operator config not overwritten"
else
  if ! hickory_dns_seed_config; then
    exit 1
  fi
  msg_ok "Seeded ${HICKORY_DNS_CONFIG_FILE} (mode 0600) from the packaged sample or builtin template"
fi
chmod 600 "$HICKORY_DNS_CONFIG_FILE"

# Resolve the unprivileged service account on this target (Debian has no
# 'nobody' group, only 'nogroup') and hand it ownership of the config and
# var tree. Without this the root-started binary dies looking up group
# 'nobody'; with User=/Group= below it never starts as root at all.
service_account="$(hickory_dns_resolve_service_account)" || {
  msg_error "Could not resolve an unprivileged service account (user nobody / group nogroup) on this system; refusing to run Hickory DNS as root."
  exit 1
}
service_user="${service_account%% *}"
service_group="${service_account##* }"
if ! hickory_dns_apply_service_ownership "$service_user" "$service_group"; then
  msg_error "Failed to give ${service_user}:${service_group} ownership of ${HICKORY_DNS_CONFIG_FILE} and ${HICKORY_DNS_VAR_DIR}."
  exit 1
fi
msg_ok "Service will run as ${service_user} (${service_group})"

# Write and reload the unit before validation so a validation failure
# never leaves the pre-fix root unit on disk with flipped ownership.
msg_info "Creating Service"
hickory_dns_write_service_unit "$service_user" "$service_group"
systemctl daemon-reload

msg_info "Validating Hickory DNS configuration"
if ! /opt/hickory-dns/current/bin/hickory-dns --validate -c "$HICKORY_DNS_CONFIG_FILE" -z "$HICKORY_DNS_VAR_DIR"; then
  msg_error "Hickory DNS configuration validation failed for ${HICKORY_DNS_CONFIG_FILE}; check the TOML syntax and run hickory-dns --validate -c ${HICKORY_DNS_CONFIG_FILE} -z ${HICKORY_DNS_VAR_DIR}"
  exit 1
fi
msg_ok "Configuration validated"

systemctl enable -q hickory-dns
systemctl restart hickory-dns
msg_ok "Created Service"

msg_info "Waiting for Hickory DNS probe"
if ! hickory_dns_wait_for_dns; then
  msg_error "Hickory DNS did not pass the UDP DNS probe within 120 seconds on $(hickory_dns_config_host):$(hickory_dns_config_port). Check: journalctl -u hickory-dns"
  exit 1
fi
msg_ok "Hickory DNS probe passed"

case "$(hickory_dns_config_host)" in
127.*)
  msg_info "Note: Hickory DNS binds loopback ($(hickory_dns_config_host):$(hickory_dns_config_port)) by default in plain DNS over UDP and TCP (no DoT/DoH listener). For LAN clients, set listen_addrs_ipv4/listen_port in ${HICKORY_DNS_CONFIG_FILE}, restrict access with a host firewall on a trusted network, and restart: systemctl restart hickory-dns."
  ;;
0.0.0.0)
  msg_info "Warning: Hickory DNS binds all interfaces ($(hickory_dns_config_host):$(hickory_dns_config_port)) in plain DNS, which makes it an open resolver if untrusted networks can reach it. Restrict access with a host firewall, customize forwarders/zones in ${HICKORY_DNS_CONFIG_FILE}, and restart: systemctl restart hickory-dns."
  ;;
*)
  msg_info "Warning: Hickory DNS binds $(hickory_dns_config_host):$(hickory_dns_config_port) in plain DNS. Restrict access to trusted networks with a host firewall, customize forwarders/zones in ${HICKORY_DNS_CONFIG_FILE}, and restart: systemctl restart hickory-dns."
  ;;
esac
msg_info "Note: the seeded config forwards the root zone to 8.8.8.8 over UDP and TCP. Replace the forwarder with your own resolvers (or add authoritative zones and zone files under /opt/hickory-dns/var/hickory-dns) in ${HICKORY_DNS_CONFIG_FILE}, then run: systemctl restart hickory-dns. The config is mode 0600 and preserved across updates, so operator edits are never overwritten."

motd_ssh
customize
cleanup_lxc
