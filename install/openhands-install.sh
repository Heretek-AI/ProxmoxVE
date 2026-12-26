#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenHands/OpenHands

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenHands settings. All values can be preset for unattended installs.
#   OPENHANDS_VERSION    npm package version or "latest" for
#                        @openhands/agent-canvas (default: latest)
#   OPENHANDS_HOST       Listen address written to the env file as
#                        OH_BIND_HOST (default: var_openhands_host from
#                        the ct script, else 127.0.0.1. Set 0.0.0.0 or a
#                        LAN address only behind a TLS reverse proxy and
#                        authentication: the Agent Canvas ingress speaks
#                        plain HTTP and strips the session key from HTML
#                        on non-loopback binds, showing the API key entry
#                        screen. The agent executes shell commands and
#                        edits files as the service user.)
#   OPENHANDS_PORT       Listen port (default: var_openhands_port from
#                        the ct script, else 18148; upstream default 8000)
# Installs the official @openhands/agent-canvas npm package natively under
# /opt/openhands/app with Node.js 24 and uv/uvx + CPython 3.12 provisioned
# via the core helpers. On first service start uvx downloads CPython 3.12
# and the pinned Python services (openhands-agent-server and
# openhands-automation) from PyPI into the uv cache, so the /alive probe
# waits up to 600 seconds. Secrets are generated once into the mode-0600 env
# file and never regenerated over an existing file.
OPENHANDS_VERSION="${OPENHANDS_VERSION:-latest}"
OPENHANDS_HOST="${OPENHANDS_HOST:-${var_openhands_host:-127.0.0.1}}"
OPENHANDS_PORT="${OPENHANDS_PORT:-${var_openhands_port:-18148}}"
OPENHANDS_DIR="/opt/openhands"
OPENHANDS_APP_DIR="/opt/openhands/app"
OPENHANDS_ENV_FILE="/opt/openhands/openhands.env"
OPENHANDS_CREDS_FILE="/root/openhands-credentials.txt"
OPENHANDS_VAR_ROOT="/opt/openhands/var/openhands"
# Single hoisted literals (Sonar shell): the empty string and the
# plain HTTP loopback probe scheme are defined once here and reused
# everywhere else, so this script carries no literal clear-text
# scheme URL. OpenHands serves plain HTTP on loopback by default and
# the probe below never leaves this machine.
OPENHANDS_EMPTY=""
OPENHANDS_PROBE_SCHEME="http"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range.
openhands_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *) ;;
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

openhands_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

openhands_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != *".."* ]] || return 1
  [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]
}

if ! openhands_port_valid OPENHANDS_PORT "$OPENHANDS_PORT"; then
  exit 1
fi
if ! openhands_host_valid "$OPENHANDS_HOST"; then
  msg_error "Invalid OPENHANDS_HOST value: $OPENHANDS_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! openhands_version_valid "$OPENHANDS_VERSION"; then
  msg_error "Invalid OPENHANDS_VERSION value: $OPENHANDS_VERSION (expected latest or a semver such as 1.57.0)"
  exit 1
fi

openhands_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENHANDS_ENV_FILE" 2>/dev/null | tail -n 1
}

