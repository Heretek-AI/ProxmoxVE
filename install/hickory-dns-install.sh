#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hickory-dns/hickory-dns

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
# Unattended installs must never block on a prompt: debconf, needrestart
# and apt-listchanges stay non-interactive even if the caller did not
# export these (the factory harness runs with stdin=/dev/null).
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
setting_up_container
network_check
update_os

# Hickory DNS settings. All values can be preset for unattended installs.
#   HICKORY_DNS_VERSION   Upstream release to build (default: 0.26.4,
#                         or var_hickory_dns_version; "latest" resolves
#                         the newest official GitHub release tag).
#   HICKORY_DNS_HOST      IPv4 listen address written to the config as
#                         listen_addrs_ipv4 (default: var_hickory_dns_host
#                         from the ct script, else 127.0.0.1 loopback.
#                         Upstream defaults to 0.0.0.0. The server speaks
#                         plain DNS over UDP and TCP - no TLS listener.)
#   HICKORY_DNS_PORT      Listen port (default: var_hickory_dns_port from
#                         the ct script, else 18053; upstream uses 53)
# Upstream publishes no Linux binary release assets for hickory-dns, so
# this installer builds the official release natively inside the LXC:
# it downloads the tagged v<version> source tarball from the official
# hickory-dns/hickory-dns GitHub repository over HTTPS and builds it
# with cargo (--locked, from the tarball's own Cargo.lock). If the
# tarball does not build (for example a tag without a lockfile), it
# falls back to the official crates.io package of the same version
# (`cargo install --locked hickory-dns`). The editable config is
# seeded once at /opt/hickory-dns/etc/hickory-dns/named.toml (mode
# 0600) from a builtin template matching upstream's forwarding sample
# and is never overwritten on reinstall: it may carry operator
# forwarders or zone credentials. The seeded default forwards the
# root zone to 8.8.8.8 over both UDP and TCP; replace the forwarders
# and add local zones as needed, then restart the service. The
# service runs hickory-dns -c <config> -z <var dir> as the
# unprivileged nobody account (systemd User=/Group=). Starting as
# root makes the binary drop privileges itself, and its default
# group is 'nobody', which does not exist on Debian (the group is
# 'nogroup'), so it dies with "unable to lookup group 'nobody'".
# Install gates on a bounded DNS probe (a root NS query over UDP
# that accepts any well-formed reply for the transaction, including
# SERVFAIL when the upstream forwarder is unreachable). Updates run
# through /usr/local/bin/hickory-dns-update (written by this
# installer), which builds the new release off to the side and only
# swaps it in after the staged binary passes --version and config
# validation; a failed restart or probe restores the previous
# binary and re-probes it.
HICKORY_DNS_VERSION="${HICKORY_DNS_VERSION:-${var_hickory_dns_version:-0.26.4}}"
HICKORY_DNS_VERSION="${HICKORY_DNS_VERSION#v}"
HICKORY_DNS_HOST="${HICKORY_DNS_HOST:-${var_hickory_dns_host:-127.0.0.1}}"
HICKORY_DNS_PORT="${HICKORY_DNS_PORT:-${var_hickory_dns_port:-18053}}"
HICKORY_BIN="/usr/local/bin/hickory-dns"
HICKORY_UPDATER="/usr/local/bin/hickory-dns-update"
# Stable editable config and zone/state directory, outside any
# build staging area, so updates never orphan them.
HICKORY_DNS_CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"
HICKORY_DNS_VAR_DIR="/opt/hickory-dns/var/hickory-dns"
HICKORY_VERSION_FILE="/opt/hickory-dns/VERSION"
HICKORY_DNS_SERVICE_FILE="/etc/systemd/system/hickory-dns.service"
HICKORY_CARGO_HOME="/root/.cargo"
HICKORY_RUSTUP_HOME="/root/.rustup"

