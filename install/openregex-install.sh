#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SunneV/OpenRegex

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenRegex settings. All values can be preset for unattended installs.
#   OPENREGEX_VERSION       Tap package version (default:
#                           2.3.1.20260823075524-git85f0a80, the version
#                           pinned by the homebrew-tap formula;
#                           "latest" resolves from the tap manifest)
#   OPENREGEX_HOST          Frontend bind written to the env file
#                           (default: var_openregex_host from the ct
#                           script, else 127.0.0.1, the tap formula
#                           service bind. Set 0.0.0.0 or a LAN address
#                           only behind a TLS reverse proxy: the
#                           frontend speaks plain HTTP.)
#   OPENREGEX_PORT          Frontend listen port (default:
#                           var_openregex_port from the ct script,
#                           else 18021, the tap registry port;
#                           upstream's Docker frontend default is 5000)
#   OPENREGEX_BACKEND_PORT  Internal loopback backend port the nginx
#                           frontend proxies /api to (default: 18022;
#                           the launcher always binds the backend to
#                           127.0.0.1, so this port is never exposed)
#   OPENREGEX_REDIS_PORT    Loopback port for the in-container Redis
#                           (default: 6379). Redis binds 127.0.0.1
#                           only and is never published elsewhere.
#   TAP_ARCH                Tap package arch (default: linux-x86_64,
#                           the only arch the standalone pipeline
#                           publishes for this package)
#   TAP_RELEASE_BASE        Tap release base override (default: the
#                           per-package openregex-latest rolling
#                           release, or openregex-<version> when a
#                           version is pinned)
# The tap package is a launcher supervising three components together:
# the nginx frontend (static UI, proxies /api), the FastAPI backend,
# and the Python regex worker (python3.14_re and python3.14_regex).
# That Python-only worker scope is the bundled scope: the other
# twelve upstream regex workers (C/C++, Go, Rust, JVM, JVM8, .NET,
# PHP, Ruby, Perl, POSIX/GNU, Vim, V8), the PostgreSQL/MySQL-backed
# workers, and the optional AI worker are separate upstream container
# images (sunnev/openregex-worker-*) that are NOT bundled here; they
# self-register on the same REDIS_URL when run where they can reach
# this container's loopback Redis, and their engines then appear in
# the UI automatically. Redis is required and runs in this container
# (apt redis-server, loopback only, generated requirepass): the
# backend rate limiter, worker discovery, and job queues all live
# there, and without it the combined service exits and /api/health
# reports degraded. The standalone launcher resolves python3.14 and
# nginx from PATH (the host must provide both): Python 3.14 comes
# from the core setup_uv helper and is symlinked into /usr/local/bin,
# nginx from apt. The packaged wheels are built for CPython 3.14
# (upstream's requires-python floor), so the launcher refuses any
# other minor. The Redis password is generated once (openssl rand
# -hex 32) into the mode-0600 env file and the owner-readable
# redis.conf and is never regenerated over an existing env file.
# The AI assistant endpoint stays disabled (upstream default
# API_AI_ENDPOINT_ENABLE=false; this installer never sets it, and a
# real LLM_API_KEY must never be pasted into the env file: enabling
# AI also requires the external worker-ai image behind an LLM proxy).
OPENREGEX_VERSION="${OPENREGEX_VERSION:-2.3.1.20260823075524-git85f0a80}"
OPENREGEX_HOST="${OPENREGEX_HOST:-${var_openregex_host:-127.0.0.1}}"
OPENREGEX_PORT="${OPENREGEX_PORT:-${var_openregex_port:-18021}}"
OPENREGEX_BACKEND_PORT="${OPENREGEX_BACKEND_PORT:-18022}"
OPENREGEX_REDIS_PORT="${OPENREGEX_REDIS_PORT:-6379}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The standalone
# launcher default var tree is <package>/var/openregex inside the
# version directory, which a tap update would orphan; OPENREGEX_VAR
# in the env file pins this stable path instead (the launcher renders
# its nginx runtime tree under $OPENREGEX_VAR/run/nginx at launch).
OPENREGEX_VAR_DIR="/opt/openregex/var/openregex"
OPENREGEX_ENV_FILE="/opt/openregex/openregex.env"
OPENREGEX_REDIS_CONF="/etc/redis/redis.conf"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside [A-Za-z0-9._-] before rendering its nginx config, so IPv6
# literals (with colons) are refused here too. Anything else (other
# names, paths, whitespace) never reaches the env file.
openregex_host_valid() {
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

openregex_port_valid() {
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

if ! openregex_port_valid OPENREGEX_PORT "$OPENREGEX_PORT"; then
  exit 1
fi
if ! openregex_port_valid OPENREGEX_BACKEND_PORT "$OPENREGEX_BACKEND_PORT"; then
  exit 1
fi
if ! openregex_port_valid OPENREGEX_REDIS_PORT "$OPENREGEX_REDIS_PORT"; then
  exit 1
fi
if ((OPENREGEX_PORT == OPENREGEX_BACKEND_PORT || OPENREGEX_PORT == OPENREGEX_REDIS_PORT || OPENREGEX_BACKEND_PORT == OPENREGEX_REDIS_PORT)); then
  msg_error "OPENREGEX_PORT, OPENREGEX_BACKEND_PORT, and OPENREGEX_REDIS_PORT must all differ (got frontend $OPENREGEX_PORT, backend $OPENREGEX_BACKEND_PORT, redis $OPENREGEX_REDIS_PORT)"
  exit 1
fi
if ! openregex_host_valid "$OPENREGEX_HOST"; then
  msg_error "Invalid OPENREGEX_HOST value: $OPENREGEX_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$OPENREGEX_VERSION" != "latest" ]]; then
  if [[ ! "$OPENREGEX_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$OPENREGEX_VERSION" == *".."* ]]; then
    msg_error "Invalid OPENREGEX_VERSION value: $OPENREGEX_VERSION"
    exit 1
  fi
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below; the
# REDIS_URL password is extracted by openregex_redis_password_from_url
# and never echoed.
openregex_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENREGEX_ENV_FILE" 2>/dev/null | tail -n 1
}

