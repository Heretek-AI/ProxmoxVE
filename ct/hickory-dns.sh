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
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional IPv4 bind/port overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18053 (plain DNS over UDP and TCP).
export var_hickory_dns_host="${var_hickory_dns_host:-}"
export var_hickory_dns_port="${var_hickory_dns_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/hickory-dns-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Hickory DNS" would
# strip the space to hickorydns and miss the hyphenated slug).
NSAPP="hickory-dns"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned tap keg (mirrors the
# formula etc/hickory-dns/named.toml, but survives 'current' swaps). The
# service args match the formula: -c config -z zone/state directory.
HICKORY_DNS_CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"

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

# The published homebrew-tap hickory-dns 0.26.4 linux-x86_64 binary is a
# native CPU Rust build with no runtime dispatch: it contains unconditional
# AVX-512 instructions (including AVX-512 VBMI/VBMI2/VPOPCNTDQ and GFNI)
# and raises SIGILL during startup on hosts missing them. The tap formula
# builds it on the builder CPU without a baseline target-cpu override, so
# gate install/update on the host advertising the features the published
# build requires and name the missing feature. A baseline tap rebuild can
# drop the requirement together with this gate.
hickory_dns_require_cpu() {
  local cpuinfo="${1:-/proc/cpuinfo}" arch="${2:-$(uname -m)}" feature
  case "$arch" in
  x86_64 | amd64) ;;
  *)
    msg_error "Unsupported CPU architecture '${arch}' for the hickory-dns linux-x86_64 tap binary (requires x86_64 with AVX-512)"
    return 1
    ;;
  esac
  for feature in avx512f avx512bw avx512cd avx512dq avx512vl avx512vbmi avx512vbmi2 avx512vpopcntdq gfni; do
    if ! grep -q -w -- "$feature" "$cpuinfo" 2>/dev/null; then
      msg_error "Host CPU lacks required feature '${feature}' for the published hickory-dns 0.26.4 linux-x86_64 tap binary; refusing to activate it (a baseline tap rebuild would remove this requirement)"
      return 1
    fi
  done
  return 0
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

# Roll the tap package back, relink the binary, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (configuration validation, restart, or probe failure). The optional
# pre-attempt current target guards a same-version update that failed after
# activation: current did not change, so rolling back to the older
# .previous keg would not restore the version active before this attempt.
hickory_dns_rollback_and_probe() {
  local current_before="${1:-}" current_now=""
  if [[ -n "$current_before" ]]; then
    current_now=$(readlink /opt/hickory-dns/current 2>/dev/null || true)
    if [[ "$current_now" == "$current_before" ]]; then
      msg_error "The update attempt did not change the active ${APP} version; nothing to roll back"
      return 0
    fi
  fi
  if tap_pkg_rollback hickory-dns; then
    ln -sf /opt/hickory-dns/current/bin/hickory-dns /usr/local/bin/hickory-dns
    systemctl restart hickory-dns || true
    if hickory_dns_wait_for_dns; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the DNS probe; check journalctl -u hickory-dns"
    fi
  else
    msg_error "Rollback failed; check journalctl -u hickory-dns"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/hickory-dns/current && ! -x /opt/hickory-dns/current/bin/hickory-dns ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$HICKORY_DNS_CONFIG_FILE" ]]; then
    msg_error "Hickory DNS config ${HICKORY_DNS_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (hickory-dns-latest / hickory-dns-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/hickory-dns-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.26.4":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="0.26.4"

  if ! hickory_dns_require_cpu; then
    msg_error "Refusing to update ${APP}: host CPU cannot run the published tap binary; current version left unchanged"
    exit 1
  fi

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/hickory-dns/current 2>/dev/null || true)
  if ! tap_pkg_update hickory-dns "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/hickory-dns/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      hickory_dns_rollback_and_probe "$current_before"
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  if ! /opt/hickory-dns/current/bin/hickory-dns --version >/dev/null 2>&1; then
    msg_error "Updated ${APP} binary failed its --version execution probe on this host; rolling back"
    hickory_dns_rollback_and_probe "$current_before"
    exit 1
  fi
  ln -sf /opt/hickory-dns/current/bin/hickory-dns /usr/local/bin/hickory-dns
  msg_ok "Updated ${APP} package"

  msg_info "Validating configuration against the updated binary"
  if ! /opt/hickory-dns/current/bin/hickory-dns --validate -c "$HICKORY_DNS_CONFIG_FILE" -z /opt/hickory-dns/var/hickory-dns; then
    msg_error "Configuration validation failed on the updated package; rolling back"
    hickory_dns_rollback_and_probe "$current_before"
    exit 1
  fi
  msg_ok "Configuration validated"

  msg_info "Restarting Service"
  if ! systemctl restart hickory-dns; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    hickory_dns_rollback_and_probe "$current_before"
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a broken resolver runtime). Probe the configured bind
  # with a bounded DNS query before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if hickory_dns_wait_for_dns; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the DNS probe on the updated package; rolling back"
  hickory_dns_rollback_and_probe "$current_before"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Hickory DNS server (plain DNS over UDP and TCP on its bind/port inside the container; no DoT/DoH listener is configured):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Default endpoint: 127.0.0.1:18053${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18053 by default (the tap formula service bind; upstream defaults to 0.0.0.0:53). Config: /opt/hickory-dns/etc/hickory-dns/named.toml (mode 0600), seeded once from the packaged sample and preserved across updates; it forwards to 8.8.8.8 over UDP and TCP. Edit listeners/forwarders/zones and restart: systemctl restart hickory-dns${CL}"
echo -e "${INFO}${YW} Zone/state files live in /opt/hickory-dns/var/hickory-dns; the service runs with -c /opt/hickory-dns/etc/hickory-dns/named.toml -z /opt/hickory-dns/var/hickory-dns.${CL}"
echo -e "${INFO}${YW} The binary is built from the pinned upstream v0.26.4 source tarball by Heretek-AI/homebrew-tap (upstream publishes no binary release assets) and installed from the tap standalone package without Linuxbrew.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback hickory-dns && systemctl restart hickory-dns${CL}"