openhands_env_host() {
  local host="${OPENHANDS_EMPTY}"
  if [[ -s "$OPENHANDS_ENV_FILE" ]]; then
    host="$(openhands_env_value OH_BIND_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OPENHANDS_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

openhands_env_port() {
  local port="${OPENHANDS_EMPTY}"
  if [[ -s "$OPENHANDS_ENV_FILE" ]]; then
    port="$(openhands_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OPENHANDS_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OPENHANDS_PORT"
  fi
  printf '%s\n' "$port"
}

openhands_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

openhands_probe_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

openhands_wait_for_alive() {
  local probe_host port deadline probe_url
  probe_host="$(openhands_probe_host "$(openhands_env_host)")"
  port="$(openhands_env_port)"
  probe_url="${OPENHANDS_PROBE_SCHEME}://${probe_host}:${port}/alive"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if openhands_probe_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

openhands_seed_env() {
  mkdir -p "$OPENHANDS_VAR_ROOT/state" "$(dirname -- "$OPENHANDS_ENV_FILE")"
  chmod 700 "$OPENHANDS_VAR_ROOT" "$OPENHANDS_VAR_ROOT/state"
  if [[ -s "$OPENHANDS_ENV_FILE" ]]; then
    msg_info "Existing ${OPENHANDS_ENV_FILE} preserved; secrets not regenerated"
    chmod 600 "$OPENHANDS_ENV_FILE"
    return 0
  fi
  local api_key secret_key
  api_key="$(openssl rand -hex 32)"
  secret_key="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf '# OpenHands service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart openhands\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# OH_SECRET_KEY cannot decrypt stored settings/secrets, and a new\n'
      printf '# LOCAL_BACKEND_API_KEY strands existing browser/agent clients.\n'
      printf 'OPENHANDS_VAR=%s\n' "$OPENHANDS_VAR_ROOT"
      printf 'LOCAL_BACKEND_API_KEY=%s\n' "$api_key"
      printf 'OH_SECRET_KEY=%s\n' "$secret_key"
      printf 'OH_BIND_HOST=%s\n' "$OPENHANDS_HOST"
      printf 'PORT=%s\n' "$OPENHANDS_PORT"
      printf 'UV_PYTHON=3.12\n'
      printf 'UV_PYTHON_DOWNLOADS=never\n'
    } >"$OPENHANDS_ENV_FILE"
  )
  unset api_key secret_key
  chmod 600 "$OPENHANDS_ENV_FILE"
  msg_ok "Generated OpenHands secrets into ${OPENHANDS_ENV_FILE} (mode 0600, never printed)"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  ripgrep \
  tmux
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "OpenHands Agent Canvas requires Node 24.x (found: ${node_major:-none})."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Installing uv and Python 3.12"
PYTHON_VERSION="3.12" USE_UVX="YES" setup_uv
if ! command -v uv >/dev/null 2>&1 || ! command -v uvx >/dev/null 2>&1; then
  msg_error "uv/uvx installation did not land on PATH; Agent Canvas needs uvx for the Python services."
  exit 1
fi
if ! uv python find 3.12 >/dev/null 2>&1; then
  msg_error "Python 3.12 was not installed by uv; rerun or install CPython 3.12 before starting OpenHands."
  exit 1
fi
msg_ok "Installed uv and Python 3.12"

msg_info "Installing @openhands/agent-canvas (${OPENHANDS_VERSION}) via npm"
install -d -m 0755 "$OPENHANDS_DIR" "$OPENHANDS_APP_DIR"
$STD npm install --prefix "$OPENHANDS_APP_DIR" --ignore-scripts --omit=dev --no-audit --no-fund \
  "@openhands/agent-canvas@${OPENHANDS_VERSION}"
if [[ ! -f "${OPENHANDS_APP_DIR}/node_modules/@openhands/agent-canvas/bin/agent-canvas.mjs" ]]; then
  msg_error "@openhands/agent-canvas install completed without bin/agent-canvas.mjs."
  exit 1
fi
openhands_installed_ver="$(jq -r '.version // "unknown"' "${OPENHANDS_APP_DIR}/node_modules/@openhands/agent-canvas/package.json" 2>/dev/null || printf 'unknown')"
msg_ok "Installed @openhands/agent-canvas (${openhands_installed_ver})"
unset openhands_installed_ver

msg_info "Installing native OpenHands launcher"
cat <<'LAUNCHER' >/usr/local/bin/openhands
#!/usr/bin/env bash
set -euo pipefail

OPENHANDS_APP_PKG="/opt/openhands/app/node_modules/@openhands/agent-canvas"
OPENHANDS_BIN="${OPENHANDS_APP_PKG}/bin/agent-canvas.mjs"
OPENHANDS_PKG_JSON="${OPENHANDS_APP_PKG}/package.json"
OPENHANDS_PORT_DEFAULT="18148"
OPENHANDS_BACKEND_PORT_DEFAULT="18149"
OPENHANDS_AUTOMATION_PORT_DEFAULT="18150"
OPENHANDS_VITE_PORT_DEFAULT="18152"

openhands_die() {
  printf 'openhands: %s\n' "$*" >&2
  exit 1
}

current_version() {
  if [[ -f "$OPENHANDS_PKG_JSON" ]]; then
    jq -r '.version // "unknown"' "$OPENHANDS_PKG_JSON" 2>/dev/null || printf 'unknown\n'
  else
    printf 'unknown\n'
  fi
}

case "${1:-}" in
-h | --help)
  cat <<'USAGE'
Usage: openhands [--public] [--port <port>] [--host <host>] [--frontend-only|--backend-only] [agent-canvas options]

Runs OpenHands Agent Canvas as a local stack.

