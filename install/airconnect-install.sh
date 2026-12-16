#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/philippe44/AirConnect

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# AirConnect settings. All values can be preset for unattended installs.
#   AIRCONNECT_VERSION       Tap package version (default: 1.12.7, the
#                            version pinned by homebrew-tap
#                            pkg/packages.json and its formula)
#   AIRCONNECT_BIND          Optional upstream -b interface name (up to 15
#                            chars) or IPv4 address other than 0.0.0.0
#                            (default: var_airconnect_bind, else empty so
#                            AirConnect selects an interface automatically)
#   AIRCONNECT_UPNP_PORT     Optional UPnP discovery port passed to
#                            airupnp as -b <bind>:<port>; must be above
#                            upstream's 49152 default and requires
#                            AIRCONNECT_BIND (default:
#                            var_airconnect_upnp_port, else upstream
#                            default 49152)
#   TAP_ARCH                 Tap package arch (default: linux-x86_64, the
#                            only arch the standalone pipeline publishes
#                            for this package)
#   TAP_RELEASE_BASE         Tap release base override (default: the
#                            per-package airconnect-latest rolling release)
# AirConnect is a LAN discovery daemon, not a web application: it has
# no web UI, fixed management HTTP port, database or credentials (it does
# start a per-stream audio HTTP server on a dynamic port in the streaming
# range). Tap port 18108 is reserved
# in the tap registry only and nothing binds it; the installer therefore
# writes two supervised systemd units (airupnp and aircast) and gates
# install/update on a bounded process probe for both daemons rather than
# a fake HTTP check. Discovery uses mDNS (UDP 5353), the UPnP socket at
# or above UDP 49152 and a dynamic RTSP/HTTP/RTP range per player; the
# container must sit directly on the media LAN with multicast intact.
# The editable XML configs live outside the versioned tap keg under
# /opt/airconnect, are seeded once from the packaged pristine samples
# (mode 0600, no credentials stored) and are preserved across updates.
AIRCONNECT_VERSION="${AIRCONNECT_VERSION:-1.12.7}"
AIRCONNECT_BIND="${AIRCONNECT_BIND:-${var_airconnect_bind:-}}"
AIRCONNECT_UPNP_PORT="${AIRCONNECT_UPNP_PORT:-${var_airconnect_upnp_port:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
AIRCONNECT_CONFIG_DIR="/opt/airconnect"
AIRCONNECT_AIRUPNP_CONFIG="${AIRCONNECT_CONFIG_DIR}/airupnp.xml"
AIRCONNECT_AIRCAST_CONFIG="${AIRCONNECT_CONFIG_DIR}/aircast.xml"
AIRCONNECT_SAMPLE_DIR="/opt/airconnect/current/share/airconnect"

# Bind value for upstream -b: empty auto-selects; otherwise accept a
# dotted-quad IPv4 address (not 0.0.0.0; upstream rejects the wildcard)
# or a Linux interface name (letters/digits/._-, up to IFNAMSIZ-1 = 15,
# and containing at least one letter so dotted malformed addresses never
# pass as interface names).
airconnect_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  if [[ -z "$bind" ]]; then
    return 0
  fi
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    [[ "$bind" != "0.0.0.0" ]] && return 0
    return 1
  fi
  [[ "$bind" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] && [[ "$bind" =~ [A-Za-z] ]]
}

