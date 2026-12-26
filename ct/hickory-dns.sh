#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hickory-dns/hickory-dns

APP="Hickory DNS"
var_tags="${var_tags:-network;dns;resolver}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional IPv4 bind/port overrides, honoured the same way in the ct and
# install scripts: empty keeps the loopback bind 127.0.0.1:18053 (plain
# DNS over UDP and TCP).
export var_hickory_dns_host="${var_hickory_dns_host:-}"
export var_hickory_dns_port="${var_hickory_dns_port:-}"
# Optional pinned upstream release for the native build/update (empty
# keeps the installer's pinned default; "latest" resolves the newest
# official GitHub release tag).
export var_hickory_dns_version="${var_hickory_dns_version:-}"

HICKORY_DNS_VERSION="${HICKORY_DNS_VERSION:-0.26.4}"
header_info "$APP"
variables
# Guarantee the slug matches install/hickory-dns-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Hickory DNS" would
# strip the space to hickorydns and miss the hyphenated slug).
NSAPP="hickory-dns"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config and zone/state directory outside any build
# staging area. The service args match upstream: -c config -z zone dir.
HICKORY_DNS_CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"
HICKORY_DNS_VAR_DIR="/opt/hickory-dns/var/hickory-dns"
HICKORY_DNS_SERVICE_FILE="/etc/systemd/system/hickory-dns.service"
HICKORY_BIN="/usr/local/bin/hickory-dns"
HICKORY_UPDATER="/usr/local/bin/hickory-dns-update"
HICKORY_VERSION_FILE="/opt/hickory-dns/VERSION"

# The unprivileged account the service runs as, resolved from the target
# instead of assumed: Debian ships user 'nobody' in group 'nogroup'
# (there is no 'nobody' group), while other distros use a 'nobody'
# group. Only a group that actually resolves on the target is accepted;
# there is no primary-group fallback, which could silently pick an
# unrelated group sharing the user's GID. Kept in sync with
# install/hickory-dns-install.sh so updates can heal containers
# installed before the unit carried User=/Group=.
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
# ownership, not widened modes.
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

# Heal an existing install: resolve the service account, fix
# ownership, rewrite the unit with User=/Group=, and reload systemd.
# The editable config itself is never touched beyond ownership, so
# operator listeners, forwarders, and zones are preserved verbatim.
# Returns nonzero when the account cannot be resolved or ownership
# cannot be applied.
hickory_dns_heal_service_account() {
  local service_account service_user service_group
  service_account="$(hickory_dns_resolve_service_account)" || return 1
  service_user="${service_account%% *}"
  service_group="${service_account##* }"
  hickory_dns_apply_service_ownership "$service_user" "$service_group" || return 1
  mkdir -p "$(dirname "$HICKORY_DNS_SERVICE_FILE")"
  hickory_dns_write_service_unit "$service_user" "$service_group" || return 1
  systemctl daemon-reload || return 1
  return 0
}

# First listen_addrs_ipv4 entry from the editable config, falling
# back to the loopback bind 127.0.0.1 when unset or malformed.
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

# Probe host for a configured bind: the wildcard bind 0.0.0.0 is
# probed over loopback; explicit loopback and specific LAN binds are
# probed at the configured address.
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$HICKORY_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$HICKORY_DNS_CONFIG_FILE" ]]; then
    msg_error "Hickory DNS config ${HICKORY_DNS_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "$HICKORY_UPDATER" ]]; then
    msg_error "Hickory DNS updater ${HICKORY_UPDATER} not found; reinstall ${APP}."
    exit 1
  fi

  local requested="${var_hickory_dns_version:-latest}"
  if [[ -z "${requested}" ]]; then
    requested="latest"
  fi

  local version="${HICKORY_DNS_VERSION:-0.26.4}"
  if [[ "${requested}" == "latest" ]]; then
    version="latest"
  else
    version="${requested#v}"
  fi

  # Heal installs made before the unit carried User=/Group= before
  # touching the binary: a root-started service makes the binary
  # look up group 'nobody', which does not exist on Debian (it is
  # 'nogroup'), so it crash-loops. Rewriting the unit and ownership
  # here fixes the running service without touching the config
  # contents (operator listeners, forwarders, and zones are
  # preserved). Healing first also means a heal failure aborts
  # before any binary swap, so there is nothing to roll back.
  msg_info "Ensuring the service runs as an unprivileged account"
  if ! hickory_dns_heal_service_account; then
    msg_error "Could not resolve or apply the unprivileged service account (user nobody / group nogroup); refusing to run ${APP} as root. Update aborted before any package change; check journalctl -u hickory-dns"
    exit 1
  fi
  msg_ok "Service account ensured"

  # The updater rebuilds the requested official upstream release
  # off to the side (tagged source tarball over HTTPS, crates.io
  # fallback), proves the staged binary runs and validates the
  # existing config, and only then swaps it in, restarts the
  # service, and gates on the bounded DNS probe. A failed restart
  # or probe restores the previous binary and re-probes it. The
  # operator config is never touched.
  msg_info "Updating ${APP} from the official upstream release"
  if ! $STD "$HICKORY_UPDATER" "$version" </dev/null; then
    msg_error "${APP} update to ${version} failed; the previous version was left running (see above) or restored by the updater rollback. Check journalctl -u hickory-dns"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart hickory-dns; then
    msg_error "Failed to restart ${APP} after the update; check journalctl -u hickory-dns"
    exit 1
  fi
  msg_ok "Restarted Service"

  if hickory_dns_wait_for_dns; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the DNS probe after the update; check journalctl -u hickory-dns"
  exit 1
}

start
build_container
description

BIND_HOST="$(hickory_dns_config_host)"
BIND_PORT="$(hickory_dns_config_port)"
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Hickory DNS server (plain DNS over UDP and TCP on its bind/port inside the container; no TLS listener is configured):${CL}"
printf '%s%s%sDefault endpoint: %s:%s%s\n' "${TAB}" "${GATEWAY}" "${BGN}" "${BIND_HOST}" "${BIND_PORT}" "${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18053 by default (upstream defaults to 0.0.0.0:53). Config: /opt/hickory-dns/etc/hickory-dns/named.toml (mode 0600), seeded once from the builtin template and preserved across updates; it forwards to 8.8.8.8 over UDP and TCP. Edit listeners/forwarders/zones and restart: systemctl restart hickory-dns${CL}"
echo -e "${INFO}${YW} Zone/state files live in /opt/hickory-dns/var/hickory-dns; the service runs with -c /opt/hickory-dns/etc/hickory-dns/named.toml -z /opt/hickory-dns/var/hickory-dns.${CL}"
echo -e "${INFO}${YW} The binary is built natively inside the container from the official upstream release (tagged source tarball, crates.io fallback); upstream publishes no Linux binary assets.${CL}"
echo -e "${INFO}${YW} Updates rebuild the requested upstream release off to the side and roll back to the previous binary if validation, restart, or the DNS probe fails.${CL}"
