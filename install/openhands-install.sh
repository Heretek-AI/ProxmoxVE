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
#   OPENHANDS_VERSION    Tap package version (default: 1.54.0, the
#                        version pinned by homebrew-tap pkg/packages.json
#                        and its formula). Keep the pin in step with the
#                        tap package; see the releases-shaped manifest
#                        note at tap_pkg_install below.
#   OPENHANDS_HOST       Listen address written to the env file as
#                        OH_BIND_HOST (default: var_openhands_host from
#                        the ct script, else 127.0.0.1, the tap formula
#                        service bind. Set 0.0.0.0 or a LAN address only
#                        behind a TLS reverse proxy and authentication:
#                        the Agent Canvas ingress speaks plain HTTP and
#                        the upstream session-key policy strips the key
#                        from HTML on non-loopback binds, showing the
#                        API key entry screen. The agent executes shell
#                        commands and edits files as the service user.)
#   OPENHANDS_PORT       Listen port (default: var_openhands_port from
#                        the ct script, else 18148, the tap assigned
#                        port; upstream ingress default is 8000)
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the
#                        only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package openhands-latest rolling release)
# The tap package is the built Agent Canvas static frontend plus a
# self-locating launcher; it is script-only (no ELF, no Python runtime
# or model bundled). Node.js 24 and uv/uvx are provisioned in this
# container via the core helpers. On first service start the launcher
# runs uvx, which downloads CPython 3.12 and the pinned Python services
# (openhands-agent-server 1.69.0, openhands-automation 1.40.0) from
# PyPI into the uv cache: network access and several minutes are needed
# on a cold cache, so the install and update health probe waits up to
# 600 seconds for /alive to answer HTTP 200. No database is bundled.
# Secrets are generated once into the mode-0600 env file and never
# regenerated over an existing file: a new OH_SECRET_KEY cannot decrypt
# stored settings/secrets and a new LOCAL_BACKEND_API_KEY strands
# existing browser/agent clients. State lives under /opt/openhands/var
# outside the versioned tap keg; LLM provider keys are configured in
# the web UI rather than seeded here.
OPENHANDS_VERSION="${OPENHANDS_VERSION:-1.54.0}"
OPENHANDS_HOST="${OPENHANDS_HOST:-${var_openhands_host:-127.0.0.1}}"
OPENHANDS_PORT="${OPENHANDS_PORT:-${var_openhands_port:-18148}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's private mode-600 env file). It
# holds generated API/encryption secrets, so it is mode 0600.
OPENHANDS_ENV_FILE="/opt/openhands/openhands.env"
OPENHANDS_CREDS_FILE="/root/openhands-credentials.txt"
OPENHANDS_VAR_ROOT="/opt/openhands/var/openhands"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
openhands_host_valid() {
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

openhands_port_valid() {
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

if ! openhands_port_valid OPENHANDS_PORT "$OPENHANDS_PORT"; then
  exit 1
fi
if ! openhands_host_valid "$OPENHANDS_HOST"; then
  msg_error "Invalid OPENHANDS_HOST value: $OPENHANDS_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$OPENHANDS_VERSION" == "latest" || ! "$OPENHANDS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$OPENHANDS_VERSION" == *".."* ]]; then
  msg_error "Invalid OPENHANDS_VERSION value: $OPENHANDS_VERSION (expected an exact version such as 1.54.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
openhands_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENHANDS_ENV_FILE" 2>/dev/null | tail -n 1
}

