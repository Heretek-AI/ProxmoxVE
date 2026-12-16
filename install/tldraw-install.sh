#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tldraw/tldraw

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# tldraw settings. All values can be preset for unattended installs.
#   TLDRAW_VERSION  Tap package version (default: 5.7.0, the version
#                   pinned by homebrew-tap pkg/packages.json and its
#                   formula; "latest" is rejected because the
#                   per-package tldraw-latest release ships a
#                   releases-shaped manifest that latest resolution
#                   cannot resolve, so installs stay on the exact pin)
#   TLDRAW_HOST     Listen address written to the env file (default:
#                   var_tldraw_host from the ct script, else
#                   127.0.0.1, the tap formula service bind. Set
#                   0.0.0.0 or a LAN address only behind an
#                   authenticating TLS reverse proxy: the Node server
#                   speaks plain HTTP and has no authentication.)
#   TLDRAW_PORT     Listen port (default: var_tldraw_port from the ct
#                   script, else 18113, the tap registry port;
#                   upstream's example hardcodes 5858)
#   TAP_ARCH        Tap package arch (default: linux-x86_64, the only
#                   arch the standalone pipeline publishes for this
#                   package)
#   TAP_RELEASE_BASE Tap release base override (default: the
#                   per-package tldraw-latest rolling release)
# The tap package is the upstream tldraw/tldraw v5.7.0 template
# templates/simple-server-example built for Node 24: one self-locating
# launcher runs the built Vite client and the Fastify/WebSocket sync
# server (SQLite rooms through Node's built-in node:sqlite, filesystem
# asset uploads, bookmark unfurl) from one process. There is no
# database server to provision and no generated secret; the env file
# holds only bind/state configuration and is preserved across
# reinstalls and updates. The standalone relocation rewrites the baked
# node@24 path to node resolved from PATH, so Node 24 is provisioned
# below. State lives outside the versioned tap keg at
# /opt/tldraw/var/tldraw (rooms/ and assets/, mode 0700) so tap updates
# never orphan it. The upstream example has no authentication and
# hardcodes one shared room (test-room); the tldraw SDK is under the
# non-SPDX tldraw license (production use requires a purchased key).
readonly TLDRAW_DEFAULT_HOST="127.0.0.1"
readonly TLDRAW_DEFAULT_PORT="18113"
TLDRAW_VERSION="${TLDRAW_VERSION:-5.7.0}"
TLDRAW_HOST="${TLDRAW_HOST:-${var_tldraw_host:-$TLDRAW_DEFAULT_HOST}}"
TLDRAW_PORT="${TLDRAW_PORT:-${var_tldraw_port:-$TLDRAW_DEFAULT_PORT}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services tldraw.env); it
# holds only bind/state configuration, never secrets, and is mode 0600.
TLDRAW_ENV_FILE="/opt/tldraw/tldraw.env"
TLDRAW_VAR_DIR="/opt/tldraw/var/tldraw"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
tldraw_host_valid() {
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

tldraw_port_valid() {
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

if ! tldraw_port_valid TLDRAW_PORT "$TLDRAW_PORT"; then
  exit 1
fi
if ! tldraw_host_valid "$TLDRAW_HOST"; then
  msg_error "Invalid TLDRAW_HOST value: $TLDRAW_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$TLDRAW_VERSION" == "latest" || ! "$TLDRAW_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$TLDRAW_VERSION" == *".."* ]]; then
  msg_error "Invalid TLDRAW_VERSION value: $TLDRAW_VERSION (expected an exact version such as 5.7.0)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
tldraw_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$TLDRAW_ENV_FILE" 2>/dev/null | tail -n 1
}

# TLDRAW_HOST/TLDRAW_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
tldraw_env_host() {
  local host=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    host="$(tldraw_env_value TLDRAW_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$TLDRAW_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

tldraw_env_port() {
  local port=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    port="$(tldraw_env_value TLDRAW_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$TLDRAW_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$TLDRAW_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
tldraw_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the server root. The bundled client index.html
# contains the root mount element, so HTTP 200 with that marker is a
# liveness check for both the Fastify server and the static build.
tldraw_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'id="root"'* ]]
}