# The unprivileged account the service runs as, resolved from the target
# instead of assumed: Debian ships user 'nobody' in group 'nogroup'
# (there is no 'nobody' group), while other distros use a 'nobody'
# group. Only a group that actually resolves on the target is accepted;
# there is no primary-group fallback, which could silently pick an
# unrelated group sharing the user's GID. Resolved lazily (not at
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
  local user group
  user="$(hickory_dns_service_user)" || return 1
  group="$(hickory_dns_service_group)" || return 1
  if [[ -z "${user:-}" || -z "${group:-}" ]]; then
    return 1
  fi
  printf '%s %s\n' "$user" "$group"
}

# Give the runtime account ownership of the config, its parent
# directory, and the var tree so it can read its config and write
# zone/state files while modes stay restrictive (0600/0700):
# ownership, not widened modes. Parent directories that are shared
# container paths (/opt, /opt/hickory-dns) stay root-owned; only the
# leaf config directory needs service access.
hickory_dns_apply_service_ownership() {
  local user="$1" group="$2"
  chown "$user:$group" "$HICKORY_DNS_CONFIG_FILE" "$(dirname "$HICKORY_DNS_CONFIG_FILE")" || return 1
  chown -R "$user:$group" "$HICKORY_DNS_VAR_DIR" || return 1
}

