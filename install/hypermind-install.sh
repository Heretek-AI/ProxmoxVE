#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lklynet/hypermind

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Hypermind settings. All values can be preset for unattended installs.
#   HYPERMIND_VERSION   Tap package version (default: 1.0.1, the version
#                       pinned by homebrew-tap pkg/packages.json and its
#                       formula; the per-package tap release ships a
#                       releases-shaped manifest, so tap_pkg_install
#                       "latest" fails closed; use an exact version)
#   HYPERMIND_HOST      Listen address written to the env file as HOST
#                       (default: var_hypermind_host from the ct script,
#                       else 127.0.0.1, the tap formula service bind.
#                       The formula patches the Express listener to
#                       honour HOST; upstream otherwise binds all
#                       interfaces. Set 0.0.0.0 or a LAN address only
#                       behind a TLS reverse proxy: the Node server
#                       serves plain HTTP here.)
#   HYPERMIND_PORT      Listen port (default: var_hypermind_port from the
#                       ct script, else 18137, the tap registry port;
#                       upstream's Docker default is 3000)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the only
#                       arch the standalone pipeline publishes for this
#                       package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package hypermind-latest rolling release)
# Hypermind is a stateless Node.js/Express P2P deployment counter and
# ephemeral chat dashboard: no database, no central server, no account
# system, and no operator-supplied secrets. The tap package carries
# prebuilt sodium-native/udx-native modules for Node 24 and a launcher
# that enforces Node 24.x, so Node 24 is provisioned here with the core
# setup_nodejs helper. The node joins the public Hyperswarm DHT over
# outbound UDP/TCP and needs egress/NAT traversal (upstream's Docker
# notes require host networking for the same reason).
HYPERMIND_VERSION="${HYPERMIND_VERSION:-1.0.1}"
HYPERMIND_HOST="${HYPERMIND_HOST:-${var_hypermind_host:-127.0.0.1}}"
HYPERMIND_PORT="${HYPERMIND_PORT:-${var_hypermind_port:-18137}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services hypermind.env).
HYPERMIND_DIR="/opt/hypermind"
HYPERMIND_ENV_FILE="${HYPERMIND_DIR}/hypermind.env"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
hypermind_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

hypermind_port_valid() {
  local name="$1" port="$2"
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

if ! hypermind_port_valid HYPERMIND_PORT "$HYPERMIND_PORT"; then
  exit 1
fi
if ! hypermind_host_valid "$HYPERMIND_HOST"; then
  msg_error "Invalid HYPERMIND_HOST value: $HYPERMIND_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$HYPERMIND_VERSION" == "latest" || ! "$HYPERMIND_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$HYPERMIND_VERSION" == *".."* ]]; then
  msg_error "Invalid HYPERMIND_VERSION value: $HYPERMIND_VERSION (expected an exact version such as 1.0.1)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