# Extract the generated password from a REDIS_URL of the exact shape
# this installer writes (redis://:<64 hex>@127.0.0.1:<port>/0). Prints
# nothing when the URL does not match that shape.
openregex_redis_password_from_url() {
  local url="$1"
  printf '%s' "$url" | sed -n 's|^redis://:\([0-9a-f]\{64\}\)@127\.0\.0\.1:[0-9]*\/0$|\1|p'
}

openregex_env_port() {
  local port=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    port="$(openregex_env_value OPENREGEX_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OPENREGEX_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OPENREGEX_PORT"
  fi
  printf '%s\n' "$port"
}

openregex_env_host() {
  local host=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    host="$(openregex_env_value OPENREGEX_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OPENREGEX_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
openregex_probe_host() {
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

# Bounded health probe: GET /api/health through the frontend must
# report "healthy" (it returns HTTP 200 with "degraded" while Redis is
# unreachable), and /api/engines must list the bundled Python worker's
# python3.14_re engine (proof the worker registered in Redis).
openregex_wait_for_health() {
  local probe_host port deadline body engines
  probe_host="$(openregex_probe_host "$(openregex_env_host)")"
  port="$(openregex_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    body="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/health" 2>/dev/null || true)"
    case "$body" in
    *'"status": "healthy"'* | *'"status":"healthy"'*)
      engines="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/engines" 2>/dev/null || true)"
      case "$engines" in
      *python3.14_re*) return 0 ;;
      *)
        # Backend and Redis are up but the Python worker has not
        # registered yet; keep probing until it does or we time out.
        ;;
      esac
      ;;
    *)
      # Not healthy yet (still starting, or Redis degraded).
      ;;
    esac
    sleep 3
  done
  return 1
}