airconnect_port_valid() {
  local name="$1" port="$2"
  if [[ -z "$port" ]]; then
    return 0
  fi
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! airconnect_bind_valid "$AIRCONNECT_BIND"; then
  msg_error "Invalid AIRCONNECT_BIND value: $AIRCONNECT_BIND (expected an interface name of 1-15 characters or an IPv4 address other than 0.0.0.0; leave empty for automatic selection)"
  exit 1
fi
if ! airconnect_port_valid AIRCONNECT_UPNP_PORT "$AIRCONNECT_UPNP_PORT"; then
  exit 1
fi
if [[ -n "$AIRCONNECT_UPNP_PORT" ]]; then
  if [[ -z "$AIRCONNECT_BIND" ]]; then
    msg_error "AIRCONNECT_UPNP_PORT requires AIRCONNECT_BIND (upstream takes the UPnP port as -b <interface|ip>:<port>)"
    exit 1
  fi
  if ((AIRCONNECT_UPNP_PORT <= 49152)); then
    msg_error "AIRCONNECT_UPNP_PORT must be above upstream's default 49152: $AIRCONNECT_UPNP_PORT"
    exit 1
  fi
fi
if [[ ! "$AIRCONNECT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$AIRCONNECT_VERSION" == *".."* ]]; then
  msg_error "Invalid AIRCONNECT_VERSION value: $AIRCONNECT_VERSION (expected an exact version such as 1.12.7)"
  exit 1
fi

# Build the validated upstream arguments once; every value passed here
# has already matched the strict bind/port allowlists above.
AIRCONNECT_AIRUPNP_EXEC_ARGS="-l 1000:2000 -k -Z -x ${AIRCONNECT_AIRUPNP_CONFIG}"
AIRCONNECT_AIRCAST_EXEC_ARGS="-k -Z -x ${AIRCONNECT_AIRCAST_CONFIG}"
if [[ -n "$AIRCONNECT_BIND" ]]; then
  AIRCONNECT_AIRCAST_EXEC_ARGS="-b ${AIRCONNECT_BIND} ${AIRCONNECT_AIRCAST_EXEC_ARGS}"
  if [[ -n "$AIRCONNECT_UPNP_PORT" ]]; then
    AIRCONNECT_AIRUPNP_EXEC_ARGS="-b ${AIRCONNECT_BIND}:${AIRCONNECT_UPNP_PORT} ${AIRCONNECT_AIRUPNP_EXEC_ARGS}"
  else
    AIRCONNECT_AIRUPNP_EXEC_ARGS="-b ${AIRCONNECT_BIND} ${AIRCONNECT_AIRUPNP_EXEC_ARGS}"
  fi
fi

# Seed one editable XML config from the packaged sample only when the
# destination is missing or empty. An existing config is preserved
# untouched (content and mode) so operator player names, enabled flags
# and latency/codec tuning survive reinstall and update. New files are
# created owner-only (0600) conservatively; no credentials are stored.
airconnect_seed_config() {
  local sample="$1" dest="$2"
  if [[ -s "$dest" ]]; then
    msg_info "Existing ${dest} preserved; not overwritten"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged sample config ${sample} is missing; cannot seed ${dest}"
    return 1
  fi
  mkdir -p "$(dirname -- "$dest")"
  (
    umask 077
    cp -- "$sample" "$dest"
  )
  chmod 600 "$dest"
  msg_ok "Seeded ${dest} from ${sample}"
}

# Return the MainPID of a bridge unit only when the unit is active and
# the process command line still names the expected upstream binary.
airconnect_service_pid() {
  local unit="$1" match="$2" pid=""
  systemctl is-active --quiet "$unit" 2>/dev/null || return 1
  pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
  case "$pid" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit PID passes through; the range check below applies.
    ;;
  esac
  ((pid > 0)) || return 1
  [[ -r "/proc/${pid}/cmdline" ]] || return 1
  grep -aq "$match" "/proc/${pid}/cmdline" || return 1
  printf '%s\n' "$pid"
}

# Bounded process probe: both airupnp and aircast units must be active
# with the expected upstream binary on their command line and a stable
# MainPID across two polls, or the deadline expires. AirConnect is a LAN
# multicast daemon with no web UI or fixed management HTTP listener (reserved tap port =
# 18108 binds nothing), so there is no management HTTP endpoint to probe.
airconnect_wait_for_running() {
  local deadline upnp_pid cast_pid seen_upnp="" seen_cast=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    upnp_pid="$(airconnect_service_pid airupnp airupnp || true)"
    cast_pid="$(airconnect_service_pid aircast aircast || true)"
    if [[ -n "$upnp_pid" && -n "$cast_pid" ]]; then
      if [[ "$upnp_pid" == "$seen_upnp" && "$cast_pid" == "$seen_cast" ]]; then
        return 0
      fi
      seen_upnp="$upnp_pid"
      seen_cast="$cast_pid"
    else
      seen_upnp=""
      seen_cast=""
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (airconnect-latest / airconnect-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/airconnect-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing AirConnect from the homebrew-tap standalone release"
if ! tap_pkg_install airconnect "$AIRCONNECT_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of airconnect failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=airconnect); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/airconnect/current/bin/airupnp || ! -x /opt/airconnect/current/bin/aircast ]]; then
  msg_error "Tap package activated but /opt/airconnect/current/bin/airupnp or aircast is missing or not executable."
  exit 1
fi
if [[ ! -s "${AIRCONNECT_SAMPLE_DIR}/airupnp.xml" || ! -s "${AIRCONNECT_SAMPLE_DIR}/aircast.xml" ]]; then
  msg_error "Tap package activated but the packaged sample configs under ${AIRCONNECT_SAMPLE_DIR} are missing; refusing to guess the config layout."
  exit 1
fi
ln -sf /opt/airconnect/current/bin/airupnp /usr/local/bin/airupnp
ln -sf /opt/airconnect/current/bin/aircast /usr/local/bin/aircast
msg_ok "Installed AirConnect from the tap ($(airupnp --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding AirConnect configuration"
if ! airconnect_seed_config "${AIRCONNECT_SAMPLE_DIR}/airupnp.xml" "$AIRCONNECT_AIRUPNP_CONFIG"; then
  exit 1
fi
if ! airconnect_seed_config "${AIRCONNECT_SAMPLE_DIR}/aircast.xml" "$AIRCONNECT_AIRCAST_CONFIG"; then
  exit 1
fi

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/airupnp.service
[Unit]
Description=AirConnect AirUPnP bridge (AirPlay to UPnP/Sonos players)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/airupnp ${AIRCONNECT_AIRUPNP_EXEC_ARGS}
WorkingDirectory=${AIRCONNECT_CONFIG_DIR}
Restart=on-failure
RestartSec=30
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/aircast.service
[Unit]
Description=AirConnect AirCast bridge (AirPlay to Chromecast players)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/aircast ${AIRCONNECT_AIRCAST_EXEC_ARGS}
WorkingDirectory=${AIRCONNECT_CONFIG_DIR}
Restart=on-failure
RestartSec=30
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q airupnp aircast
systemctl restart airupnp aircast
msg_ok "Created Services"

msg_info "Waiting for AirConnect process probe"
if ! airconnect_wait_for_running; then
  msg_error "AirConnect did not pass the process probe within 120 seconds (both airupnp and aircast active with a stable MainPID). AirConnect binds no fixed/management HTTP port (reserved tap port 18108 only), so there is no management HTTP probe; check journalctl -u airupnp -u aircast (several host loader libraries or an unreadable XML config can make the binaries exit at startup)."
  exit 1
fi
msg_ok "AirConnect process probe passed"
msg_info "Note: AirConnect has no web UI and no fixed management HTTP port (tap port 18108 is reserved only; per-stream audio HTTP ports are allocated dynamically with the RTP/RTSP range). Edit /opt/airconnect/airupnp.xml and /opt/airconnect/aircast.xml, then restart with: systemctl restart airupnp aircast. The container must stay on the same LAN segment as the players and AirPlay clients (mDNS UDP 5353 and UPnP/dynamic RTP ports; multicast or NAT in between hides players)."

motd_ssh
customize
cleanup_lxc