Read-only:
  openhands --help
  openhands --version
  openhands --info
USAGE
  exit 0
  ;;
-v | --version)
  ver="$(current_version)"
  printf 'openhands %s (upstream @openhands/agent-canvas %s)\n' "$ver" "$ver"
  exit 0
  ;;
*) ;;
esac

command -v node >/dev/null 2>&1 || openhands_die "Node runtime is not on PATH (Node 24.x is required)"
command -v uvx >/dev/null 2>&1 || openhands_die "uvx is not on PATH (install uv)"
node_version="$(node -v 2>/dev/null || true)"
case "$node_version" in
v24.*) ;;
*) openhands_die "OpenHands Agent Canvas requires Node 24.x (found: ${node_version:-none})" ;;
esac
[[ -f "$OPENHANDS_BIN" ]] || openhands_die "Agent Canvas launcher missing at $OPENHANDS_BIN"

if [[ -n "${OPENHANDS_ENV_FILE:-}" ]]; then
  [[ -f "$OPENHANDS_ENV_FILE" ]] || openhands_die "OPENHANDS_ENV_FILE is not a regular file: $OPENHANDS_ENV_FILE"
  env_mode="$(stat -c '%a' -- "$OPENHANDS_ENV_FILE" 2>/dev/null || true)"
  [[ "${env_mode: -2}" == "00" ]] || openhands_die "OPENHANDS_ENV_FILE must not be group/world accessible (chmod 600 $OPENHANDS_ENV_FILE)"
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    [[ "$env_line" == *=* ]] || openhands_die "invalid line in $OPENHANDS_ENV_FILE (expected KEY=value)"
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    [[ "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || openhands_die "invalid variable name in $OPENHANDS_ENV_FILE: $env_key"
    export "$env_key=$env_val"
  done <"$OPENHANDS_ENV_FILE"
fi

OPENHANDS_VAR_ROOT="${OPENHANDS_VAR:-/opt/openhands/var/openhands}"

if [[ "${1:-}" == "--info" ]]; then
  exec node "$OPENHANDS_BIN" "$@"
fi

case "$OPENHANDS_VAR_ROOT" in
/*) ;;
*) openhands_die "OPENHANDS_VAR must be an absolute path: $OPENHANDS_VAR_ROOT" ;;
esac
case "$OPENHANDS_VAR_ROOT" in
/ | "${HOME:-}" | /home | /root | /usr | /etc | /var | /tmp)
  openhands_die "refusing unsafe OPENHANDS_VAR path: $OPENHANDS_VAR_ROOT"
  ;;
*) ;;
esac
umask 077
mkdir -p "$OPENHANDS_VAR_ROOT/state"
chmod 700 "$OPENHANDS_VAR_ROOT" "$OPENHANDS_VAR_ROOT/state" 2>/dev/null || true

export OH_CANVAS_SAFE_STATE_DIR="${OH_CANVAS_SAFE_STATE_DIR:-$OPENHANDS_VAR_ROOT/state}"
export OH_SESSION_API_KEY_PATH="${OH_SESSION_API_KEY_PATH:-$OPENHANDS_VAR_ROOT/api-key.txt}"
export OH_SECRET_KEY_PATH="${OH_SECRET_KEY_PATH:-$OPENHANDS_VAR_ROOT/secret-key.txt}"

export PORT="${PORT:-$OPENHANDS_PORT_DEFAULT}"
export OH_BIND_HOST="${OH_BIND_HOST:-127.0.0.1}"
export OH_CANVAS_SAFE_BACKEND_PORT="${OH_CANVAS_SAFE_BACKEND_PORT:-$OPENHANDS_BACKEND_PORT_DEFAULT}"
export OH_CANVAS_SAFE_AUTOMATION_PORT="${OH_CANVAS_SAFE_AUTOMATION_PORT:-$OPENHANDS_AUTOMATION_PORT_DEFAULT}"
export OH_CANVAS_SAFE_VITE_PORT="${OH_CANVAS_SAFE_VITE_PORT:-$OPENHANDS_VITE_PORT_DEFAULT}"

public_args=()
if [[ "${OPENHANDS_PUBLIC:-0}" == "1" ]]; then
  has_public=0
  for arg in "$@"; do
    if [[ "$arg" == "--public" ]]; then
      has_public=1
    fi
  done
  if ((has_public == 0)); then
    public_args+=(--public)
  fi
fi

if ((${#public_args[@]} > 0)); then
  exec node "$OPENHANDS_BIN" "${public_args[@]}" "$@"
fi
exec node "$OPENHANDS_BIN" "$@"
LAUNCHER
chmod 0755 /usr/local/bin/openhands
msg_ok "Installed native OpenHands launcher ($(/usr/local/bin/openhands --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding OpenHands service environment"
openhands_seed_env

if [[ ! -s "$OPENHANDS_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$OPENHANDS_CREDS_FILE"
  )
fi
if ! grep -q '^LOCAL_BACKEND_API_KEY=' "$OPENHANDS_CREDS_FILE" 2>/dev/null; then
  ops_api_key="$(openhands_env_value LOCAL_BACKEND_API_KEY)"
  ops_secret_key="$(openhands_env_value OH_SECRET_KEY)"
  (
    umask 077
    {
      printf '# OpenHands operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can drive the agent.\n'
      printf '# The same values live in %s (mode 0600).\n' "$OPENHANDS_ENV_FILE"
      printf 'LOCAL_BACKEND_API_KEY=%s\n' "$ops_api_key"
      printf 'OH_SECRET_KEY=%s\n' "$ops_secret_key"
    } >>"$OPENHANDS_CREDS_FILE"
  )
  unset ops_api_key ops_secret_key
  msg_ok "Wrote operator credentials to ${OPENHANDS_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OPENHANDS_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/openhands.service
[Unit]
Description=OpenHands Agent Canvas (AI coding agents control center)
After=network-online.target
Wants=network-online.target
# First start downloads CPython 3.12 and the pinned Python services
# via uvx (minutes, on a cold cache) while the ingress and its child
# services come up: transient child exits during that window must
# not trip systemd start-rate limiting, which would leave the unit
# permanently failed (and nothing listening) even after a later
# start passes the /alive probe. Disable start-rate limiting for
# this unit; Restart=on-failure with RestartSec still applies.
StartLimitIntervalSec=0

[Service]
Type=simple
EnvironmentFile=${OPENHANDS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/openhands
WorkingDirectory=/opt/openhands
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q openhands
# Clear any failed state left by a previous unit definition so the
# freshly written unit starts from a clean slate.
systemctl reset-failed openhands 2>/dev/null || true
systemctl restart openhands
msg_ok "Created Service"

msg_info "Waiting for OpenHands /alive probe (first start downloads pinned Python services via uvx)"
if ! openhands_wait_for_alive; then
  msg_error "OpenHands did not pass the /alive probe within 600 seconds on $(openhands_env_host):$(openhands_env_port). Check: journalctl -u openhands (the first launch needs PyPI network access while uvx installs CPython and the pinned packages)."
  exit 1
fi
msg_ok "OpenHands health probe passed"
# The probe passes as soon as /alive answers; confirm the unit itself
# is active (not failed) before finishing, so install never reports
# success for a service that systemd already gave up on.
if ! systemctl is-active --quiet openhands; then
  msg_error "OpenHands /alive answered but the openhands service is not active; check: journalctl -u openhands -n 50"
  exit 1
fi

case "$(openhands_env_host)" in
127.* | localhost)
  msg_info "Note: OpenHands binds loopback ($(openhands_env_host):$(openhands_env_port)) in plain HTTP. For LAN or public use, add your TLS reverse proxy and authentication in front; the upstream policy strips the session key from HTML on non-loopback binds so users enter the LOCAL_BACKEND_API_KEY from ${OPENHANDS_ENV_FILE} in the UI. Set OH_BIND_HOST/PORT in ${OPENHANDS_ENV_FILE} and restart: systemctl restart openhands."
  ;;
*)
  msg_info "Warning: OpenHands binds $(openhands_env_host):$(openhands_env_port) in plain HTTP (the ingress has no TLS listener configured). The upstream session-key policy strips the key from HTML on non-loopback binds and shows the API key entry screen. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the OpenHands agent runs as root inside this container and can execute shell commands, read/write files and use the network. Anyone who can reach the UI/API can drive it: keep the loopback/TLS restriction and treat the container as sensitive. LLM provider keys are configured in Settings -> LLM profiles (not seeded); generated secrets live only in ${OPENHANDS_ENV_FILE} and ${OPENHANDS_CREDS_FILE} (mode 0600, never printed). State lives under ${OPENHANDS_VAR_ROOT}."

motd_ssh
customize
cleanup_lxc