# Bounded Redis readiness probe: Redis answers PING with PONG once it
# is serving. The password travels in REDISCLI_AUTH (never on the
# command line, never printed).
openregex_wait_for_redis() {
  local password="$1" deadline pong
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    pong="$(REDISCLI_AUTH="$password" redis-cli -h 127.0.0.1 -p "$OPENREGEX_REDIS_PORT" ping 2>/dev/null || true)"
    if [[ "$pong" == *"PONG"* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Point the packaged Redis at loopback-only with the generated
# requirepass. Existing bind/port/protected-mode/requirepass lines
# are stripped first so reinstalls stay idempotent and exactly one
# of each directive survives. The config is handed to the redis user
# at mode 0600: the service runs as that user, so it can read its own
# password file, and no other local user can.
openregex_configure_redis() {
  local password="$1"
  if [[ ! -s "$OPENREGEX_REDIS_CONF" ]]; then
    msg_error "Redis config not found at ${OPENREGEX_REDIS_CONF}; refusing to guess its layout."
    return 1
  fi
  sed -i \
    -e '/^[[:space:]]*bind[[:space:]]/d' \
    -e '/^[[:space:]]*port[[:space:]]/d' \
    -e '/^[[:space:]]*protected-mode[[:space:]]/d' \
    -e '/^[[:space:]]*requirepass[[:space:]]/d' \
    "$OPENREGEX_REDIS_CONF"
  {
    printf 'bind 127.0.0.1\n'
    printf 'port %s\n' "$OPENREGEX_REDIS_PORT"
    printf 'protected-mode yes\n'
    printf 'requirepass %s\n' "$password"
  } >>"$OPENREGEX_REDIS_CONF"
  chown redis:redis "$OPENREGEX_REDIS_CONF"
  chmod 600 "$OPENREGEX_REDIS_CONF"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl \
  redis-server \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
openregex_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$openregex_python_bin" || ! -x "$openregex_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${openregex_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.14 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$openregex_python_bin" /usr/local/bin/python3.14
unset openregex_python_bin
openregex_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$openregex_python_minor" != "3.14" ]]; then
  msg_error "OpenRegex requires CPython 3.14.x (found: ${openregex_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset openregex_python_minor
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install; the standalone launcher resolves it from PATH."
  exit 1
fi
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null)) and nginx ($(nginx -v 2>&1 | sed 's/.*nginx\///')))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (openregex-latest / openregex-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# openregex standalone artifact is published, tap_pkg_install fails
# closed here with nothing activated.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$OPENREGEX_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/openregex-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/openregex-${OPENREGEX_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing OpenRegex from the homebrew-tap standalone release"
if ! tap_pkg_install openregex "$OPENREGEX_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of openregex failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=openregex); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/openregex/current/bin/openregex ]]; then
  msg_error "Tap package activated but /opt/openregex/current/bin/openregex is missing or not executable."
  exit 1
fi
ln -sf /opt/openregex/current/bin/openregex /usr/local/bin/openregex
msg_ok "Installed OpenRegex from the tap ($(openregex --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating OpenRegex state directory"
mkdir -p "$OPENREGEX_VAR_DIR"
chmod 700 "$OPENREGEX_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding OpenRegex service environment"
if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
  # Never regenerate the Redis password over an existing env file:
  # the running backend/worker and Redis already agree on the
  # password stored there. Recover it from REDIS_URL (without ever
  # printing it) so the in-container Redis can be re-asserted to the
  # same value below.
  openregex_redis_password="$(openregex_redis_password_from_url "$(openregex_env_value REDIS_URL)")"
  if [[ ! "$openregex_redis_password" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Existing ${OPENREGEX_ENV_FILE} has a REDIS_URL that does not match the generated-password shape this installer manages (redis://:<64 hex>@127.0.0.1:<port>/0); refusing to guess or overwrite it. Fix REDIS_URL or remove the env file to re-seed."
    exit 1
  fi
  msg_info "Existing ${OPENREGEX_ENV_FILE} preserved; Redis password not regenerated"
else
  openregex_redis_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf 'OPENREGEX_HOST=%s\n' "$OPENREGEX_HOST"
      printf 'OPENREGEX_PORT=%s\n' "$OPENREGEX_PORT"
      printf 'OPENREGEX_BACKEND_PORT=%s\n' "$OPENREGEX_BACKEND_PORT"
      printf 'OPENREGEX_VAR=%s\n' "$OPENREGEX_VAR_DIR"
      printf 'REDIS_URL=redis://:%s@127.0.0.1:%s/0\n' "$openregex_redis_password" "$OPENREGEX_REDIS_PORT"
    } >"$OPENREGEX_ENV_FILE"
  )
  msg_ok "Generated Redis password into ${OPENREGEX_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OPENREGEX_ENV_FILE"

msg_info "Configuring loopback-only Redis"
openregex_configure_redis "$openregex_redis_password"
systemctl enable -q redis-server
systemctl restart redis-server
if ! openregex_wait_for_redis "$openregex_redis_password"; then
  msg_error "Redis did not answer PING within 60 seconds on 127.0.0.1:${OPENREGEX_REDIS_PORT}. Check: journalctl -u redis-server"
  unset openregex_redis_password
  exit 1
fi
unset openregex_redis_password
msg_ok "Redis is serving on loopback with the generated requirepass"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/openregex.service
[Unit]
Description=OpenRegex regex testing platform (frontend, backend, Python worker)
After=network-online.target redis-server.service
Wants=network-online.target redis-server.service

[Service]
Type=simple
EnvironmentFile=${OPENREGEX_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/openregex
WorkingDirectory=/opt/openregex
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q openregex
systemctl restart openregex
msg_ok "Created Service"

msg_info "Waiting for OpenRegex health probe"
if ! openregex_wait_for_health; then
  msg_error "OpenRegex did not pass the /api/health + /api/engines probe within 120 seconds on $(openregex_env_host):$(openregex_env_port). Check: journalctl -u openregex"
  exit 1
fi
msg_ok "OpenRegex health probe passed (backend healthy, Python worker registered)"

case "$(openregex_env_host)" in
127.* | localhost)
  msg_info "Note: the frontend binds loopback ($(openregex_env_host):$(openregex_env_port)). For LAN use set OPENREGEX_HOST/OPENREGEX_PORT in ${OPENREGEX_ENV_FILE}, put a TLS reverse proxy in front (the frontend has no TLS listener), and restart: systemctl restart openregex."
  ;;
*)
  msg_info "Warning: the frontend binds $(openregex_env_host):$(openregex_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. The backend port stays loopback-only regardless."
  ;;
esac
msg_info "Note: only the Python worker (python3.14_re, python3.14_regex) is bundled. The other twelve upstream regex workers, the PostgreSQL/MySQL-backed workers, and the optional AI worker are external sunnev/openregex-worker-* images that self-register on the same REDIS_URL; run any of them where they can reach the loopback Redis in this container and their engines appear in the UI."
msg_info "Note: the AI assistant endpoint stays disabled (upstream default). Enabling it also requires the external worker-ai image behind an LLM proxy; never put a real LLM_API_KEY in ${OPENREGEX_ENV_FILE}."

motd_ssh
customize
cleanup_lxc