# OH_BIND_HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
openhands_env_host() {
  local host=""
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
  local port=""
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

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
openhands_probe_host() {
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

# One bounded probe of the agent-server liveness route through ingress.
# Upstream's dev-with-automation launcher registers /alive to the
# agent-server and the Docker entrypoint uses the same unauthenticated
# route. The probe checks HTTP 200 only; on a cold first start uvx may
# still be installing the pinned Python services, so the loop waits.
openhands_probe_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

openhands_wait_for_alive() {
  local probe_host port deadline probe_url
  probe_host="$(openhands_probe_host "$(openhands_env_host)")"
  port="$(openhands_env_port)"
  probe_url="http://${probe_host}:${port}/alive"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if openhands_probe_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Generate the per-service env file once with mode 0600. Existing files
# are preserved verbatim (never regenerate secrets over them).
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

# Refuse a standalone launcher whose baked Node/uvx path was not
# relocated for a Homebrew-less LXC (or no longer exists).
openhands_verify_launcher_tool() {
  local name="$1" value=""
  value="$(sed -n "s/^${name}=\"\(.*\)\"$/\1/p" "$(readlink -f /opt/openhands/current/bin/openhands)" | head -n 1)"
  case "$value" in
  "")
    msg_error "OpenHands launcher is missing ${name}; refusing to enable a dead service."
    return 1
    ;;
  */*)
    if [[ ! -x "$value" ]]; then
      msg_error "OpenHands launcher points at nonexistent runtime ${value}; the standalone package is not relocated for this host. Refusing to enable a dead service."
      return 1
    fi
    ;;
  *)
    if ! command -v "$value" >/dev/null 2>&1; then
      msg_error "OpenHands launcher runtime '${value}' is not on PATH."
      return 1
    fi
    ;;
  esac
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  ripgrep \
  tmux \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "OpenHands Agent Canvas requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged launcher rejects."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Installing uv and Python 3.12"
PYTHON_VERSION="3.12" USE_UVX="YES" setup_uv
if ! command -v uv >/dev/null 2>&1 || ! command -v uvx >/dev/null 2>&1; then
  msg_error "uv/uvx installation did not land on PATH; the Agent Canvas launcher needs uvx for the pinned Python services."
  exit 1
fi
if ! uv python find 3.12 >/dev/null 2>&1; then
  msg_error "Python 3.12 was not installed by uv; rerun or install CPython 3.12 before starting OpenHands."
  exit 1
fi
msg_ok "Installed uv and Python 3.12"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (openhands-latest / openhands-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the openhands standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/openhands-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing OpenHands from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"1.54.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install openhands "$OPENHANDS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of openhands failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=openhands); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/openhands/current/bin/openhands ]]; then
  msg_error "Tap package activated but /opt/openhands/current/bin/openhands is missing or not executable."
  exit 1
fi
ln -sf /opt/openhands/current/bin/openhands /usr/local/bin/openhands
msg_ok "Installed OpenHands from the tap ($(openhands --version 2>/dev/null || printf 'version probe failed'))"

if ! openhands_verify_launcher_tool OPENHANDS_NODE; then
  exit 1
fi
if ! openhands_verify_launcher_tool OPENHANDS_UVX; then
  exit 1
fi

msg_info "Seeding OpenHands service environment"
openhands_seed_env

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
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

[Service]
Type=simple
EnvironmentFile=${OPENHANDS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/openhands
WorkingDirectory=/opt/openhands
# The agent executes shell commands and edits files as the service user.
# Keep the loopback bind and front with a TLS reverse proxy + auth for
# any wider exposure; the service does not terminate TLS.
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q openhands
systemctl restart openhands
msg_ok "Created Service"

msg_info "Waiting for OpenHands /alive probe (first start downloads pinned Python services via uvx)"
if ! openhands_wait_for_alive; then
  msg_error "OpenHands did not pass the /alive probe within 600 seconds on $(openhands_env_host):$(openhands_env_port). Check: journalctl -u openhands (the first launch needs PyPI network access while uvx installs CPython and the pinned packages)."
  exit 1
fi
msg_ok "OpenHands health probe passed"

case "$(openhands_env_host)" in
127.* | localhost)
  msg_info "Note: OpenHands binds loopback ($(openhands_env_host):$(openhands_env_port)) in plain HTTP. For LAN or public use, add your TLS reverse proxy and authentication in front (the packaged ingress has no TLS listener configured); the upstream policy strips the session key from HTML on non-loopback binds so users enter the LOCAL_BACKEND_API_KEY from ${OPENHANDS_ENV_FILE} in the UI. Set OH_BIND_HOST/PORT in ${OPENHANDS_ENV_FILE} and restart: systemctl restart openhands."
  ;;
*)
  msg_info "Warning: OpenHands binds $(openhands_env_host):$(openhands_env_port) in plain HTTP (the packaged ingress has no TLS listener configured). The upstream session-key policy strips the key from HTML on non-loopback binds and shows the API key entry screen. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the OpenHands agent runs as root inside this container and can execute shell commands, read/write files and use the network. Anyone who can reach the UI/API can drive it: keep the loopback/TLS restriction and treat the container as sensitive. LLM provider keys are configured in Settings -> LLM profiles (not seeded); generated secrets live only in ${OPENHANDS_ENV_FILE} and ${OPENHANDS_CREDS_FILE} (mode 0600, never printed). State lives under ${OPENHANDS_VAR_ROOT} outside the versioned tap keg so updates preserve it."

motd_ssh
customize
cleanup_lxc