tldraw_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(tldraw_probe_host "$(tldraw_env_host)")"
  port="$(tldraw_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if tldraw_health_once "$probe_url"; then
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
  msg_error "tldraw requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged launcher targets."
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
# releases (tldraw-latest / tldraw-<version>, both with --latest=false),
# so point tap-pkg at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the tldraw
# standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/tldraw-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing tldraw from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest (schema_version 1, package, latest, releases map), so
# resolving "latest" finds no entry and fails closed. Keep the pin in
# step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install tldraw "$TLDRAW_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of tldraw failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=tldraw); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/tldraw/current/bin/tldraw ]]; then
  msg_error "Tap package activated but /opt/tldraw/current/bin/tldraw is missing or not executable."
  exit 1
fi
ln -sf /opt/tldraw/current/bin/tldraw /usr/local/bin/tldraw
msg_ok "Installed tldraw from the tap ($(tldraw --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating tldraw state directory"
mkdir -p "$TLDRAW_VAR_DIR/rooms" "$TLDRAW_VAR_DIR/assets"
chmod 700 "$TLDRAW_VAR_DIR" "$TLDRAW_VAR_DIR/rooms" "$TLDRAW_VAR_DIR/assets"
msg_ok "Created state directory"

msg_info "Seeding tldraw service environment"
if [[ -s "$TLDRAW_ENV_FILE" ]]; then
  # Preserve operator edits to bind/port/state across reinstalls; the
  # file holds no secrets, so there is nothing to regenerate.
  msg_info "Existing ${TLDRAW_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# tldraw service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart tldraw\n'
      printf 'TLDRAW_HOST=%s\n' "$TLDRAW_HOST"
      printf 'TLDRAW_PORT=%s\n' "$TLDRAW_PORT"
      printf 'TLDRAW_VAR=%s\n' "$TLDRAW_VAR_DIR"
      printf 'TLDRAW_ROOMS_DIR=%s\n' "$TLDRAW_VAR_DIR/rooms"
      printf 'TLDRAW_ASSETS_DIR=%s\n' "$TLDRAW_VAR_DIR/assets"
    } >"$TLDRAW_ENV_FILE"
  )
  msg_ok "Seeded ${TLDRAW_ENV_FILE} (mode 0600)"
fi
chmod 600 "$TLDRAW_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/tldraw.service
[Unit]
Description=tldraw self-hosted whiteboard (upstream simple-server-example)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${TLDRAW_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/tldraw
WorkingDirectory=/opt/tldraw
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q tldraw
systemctl restart tldraw
msg_ok "Created Service"

msg_info "Waiting for tldraw health probe"
if ! tldraw_wait_for_health; then
  msg_error "tldraw did not pass the GET / probe within 120 seconds on $(tldraw_env_host):$(tldraw_env_port). Check: journalctl -u tldraw"
  exit 1
fi
msg_ok "tldraw health probe passed"

case "$(tldraw_env_host)" in
127.* | localhost)
  msg_info "Note: tldraw binds loopback ($(tldraw_env_host):$(tldraw_env_port)) in plain HTTP. For LAN or public use set TLDRAW_HOST/TLDRAW_PORT in ${TLDRAW_ENV_FILE}, put an authenticating TLS reverse proxy in front (the packaged Node server has no TLS listener configured), and restart: systemctl restart tldraw. The upstream example has no account system; do not expose the plain-HTTP bind raw to the internet."
  ;;
*)
  msg_info "Warning: tldraw binds $(tldraw_env_host):$(tldraw_env_port) in plain HTTP with no authentication or TLS listener configured. Do not expose it raw to the internet; front it with an authenticating TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the upstream example server has no account system or authentication and hardcodes one shared room id (test-room); anyone who can reach the port can edit the board and upload files. The /unfurl endpoint fetches user-supplied URLs server-side (SSRF surface); rate limiting and input validation are minimal. State lives at ${TLDRAW_VAR_DIR} (rooms/ SQLite databases and assets/ uploads); back up that directory as a unit."
msg_info "Note: Licence: the template is MIT, but the bundled client uses the tldraw SDK under the non-SPDX tldraw license (development use is free; production use requires a purchased licence key and the SDK enforcement stays enabled). Review upstream LICENSE.md before production or commercial use."
msg_info "Note: Updates via /usr/bin/update run tap_pkg_update with the exact pinned version ${TLDRAW_VERSION} (the per-package tldraw-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; keep the pin in step with homebrew-tap pkg/packages.json), restart, and gate on the bounded GET / probe, rolling back on failure."

motd_ssh
customize
cleanup_lxc