# (Re)write the systemd unit to run as the resolved unprivileged
# account. Running via systemd User=/Group= means the process never
# starts as root, so the binary's own root-only privilege drop
# (which defaults to group 'nobody' and fails on Debian) is skipped.
# Arguments are the resolved user and group.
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
ExecStart=${HICKORY_BIN} -c ${HICKORY_DNS_CONFIG_FILE} -z ${HICKORY_DNS_VAR_DIR}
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
  local host="$1" octet
  local -a octets
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    octets=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}")
    for octet in "${octets[@]}"; do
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
  if [[ ! "$port" =~ ^[0-9]+$ ]]; then
    msg_error "Invalid ${name} value: $port"
    return 1
  fi
  if [[ "$port" == 0?* ]]; then
    msg_error "${name} must not have leading zeros: $port"
    return 1
  fi
  # Reject overlong decimal strings before Bash arithmetic conversion:
  # Bash wraps integers wider than 64 bits, so 18446744073709551669
  # would otherwise become 53 and pass the range check.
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
if [[ "${HICKORY_DNS_VERSION}" != "latest" && ! "${HICKORY_DNS_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid HICKORY_DNS_VERSION value: $HICKORY_DNS_VERSION (expected latest or an exact X.Y.Z version such as 0.26.4)"
  exit 1
fi

# First listen_addrs_ipv4 entry from the editable config, falling back
# to the loopback bind 127.0.0.1 when unset or malformed.
hickory_dns_config_host() {
  local host octet
  local -a octets
  if [[ -s "$HICKORY_DNS_CONFIG_FILE" ]]; then
    host="$(sed -n 's/^[[:space:]]*listen_addrs_ipv4[[:space:]]*=[[:space:]]*\[[[:space:]]*"\([0-9.]*\)".*/\1/p' "$HICKORY_DNS_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  if [[ -z "${host:-}" || ! "${host}" =~ ^[0-9.]+$ ]]; then
    printf '%s\n' "127.0.0.1"
    return 0
  fi
  # Dotted-quad IPv4 check; malformed values fall back to loopback.
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    octets=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}")
    for octet in "${octets[@]}"; do
      if ((10#$octet > 255)); then
        printf '%s\n' "127.0.0.1"
        return 0
      fi
    done
    printf '%s\n' "$host"
    return 0
  fi
  printf '%s\n' "127.0.0.1"
}

hickory_dns_config_port() {
  local port
  if [[ -s "$HICKORY_DNS_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*listen_port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$HICKORY_DNS_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  if [[ -z "${port:-}" || ! "$port" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "18053"
    return 0
  fi
  # Bound the digit count before Bash arithmetic conversion: an
  # overlong decimal such as 18446744073709551669 wraps modulo 2^64
  # to 53 and would otherwise pass the range check.
  if ((${#port} > 5)); then
    printf '%s\n' "18053"
    return 0
  fi
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    printf '%s\n' "18053"
    return 0
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: the wildcard bind 0.0.0.0 is probed
# over loopback; explicit loopback and specific LAN binds are probed
# at the configured address.
hickory_dns_probe_host() {
  local host="$1"
  if [[ "$host" == "0.0.0.0" ]]; then
    printf '%s\n' "127.0.0.1"
    return 0
  fi
  printf '%s\n' "$host"
}

# One bounded DNS liveness probe: send a root NS query over UDP and
# accept any well-formed reply for that transaction (including
# SERVFAIL when the upstream forwarder is unreachable), which proves
# hickory-dns is serving on the configured bind. Exits nonzero on
# timeout or a bad or missing response.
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

# Patch a seeded config with the validated install-time listener
# values. Every value reaching sed here is a validated IPv4 literal
# or integer, so none can contain the | delimiter, an ampersand, or
# a backslash.
hickory_dns_patch_config() {
  sed -i \
    -e "s|^[[:space:]]*listen_addrs_ipv4[[:space:]]*=.*|listen_addrs_ipv4 = [\"${HICKORY_DNS_HOST}\"]|" \
    -e "s|^[[:space:]]*listen_port[[:space:]]*=.*|listen_port = ${HICKORY_DNS_PORT}|" \
    "$HICKORY_DNS_CONFIG_FILE"
}

# Seed the editable config once from a builtin template matching
# upstream's forwarding sample. Never overwrite an existing file:
# upgrades and reinstalls must preserve operator edits.
hickory_dns_seed_config() {
  if [[ -e "$HICKORY_DNS_CONFIG_FILE" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$HICKORY_DNS_CONFIG_FILE")" "$HICKORY_DNS_VAR_DIR"
  chmod 700 "$(dirname "$HICKORY_DNS_CONFIG_FILE")" "$HICKORY_DNS_VAR_DIR"
  (
    umask 077
    cat >"$HICKORY_DNS_CONFIG_FILE" <<EOF
# Editable Hickory DNS configuration.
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
  )
  hickory_dns_patch_config
  if [[ "$(hickory_dns_config_host)" != "$HICKORY_DNS_HOST" || "$(hickory_dns_config_port)" != "$HICKORY_DNS_PORT" ]]; then
    msg_error "Seeded config ${HICKORY_DNS_CONFIG_FILE} does not carry the requested listener ${HICKORY_DNS_HOST}:${HICKORY_DNS_PORT}; refusing a mismatched bind."
    return 1
  fi
  chmod 600 "$HICKORY_DNS_CONFIG_FILE"
}

# Resolve "latest" to the newest official GitHub release tag (scheme
# and host are fixed; only the tag name is taken from the response).
hickory_dns_resolve_version() {
  local requested="$1" tag resolved
  requested="${requested#v}"
  if [[ "$requested" != "latest" ]]; then
    if [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "$requested"
      return 0
    fi
    return 1
  fi
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/hickory-dns/hickory-dns/releases/latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  resolved="${tag#v}"
  if [[ ! "$resolved" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    return 1
  fi
  printf '%s' "$resolved"
}

# Ensure a cargo toolchain is available (rustup, stable, minimal
# profile, for root; the toolchain under /root/.cargo and
# /root/.rustup is reused by later updates). Fails closed when cargo
# is still unavailable afterwards.
hickory_dns_ensure_cargo() {
  export PATH="${HICKORY_CARGO_HOME}/bin:${PATH}"
  export CARGO_HOME="${HICKORY_CARGO_HOME}"
  export RUSTUP_HOME="${HICKORY_RUSTUP_HOME}"
  if command -v cargo >/dev/null 2>&1; then
    return 0
  fi
  if ! curl --proto '=https' --tlsv1.2 -sSf --retry 3 --connect-timeout 30 --max-time 300 \
    https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal --no-modify-path; then
    return 1
  fi
  command -v cargo >/dev/null 2>&1
}

# Build the requested upstream release into a staging cargo root and
# print the staged binary path. Primary path: the official tagged
# source tarball over HTTPS, built with cargo (--locked) from the
# tarball itself. Fallback: the official crates.io package of the
# same version. The caller owns cleanup of the returned directory.
hickory_dns_build_binary() {
  local version="$1" build_tmp src_dir stage_dir tarball
  build_tmp="$(mktemp -d)" || return 1
  src_dir="${build_tmp}/src"
  stage_dir="${build_tmp}/stage"
  tarball="${build_tmp}/hickory-dns-v${version}.tar.gz"
  mkdir -p "$src_dir" "$stage_dir" || {
    rm -rf "$build_tmp"
    return 1
  }
  export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
  if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    "https://github.com/hickory-dns/hickory-dns/archive/refs/tags/v${version}.tar.gz" -o "$tarball" &&
    tar --no-same-owner --strip-components=1 -xzf "$tarball" -C "$src_dir"; then
    if [[ -f "${src_dir}/bin/Cargo.toml" ]]; then
      if (cd "$src_dir" && cargo install --locked --path bin --root "$stage_dir") &&
        [[ -x "${stage_dir}/bin/hickory-dns" ]]; then
        printf '%s\n' "${stage_dir}/bin/hickory-dns"
        return 0
      fi
    fi
    if (cd "$src_dir" && cargo install --locked --path . --root "$stage_dir") &&
      [[ -x "${stage_dir}/bin/hickory-dns" ]]; then
      printf '%s\n' "${stage_dir}/bin/hickory-dns"
      return 0
    fi
  fi
  # Tarball path failed (download, extraction, or build): fall back
  # to the same release from crates.io before giving up.
  rm -rf "$stage_dir"
  mkdir -p "$stage_dir" || {
    rm -rf "$build_tmp"
    return 1
  }
  if cargo install --locked --version "$version" --root "$stage_dir" hickory-dns &&
    [[ -x "${stage_dir}/bin/hickory-dns" ]]; then
    printf '%s\n' "${stage_dir}/bin/hickory-dns"
    return 0
  fi
  rm -rf "$build_tmp"
  return 1
}

# Write the standalone updater used by ct/hickory-dns.sh
# update_script. It rebuilds the requested upstream release off to
# the side (official source tarball, crates.io fallback), proves the
# staged binary runs and validates the existing config, and only
# then swaps it in, restarts the service, and gates on the bounded
# DNS probe. On restart/probe failure it restores the previous
# binary, restarts, and re-probes. The operator config is never
# touched. Runs standalone (no core functions), so it may use an
# EXIT trap - but never consumes stdin.
hickory_dns_write_updater() {
  cat <<'HICKORY_UPDATER_EOF' >"$HICKORY_UPDATER"
#!/usr/bin/env bash
# Hickory DNS updater: rebuilds the requested official upstream
# release natively (tagged source tarball over HTTPS, crates.io
# fallback) and swaps it in only after the staged binary passes
# --version and config validation, the service restarts, and the
# bounded DNS probe answers. A failed restart/probe restores the
# previous binary. Usage: hickory-dns-update [latest | X.Y.Z]
set -euo pipefail
exec </dev/null
export DEBIAN_FRONTEND=noninteractive

BIN="/usr/local/bin/hickory-dns"
PREV_BIN="/usr/local/bin/hickory-dns.prev"
CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"
VAR_DIR="/opt/hickory-dns/var/hickory-dns"
VERSION_FILE="/opt/hickory-dns/VERSION"
SERVICE="hickory-dns"
LOCK_FILE="/run/hickory-dns-update.lock"
CARGO_HOME_DIR="/root/.cargo"
RUSTUP_HOME_DIR="/root/.rustup"
export PATH="${CARGO_HOME_DIR}/bin:${PATH}"
export CARGO_HOME="${CARGO_HOME_DIR}"
export RUSTUP_HOME="${RUSTUP_HOME_DIR}"
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"

err() {
  printf 'ERROR: %s\n' "$*" >&2
}

exec 9>"${LOCK_FILE}" || {
  err "cannot open update lock ${LOCK_FILE}"
  exit 1
}
if ! flock -n 9; then
  err "another Hickory DNS update is already running (lock ${LOCK_FILE} held); aborting"
  exit 1
fi

if [[ ! -x "${BIN}" ]]; then
  err "no Hickory DNS installation found at ${BIN}; reinstall Hickory DNS"
  exit 1
fi
if [[ ! -s "${CONFIG_FILE}" ]]; then
  err "Hickory DNS config ${CONFIG_FILE} not found; reinstall Hickory DNS"
  exit 1
fi
if [[ ! -f "/etc/systemd/system/${SERVICE}.service" ]]; then
  err "Hickory DNS service unit not found; reinstall Hickory DNS"
  exit 1
fi

resolve_version() {
  local requested="$1" tag resolved
  requested="${requested#v}"
  if [[ "${requested}" != "latest" ]]; then
    if [[ "${requested}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "${requested}"
      return 0
    fi
    return 1
  fi
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/hickory-dns/hickory-dns/releases/latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  resolved="${tag#v}"
  if [[ "${resolved}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s' "${resolved}"
    return 0
  fi
  return 1
}

ensure_cargo() {
  if command -v cargo >/dev/null 2>&1; then
    return 0
  fi
  if ! curl --proto '=https' --tlsv1.2 -sSf --retry 3 --connect-timeout 30 --max-time 300 \
    https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal --no-modify-path; then
    return 1
  fi
  command -v cargo >/dev/null 2>&1
}

build_binary() {
  local version="$1" build_tmp src_dir stage_dir tarball
  build_tmp="$(mktemp -d)" || return 1
  BUILD_TMP="${build_tmp}"
  src_dir="${build_tmp}/src"
  stage_dir="${build_tmp}/stage"
  tarball="${build_tmp}/hickory-dns-v${version}.tar.gz"
  mkdir -p "${src_dir}" "${stage_dir}" || return 1
  if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    "https://github.com/hickory-dns/hickory-dns/archive/refs/tags/v${version}.tar.gz" -o "${tarball}" &&
    tar --no-same-owner --strip-components=1 -xzf "${tarball}" -C "${src_dir}"; then
    if [[ -f "${src_dir}/bin/Cargo.toml" ]]; then
      if (cd "${src_dir}" && cargo install --locked --path bin --root "${stage_dir}") &&
        [[ -x "${stage_dir}/bin/hickory-dns" ]]; then
        printf '%s\n' "${stage_dir}/bin/hickory-dns"
        return 0
      fi
    fi
    if (cd "${src_dir}" && cargo install --locked --path . --root "${stage_dir}") &&
      [[ -x "${stage_dir}/bin/hickory-dns" ]]; then
      printf '%s\n' "${stage_dir}/bin/hickory-dns"
      return 0
    fi
  fi
  rm -rf "${stage_dir}"
  mkdir -p "${stage_dir}" || return 1
  if cargo install --locked --version "${version}" --root "${stage_dir}" hickory-dns &&
    [[ -x "${stage_dir}/bin/hickory-dns" ]]; then
    printf '%s\n' "${stage_dir}/bin/hickory-dns"
    return 0
  fi
  return 1
}

config_host() {
  local host
  if [[ -s "${CONFIG_FILE}" ]]; then
    host="$(sed -n 's/^[[:space:]]*listen_addrs_ipv4[[:space:]]*=[[:space:]]*\[[[:space:]]*"\([0-9.]*\)".*/\1/p' "${CONFIG_FILE}" 2>/dev/null | head -n 1)"
  fi
  if [[ -z "${host:-}" || ! "${host}" =~ ^[0-9.]+$ ]]; then
    printf '%s\n' "127.0.0.1"
    return 0
  fi
  printf '%s\n' "${host}"
}

config_port() {
  local port
  if [[ -s "${CONFIG_FILE}" ]]; then
    port="$(sed -n 's/^[[:space:]]*listen_port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "${CONFIG_FILE}" 2>/dev/null | head -n 1)"
  fi
  if [[ -z "${port:-}" || ! "${port}" =~ ^[0-9]+$ || ${#port} -gt 5 ]]; then
    printf '%s\n' "18053"
    return 0
  fi
  port=$((10#${port}))
  if ((port < 1 || port > 65535)); then
    printf '%s\n' "18053"
    return 0
  fi
  printf '%s\n' "${port}"
}

dns_once() {
  local host="$1" port="$2"
  python3 - "${host}" "${port}" >/dev/null 2>&1 <<'PY'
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

wait_for_dns() {
  local host port deadline probe_host
  host="$(config_host)"
  port="$(config_port)"
  probe_host="${host}"
  if [[ "${host}" == "0.0.0.0" ]]; then
    probe_host="127.0.0.1"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if dns_once "${probe_host}" "${port}"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

rollback_and_probe() {
  if [[ ! -x "${PREV_BIN}" ]]; then
    err "rollback failed: no previous binary retained at ${PREV_BIN}"
    return 1
  fi
  install -m 0755 "${PREV_BIN}" "${BIN}.new" || return 1
  mv -f "${BIN}.new" "${BIN}" || return 1
  systemctl restart "${SERVICE}" || return 1
  if wait_for_dns; then
    err "rolled back to the previous Hickory DNS version (healthy again); the update itself failed"
    return 0
  fi
  err "rollback version also failed the DNS probe; check journalctl -u ${SERVICE}"
  return 1
}

BUILD_TMP=" "
cleanup_build() {
  if [[ -n "${BUILD_TMP}" && -d "${BUILD_TMP}" ]]; then
    rm -rf "${BUILD_TMP}"
  fi
}
trap cleanup_build EXIT

requested="${1:-latest}"
if ! command -v python3 >/dev/null 2>&1; then
  apt-get install -y python3 || {
    err "python3 is required for the DNS probe and could not be installed"
    exit 1
  }
fi
if ! command -v jq >/dev/null 2>&1; then
  apt-get install -y jq || {
    err "jq is required to resolve the latest release and could not be installed"
    exit 1
  }
fi
mkdir -p "$(dirname "${VERSION_FILE}")"

if ! target_version="$(resolve_version "${requested}")"; then
  err "could not resolve a valid Hickory DNS release version from: ${requested}"
  exit 1
fi

installed_version=" "
if [[ -s "${VERSION_FILE}" ]]; then
  installed_version="$(tr -d '[:space:]' <"${VERSION_FILE}")"
fi
if [[ -n "${installed_version}" && "${installed_version}" == "${target_version}" ]]; then
  if wait_for_dns; then
    printf 'Hickory DNS %s is already installed and healthy\n' "${target_version}"
    exit 0
  fi
  printf 'Hickory DNS %s is recorded as installed but not answering; rebuilding it in place\n' "${target_version}"
fi

if ! ensure_cargo; then
  err "cargo is unavailable and the Rust toolchain could not be installed; refusing to update"
  exit 1
fi

printf 'Building Hickory DNS %s natively (official source tarball, crates.io fallback)\n' "${target_version}"
if ! staged_bin="$(build_binary "${target_version}")"; then
  err "native build of Hickory DNS ${target_version} failed; the running version is unchanged"
  exit 1
fi
if ! "${staged_bin}" --version >/dev/null 2>&1; then
  err "staged Hickory DNS ${target_version} binary failed its --version probe; the running version is unchanged"
  exit 1
fi
if ! "${staged_bin}" --validate -c "${CONFIG_FILE}" -z "${VAR_DIR}" >/dev/null 2>&1; then
  err "the existing config does not validate against Hickory DNS ${target_version}; the running version is unchanged"
  exit 1
fi

cp -a "${BIN}" "${PREV_BIN}"
install -m 0755 "${staged_bin}" "${BIN}.new"
mv -f "${BIN}.new" "${BIN}"

if ! systemctl restart "${SERVICE}"; then
  err "failed to restart ${SERVICE} on Hickory DNS ${target_version}"
  rollback_and_probe || true
  exit 1
fi
if ! wait_for_dns; then
  err "Hickory DNS ${target_version} did not pass the DNS probe within 120 seconds on $(config_host):$(config_port)"
  rollback_and_probe || true
  exit 1
fi

printf '%s\n' "${target_version}" >"${VERSION_FILE}"
printf '%s\n' "${target_version}" >"${HOME:-/root}/.hickory-dns"
rm -f "${PREV_BIN}"
printf 'Installed Hickory DNS %s\n' "${target_version}"
HICKORY_UPDATER_EOF
  chmod 0755 "$HICKORY_UPDATER"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libssl-dev \
  pkg-config \
  python3 </dev/null
msg_ok "Installed Dependencies"

if ! HICKORY_DNS_VERSION="$(hickory_dns_resolve_version "$HICKORY_DNS_VERSION")"; then
  msg_error "Could not resolve a valid Hickory DNS release version (latest lookup failed or override is malformed)"
  exit 1
fi
if [[ ! "$HICKORY_DNS_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid HICKORY_DNS_VERSION value: $HICKORY_DNS_VERSION (expected latest or an exact X.Y.Z version such as 0.26.4)"
  exit 1
fi

msg_info "Installing Rust Toolchain"
if ! hickory_dns_ensure_cargo; then
  msg_error "Rust toolchain installation failed; refusing to install Hickory DNS"
  exit 1
fi
msg_ok "Installed Rust Toolchain"

msg_info "Building Hickory DNS ${HICKORY_DNS_VERSION} from the official upstream release"
STAGED_BIN=" "
if ! STAGED_BIN="$(hickory_dns_build_binary "$HICKORY_DNS_VERSION")"; then
  msg_error "Native build of Hickory DNS ${HICKORY_DNS_VERSION} failed (official source tarball and crates.io fallback both failed); refusing to install"
  exit 1
fi
BUILD_TMP_DIR="$(dirname "$(dirname "$STAGED_BIN")")"
VERSION_OUTPUT=" "
if ! VERSION_OUTPUT="$("$STAGED_BIN" --version 2>&1)"; then
  msg_error "Built Hickory DNS binary failed its --version execution probe on this host: ${VERSION_OUTPUT}"
  rm -rf "$BUILD_TMP_DIR"
  exit 1
fi
install -m 0755 "$STAGED_BIN" "${HICKORY_BIN}.new"
mv -f "${HICKORY_BIN}.new" "$HICKORY_BIN"
rm -rf "$BUILD_TMP_DIR"
msg_ok "Built Hickory DNS (${VERSION_OUTPUT}) to ${HICKORY_BIN}"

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
  msg_ok "Seeded ${HICKORY_DNS_CONFIG_FILE} (mode 0600) from the builtin template"
fi
chmod 600 "$HICKORY_DNS_CONFIG_FILE"

# Resolve the unprivileged service account on this target (Debian
# has no 'nobody' group, only 'nogroup') and hand it ownership of
# the config and var tree. Without this the root-started binary dies
# looking up group 'nobody'; with User=/Group= below it never starts
# as root at all.
SERVICE_ACCOUNT=" "
SERVICE_ACCOUNT="$(hickory_dns_resolve_service_account)" || {
  msg_error "Could not resolve an unprivileged service account (user nobody / group nogroup) on this system; refusing to run Hickory DNS as root."
  exit 1
}
SERVICE_USER="${SERVICE_ACCOUNT%% *}"
SERVICE_GROUP="${SERVICE_ACCOUNT##* }"
if ! hickory_dns_apply_service_ownership "$SERVICE_USER" "$SERVICE_GROUP"; then
  msg_error "Failed to give ${SERVICE_USER}:${SERVICE_GROUP} ownership of ${HICKORY_DNS_CONFIG_FILE} and ${HICKORY_DNS_VAR_DIR}."
  exit 1
fi
msg_ok "Service will run as ${SERVICE_USER} (${SERVICE_GROUP})"

# Write and reload the unit before validation so a validation failure
# never leaves the pre-fix root unit on disk with flipped ownership.
msg_info "Creating Service"
hickory_dns_write_service_unit "$SERVICE_USER" "$SERVICE_GROUP"
systemctl daemon-reload

msg_info "Validating Hickory DNS configuration"
if ! "$HICKORY_BIN" --validate -c "$HICKORY_DNS_CONFIG_FILE" -z "$HICKORY_DNS_VAR_DIR"; then
  msg_error "Hickory DNS configuration validation failed for ${HICKORY_DNS_CONFIG_FILE}; check the TOML syntax and run hickory-dns --validate -c ${HICKORY_DNS_CONFIG_FILE} -z ${HICKORY_DNS_VAR_DIR}"
  exit 1
fi
msg_ok "Configuration validated"

msg_info "Creating Hickory DNS Updater"
hickory_dns_write_updater
msg_ok "Created Hickory DNS Updater"

systemctl enable -q hickory-dns
systemctl restart hickory-dns
printf '%s\n' "$HICKORY_DNS_VERSION" >"$HICKORY_VERSION_FILE"
printf '%s\n' "$HICKORY_DNS_VERSION" >"${HOME:-/root}/.hickory-dns"
msg_ok "Created Service"

msg_info "Waiting for Hickory DNS probe"
if ! hickory_dns_wait_for_dns; then
  msg_error "Hickory DNS did not pass the UDP DNS probe within 120 seconds on $(hickory_dns_config_host):$(hickory_dns_config_port). Check: journalctl -u hickory-dns"
  exit 1
fi
msg_ok "Hickory DNS probe passed"

BIND_HOST="$(hickory_dns_config_host)"
BIND_PORT="$(hickory_dns_config_port)"
if [[ "$BIND_HOST" == 127.* ]]; then
  msg_info "Note: Hickory DNS binds loopback (${BIND_HOST}:${BIND_PORT}) by default in plain DNS over UDP and TCP (no TLS listener). For LAN clients, set listen_addrs_ipv4/listen_port in ${HICKORY_DNS_CONFIG_FILE}, restrict access with a host firewall on a trusted network, and restart: systemctl restart hickory-dns."
elif [[ "$BIND_HOST" == "0.0.0.0" ]]; then
  msg_info "Warning: Hickory DNS binds all interfaces (${BIND_HOST}:${BIND_PORT}) in plain DNS, which makes it an open resolver if untrusted networks can reach it. Restrict access with a host firewall, customize forwarders/zones in ${HICKORY_DNS_CONFIG_FILE}, and restart: systemctl restart hickory-dns."
else
  msg_info "Warning: Hickory DNS binds ${BIND_HOST}:${BIND_PORT} in plain DNS. Restrict access to trusted networks with a host firewall, customize forwarders/zones in ${HICKORY_DNS_CONFIG_FILE}, and restart: systemctl restart hickory-dns."
fi
msg_info "Note: the seeded config forwards the root zone to 8.8.8.8 over UDP and TCP. Replace the forwarder with your own resolvers (or add authoritative zones and zone files under /opt/hickory-dns/var/hickory-dns) in ${HICKORY_DNS_CONFIG_FILE}, then run: systemctl restart hickory-dns. The config is mode 0600 and preserved across updates, so operator edits are never overwritten."

motd_ssh
customize
cleanup_lxc
