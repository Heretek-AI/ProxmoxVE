#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/immich-power-tools/immich-power-tools

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Immich Power Tools settings. All values can be preset for unattended
# installs.
#   IMMICH_POWER_TOOLS_VERSION  Tap package version (default: 0.26.0,
#                               the version pinned by homebrew-tap
#                               Formula/immich-power-tools.rb; keep the
#                               pin in step with pkg/packages.json once
#                               the package is registered)
#   IMMICH_POWER_TOOLS_HOST     Listen address written to the env file
#                               as IMMICH_POWER_TOOLS_HOSTNAME (default:
#                               var_immich_power_tools_host from the ct
#                               script, else 127.0.0.1, the tap formula
#                               service bind. The launcher never honors
#                               a bare HOSTNAME because bash auto-sets
#                               it to the machine hostname. Set 0.0.0.0
#                               or a LAN address only behind a TLS
#                               reverse proxy: the Next.js server speaks
#                               plain HTTP.)
#   IMMICH_POWER_TOOLS_PORT     Listen port (default:
#                               var_immich_power_tools_port from the ct
#                               script, else 18058, the tap registry
#                               port; upstream's Docker default is 3000)
#   TAP_ARCH                    Tap package arch (default: linux-x86_64,
#                               the only arch the standalone pipeline
#                               publishes for this package)
#   TAP_RELEASE_BASE            Tap release base override (default: the
#                               per-package immich-power-tools-latest
#                               rolling release)
# The tap package is a self-locating launcher plus the Next.js
# standalone server, .next/static, public/, the SQLite migrations and
# the @libsql/libsql native modules. Immich itself and its PostgreSQL
# database are external and never bundled: IMMICH_URL and the DB_*
# quintuple are seeded as non-empty placeholders so the service boots
# and answers its local /api/health probe, and the operator replaces
# them with the real Immich server and database connection details.
# JWT_SECRET is generated once (openssl rand -base64 32) into the
# mode-0600 per-service env file and never regenerated over an existing
# env file. Power Tools' own SQLite state (settings, API keys,
# workflows) auto-migrates on boot at /opt/immich-power-tools/var/app.db
# in a mode-0700 directory outside the versioned keg; the Immich
# PostgreSQL schema is never migrated by this installer.
IMMICH_POWER_TOOLS_VERSION="${IMMICH_POWER_TOOLS_VERSION:-0.26.0}"
IMMICH_POWER_TOOLS_HOST="${IMMICH_POWER_TOOLS_HOST:-${var_immich_power_tools_host:-127.0.0.1}}"
IMMICH_POWER_TOOLS_PORT="${IMMICH_POWER_TOOLS_PORT:-${var_immich_power_tools_port:-18058}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg. It holds
# the generated JWT secret and the Immich/PostgreSQL credentials, so it
# is mode 0600 (the systemd unit runs as root and reads it as an
# EnvironmentFile).
IMMICH_POWER_TOOLS_ENV_FILE="/opt/immich-power-tools/immich-power-tools.env"
IMMICH_POWER_TOOLS_SAMPLE_FILE="/opt/immich-power-tools/immich-power-tools.env.sample"
IMMICH_POWER_TOOLS_SAMPLE_SOURCE="/opt/immich-power-tools/current/share/immich-power-tools/.env.sample"
IMMICH_POWER_TOOLS_STATE_DIR="/opt/immich-power-tools/var"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
immich_power_tools_host_valid() {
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

immich_power_tools_port_valid() {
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

immich_power_tools_version_valid() {
  local version="$1"
  if [[ "$version" == "latest" || ! "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$version" == *".."* ]]; then
    return 1
  fi
  return 0
}

if ! immich_power_tools_port_valid IMMICH_POWER_TOOLS_PORT "$IMMICH_POWER_TOOLS_PORT"; then
  exit 1
fi
if ! immich_power_tools_host_valid "$IMMICH_POWER_TOOLS_HOST"; then
  msg_error "Invalid IMMICH_POWER_TOOLS_HOST value: $IMMICH_POWER_TOOLS_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! immich_power_tools_version_valid "$IMMICH_POWER_TOOLS_VERSION"; then
  msg_error "Invalid IMMICH_POWER_TOOLS_VERSION value: $IMMICH_POWER_TOOLS_VERSION (expected an exact version such as 0.26.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed bind/port keys below.
immich_power_tools_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$IMMICH_POWER_TOOLS_ENV_FILE" 2>/dev/null | tail -n 1
}

# IMMICH_POWER_TOOLS_HOSTNAME/PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
immich_power_tools_env_host() {
  local host=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    host="$(immich_power_tools_env_value IMMICH_POWER_TOOLS_HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$IMMICH_POWER_TOOLS_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

immich_power_tools_env_port() {
  local port=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    port="$(immich_power_tools_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$IMMICH_POWER_TOOLS_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$IMMICH_POWER_TOOLS_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
immich_power_tools_probe_host() {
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

# One bounded probe of the upstream health route. Upstream v0.26.0
# answers GET /api/health with HTTP 200 and JSON {"status":"healthy"}
# without querying the external Immich database (checked by the tap
# formula test), so this gates process liveness and SQLite boot.
immich_power_tools_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"healthy"'* ]]
}

immich_power_tools_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(immich_power_tools_probe_host "$(immich_power_tools_env_host)")"
  port="$(immich_power_tools_env_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if immich_power_tools_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Copy the pristine upstream variable reference from the tap keg once,
# only when absent, so operator edits are never overwritten.
immich_power_tools_seed_sample() {
  if [[ -e "$IMMICH_POWER_TOOLS_SAMPLE_FILE" ]]; then
    return 0
  fi
  if [[ -s "$IMMICH_POWER_TOOLS_SAMPLE_SOURCE" ]]; then
    install -m 600 "$IMMICH_POWER_TOOLS_SAMPLE_SOURCE" "$IMMICH_POWER_TOOLS_SAMPLE_FILE"
  fi
}

# Create the mode-0600 per-service env file once; never overwrite an
# existing file. A new JWT_SECRET signs every user out, so the generated
# secret is preserved across reinstalls and updates. Values are written
# without ever being printed to the terminal or journal.
immich_power_tools_ensure_env() {
  local jwt_secret="$1"
  mkdir -p "$IMMICH_POWER_TOOLS_STATE_DIR"
  chmod 700 "$IMMICH_POWER_TOOLS_STATE_DIR"
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    chmod 600 "$IMMICH_POWER_TOOLS_ENV_FILE"
    return 0
  fi
  if [[ -z "$jwt_secret" ]]; then
    return 1
  fi
  (
    umask 077
    {
      printf '# Immich Power Tools service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart immich-power-tools\n'
      printf '# External requirements: reachable Immich server (3.0+) and direct access\n'
      printf '# to its PostgreSQL database. Replace the IMMICH_URL and DB_* placeholders\n'
      printf '# below with your real values before first use.\n'
      printf 'IMMICH_URL=http://127.0.0.1:2283\n'
      printf 'IMMICH_API_KEY=\n'
      printf 'DB_USERNAME=replace-with-immich-db-username\n'
      printf 'DB_PASSWORD=replace-with-immich-db-password\n'
      printf 'DB_HOST=replace-with-immich-db-host\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_DATABASE_NAME=immich\n'
      printf '# Generated once; never rotate casually (a new secret signs all users out).\n'
      printf 'JWT_SECRET=%s\n' "$jwt_secret"
      printf 'IMMICH_POWER_TOOLS_HOSTNAME=%s\n' "$IMMICH_POWER_TOOLS_HOST"
      printf 'PORT=%s\n' "$IMMICH_POWER_TOOLS_PORT"
      printf 'IMMICH_POWER_TOOLS_VAR=%s\n' "/opt/immich-power-tools/var"
      printf 'APP_DB_PATH=%s\n' "${IMMICH_POWER_TOOLS_STATE_DIR}/app.db"
      printf 'SECURE_COOKIE=false\n'
      printf 'NODE_ENV=production\n'
      printf 'NEXT_TELEMETRY_DISABLED=1\n'
      printf '# Optional: AI_API_KEY, AI_BASE_URL, AI_MODEL, POWER_TOOLS_ENDPOINT_URL\n'
      printf '# and EXTERNAL_IMMICH_URL; see immich-power-tools.env.sample.\n'
    } >"$IMMICH_POWER_TOOLS_ENV_FILE"
  )
  chmod 600 "$IMMICH_POWER_TOOLS_ENV_FILE"
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 22"
NODE_VERSION="22" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "22" ]]; then
  msg_error "Immich Power Tools requires Node 22.x on PATH (found: ${node_major:-none}); refusing to enable a service the packaged build targets."
  exit 1
fi
msg_ok "Installed Node.js 22 ($(node -v))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (immich-power-tools-latest / immich-power-tools-<version>,
# never the repository-wide latest), so point tap-pkg at the
# per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value. Until the immich-power-tools
# standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/immich-power-tools-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Immich Power Tools from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.26.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json and Formula/immich-power-tools.rb.
if ! tap_pkg_install immich-power-tools "$IMMICH_POWER_TOOLS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of immich-power-tools failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=immich-power-tools; tap PR #252 currently ships the formula without a pkg/packages.json standalone entry or build-standalone.sh relocation); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/immich-power-tools/current/bin/immich-power-tools ]]; then
  msg_error "Tap package activated but /opt/immich-power-tools/current/bin/immich-power-tools is missing or not executable."
  exit 1
fi
ln -sf /opt/immich-power-tools/current/bin/immich-power-tools /usr/local/bin/immich-power-tools
msg_ok "Installed Immich Power Tools from the tap ($(immich-power-tools --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In a relocated standalone
# package that is "node" from PATH (the inbox-zero/cal-com pattern); an
# absolute path that does not exist here means the package was not
# relocated for standalone hosts (tap PR #252 currently adds no
# build-standalone.sh relocation). Fail closed instead of writing a
# service that cannot start.
immich_power_tools_launcher_node="$(sed -n 's/^IMMICH_POWER_TOOLS_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/immich-power-tools/current/bin/immich-power-tools)" | head -n 1)"
case "$immich_power_tools_launcher_node" in
/*)
  if [[ ! -x "$immich_power_tools_launcher_node" ]]; then
    msg_error "Immich Power Tools launcher points at nonexistent Node runtime ${immich_power_tools_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$immich_power_tools_launcher_node" ]]; then
    msg_error "Immich Power Tools launcher is missing IMMICH_POWER_TOOLS_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "Immich Power Tools launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$immich_power_tools_launcher_node" >/dev/null 2>&1; then
    msg_error "Immich Power Tools launcher Node runtime '${immich_power_tools_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset immich_power_tools_launcher_node

msg_info "Seeding Immich Power Tools service environment"
immich_power_tools_seed_sample
if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
  # Never regenerate JWT_SECRET over an existing env file: a new secret
  # signs every user out, and the operator's Immich/PostgreSQL values
  # must persist across reinstalls.
  immich_power_tools_ensure_env ""
  msg_info "Existing ${IMMICH_POWER_TOOLS_ENV_FILE} preserved; secrets not regenerated"
else
  immich_power_tools_jwt_secret="$(openssl rand -base64 32)"
  if ! immich_power_tools_ensure_env "$immich_power_tools_jwt_secret"; then
    msg_error "Failed to write ${IMMICH_POWER_TOOLS_ENV_FILE}."
    exit 1
  fi
  unset immich_power_tools_jwt_secret
  msg_ok "Generated JWT_SECRET into ${IMMICH_POWER_TOOLS_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$IMMICH_POWER_TOOLS_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/immich-power-tools.service
[Unit]
Description=Immich Power Tools (Next.js standalone server)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${IMMICH_POWER_TOOLS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/immich-power-tools
WorkingDirectory=/opt/immich-power-tools
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q immich-power-tools
systemctl restart immich-power-tools
msg_ok "Created Service"

msg_info "Waiting for Immich Power Tools health probe"
if ! immich_power_tools_wait_for_health; then
  msg_error "Immich Power Tools did not pass the /api/health probe within 180 seconds on $(immich_power_tools_env_host):$(immich_power_tools_env_port). Check: journalctl -u immich-power-tools"
  exit 1
fi
msg_ok "Immich Power Tools health probe passed"

case "$(immich_power_tools_env_host)" in
127.* | localhost)
  msg_info "Note: Immich Power Tools binds loopback ($(immich_power_tools_env_host):$(immich_power_tools_env_port)) in plain HTTP. For LAN or public use set IMMICH_POWER_TOOLS_HOSTNAME/PORT in ${IMMICH_POWER_TOOLS_ENV_FILE}, put a TLS reverse proxy in front (the packaged Next.js server has no TLS listener configured), and restart: systemctl restart immich-power-tools."
  ;;
*)
  msg_info "Warning: Immich Power Tools binds $(immich_power_tools_env_host):$(immich_power_tools_env_port) in plain HTTP (the packaged Next.js server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: IMMICH_URL and the DB_* values were seeded as non-empty placeholders so the service boots and answers its local /api/health probe. Replace them in ${IMMICH_POWER_TOOLS_ENV_FILE} with your real Immich server URL and Immich PostgreSQL connection details (DB_HOST must be directly reachable from this container), set IMMICH_API_KEY/optional AI_* keys as needed, and restart: systemctl restart immich-power-tools. The upstream variable reference is at ${IMMICH_POWER_TOOLS_SAMPLE_FILE}."
msg_info "Note: Immich Power Tools requires Immich 3.0 or newer (upstream v0.22.0+). Power Tools' own SQLite state lives at ${IMMICH_POWER_TOOLS_STATE_DIR}/app.db (mode 0700 directory, auto-migrated on boot, stores saved API keys unencrypted); back it up with the env file and your Immich database. The Immich PostgreSQL schema is never migrated here."
msg_info "Note: Updates pin the exact tap version ${IMMICH_POWER_TOOLS_VERSION} (the per-package immich-power-tools-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; bump the pin with homebrew-tap pkg/packages.json). The env file and SQLite state live outside the versioned keg and are preserved across updates."

motd_ssh
customize
cleanup_lxc