hypermind_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HYPERMIND_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
hypermind_env_host() {
  local host=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    host="$(hypermind_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$HYPERMIND_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

hypermind_env_port() {
  local port=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    port="$(hypermind_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$HYPERMIND_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$HYPERMIND_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
hypermind_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream stats API. Hypermind only starts
# listening after its Hyperswarm node has joined the swarm (usually a
# few seconds), then GET /api/stats answers HTTP 200 with JSON carrying
# the live "count" and "totalUnique" fields (src/web/routes/stats.js).
# The probe requires both the 200 status and those JSON keys.
hypermind_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"count"'* && "$body" == *'"totalUnique"'* ]]
}

hypermind_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(hypermind_probe_host "$(hypermind_env_host)")"
  port="$(hypermind_env_port)"
  probe_url="http://${probe_host}:${port}/api/stats"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if hypermind_health_once "$probe_url"; then
      return 0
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

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Hypermind requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (hypermind-latest / hypermind-<version>, never the
# repository-wide latest), so point the helper at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the hypermind standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/hypermind-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Hypermind from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"1.0.1":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install hypermind "$HYPERMIND_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of hypermind failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=hypermind); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/hypermind/current/bin/hypermind ]]; then
  msg_error "Tap package activated but /opt/hypermind/current/bin/hypermind is missing or not executable."
  exit 1
fi
ln -sf /opt/hypermind/current/bin/hypermind /usr/local/bin/hypermind
msg_ok "Installed Hypermind from the tap ($(hypermind --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone package
# that is relocated to "node" from PATH (bluesky-pds pattern); an
# absolute path that does not exist here means the package was not
# relocated for standalone hosts. Fail closed instead of writing a
# service that cannot start.
hypermind_launcher_node="$(sed -n 's/^HYPERMIND_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/hypermind/current/bin/hypermind)" | head -n 1)"
case "$hypermind_launcher_node" in
/*)
  if [[ ! -x "$hypermind_launcher_node" ]]; then
    msg_error "Hypermind launcher points at nonexistent Node runtime ${hypermind_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$hypermind_launcher_node" ]]; then
    msg_error "Hypermind launcher is missing HYPERMIND_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "Hypermind launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$hypermind_launcher_node" >/dev/null 2>&1; then
    msg_error "Hypermind launcher Node runtime '${hypermind_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset hypermind_launcher_node

msg_info "Seeding Hypermind service environment"
if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
  # Preserve operator edits to bind/port/feature flags across
  # reinstalls; the file holds no secrets, so nothing is regenerated.
  msg_info "Existing ${HYPERMIND_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# Hypermind service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart hypermind\n'
      printf '# No secrets are required: Hypermind is stateless (no database, no\n'
      printf '# central server, no account system). The P2P node identity is\n'
      printf '# generated in memory at every start and counts reset on restart.\n'
      printf '# Upstream default bind is all interfaces on port 3000; loopback\n'
      printf '# and the tap port are set here (the packaging patch makes the\n'
      printf '# Express listener honour HOST).\n'
      printf 'HOST=%s\n' "$HYPERMIND_HOST"
      printf 'PORT=%s\n' "$HYPERMIND_PORT"
      printf 'NODE_ENV=production\n'
      printf '# Optional upstream feature flags and swarm tuning (upstream defaults shown;\n'
      printf '# uncomment one KEY=value per line):\n'
      printf '# ENABLE_CHAT=false\n'
      printf '# ENABLE_MAP=false\n'
      printf '# ENABLE_THEMES=true\n'
      printf '# VISUAL_LIMIT=500\n'
      printf '# MAX_PEERS=50000\n'
      printf '# MAX_CONNECTIONS=15\n'
      printf '# MAX_RELAY_HOPS=5\n'
      printf '# PEER_TIMEOUT=45000\n'
      printf '# HEARTBEAT_INTERVAL=30000\n'
      printf '# CONNECTION_ROTATION_INTERVAL=300000\n'
      printf '# MAX_MESSAGE_SIZE=2048\n'
      printf '# CHAT_RATE_LIMIT=5000\n'
      printf '# TOPIC_NAME=hypermind-lklynet-v1\n'
    } >"$HYPERMIND_ENV_FILE"
  )
  msg_ok "Seeded ${HYPERMIND_ENV_FILE} (mode 0600)"
fi
chmod 600 "$HYPERMIND_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/hypermind.service
[Unit]
Description=Hypermind decentralized P2P deployment counter and chat dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${HYPERMIND_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/hypermind
WorkingDirectory=${HYPERMIND_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q hypermind
systemctl restart hypermind
msg_ok "Created Service"

msg_info "Waiting for Hypermind health probe"
if ! hypermind_wait_for_health; then
  msg_error "Hypermind did not pass the /api/stats probe within 120 seconds on $(hypermind_env_host):$(hypermind_env_port). Check: journalctl -u hypermind"
  exit 1
fi
msg_ok "Hypermind health probe passed"

case "$(hypermind_env_host)" in
127.* | localhost)
  msg_info "Note: Hypermind binds loopback ($(hypermind_env_host):$(hypermind_env_port)) in plain HTTP. For LAN or public use set HOST/PORT in ${HYPERMIND_ENV_FILE}, put a TLS reverse proxy in front (the packaged Express server has no TLS listener configured), and restart: systemctl restart hypermind. Do not expose the plain-HTTP bind raw to the internet."
  ;;
*)
  msg_info "Warning: Hypermind binds $(hypermind_env_host):$(hypermind_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no secrets, database, or account system are needed. Hypermind is a stateless novelty P2P app: the node identity is generated in memory on every start and live/total counts reset on restart. Optional flags (ENABLE_CHAT=true, ENABLE_MAP=true, ENABLE_THEMES, MAX_PEERS, MAX_CONNECTIONS, MAX_RELAY_HOPS, PEER_TIMEOUT, and friends) can be added to ${HYPERMIND_ENV_FILE} and applied with: systemctl restart hypermind. The node joins the public Hyperswarm DHT over outbound UDP/TCP, so allow egress and UDP/NAT traversal; upstream recommends host networking for best connectivity. Licence: MIT; upstream's separate Hypermind-Swarm social fork is not bundled."

motd_ssh
customize
cleanup_lxc
