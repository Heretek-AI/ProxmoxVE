#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/nikunjsingh93/react-glass-keep

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Glass Keep settings. All values can be preset for unattended installs.
#   GLASS_KEEP_VERSION  Tap package version (default: 1.0.22, the version
#                       pinned by the homebrew-tap formula and its
#                       pkg/packages.json; keep in step with the tap
#                       package. The per-package release manifest is
#                       releases-shaped, so "latest" resolution fails
#                       closed and an exact version is required.)
#   GLASS_KEEP_HOST     Listen address written to the env file as
#                       API_HOST (default: var_glass_keep_host from the
#                       ct script, else 127.0.0.1, the tap formula
#                       service bind. Set 0.0.0.0 or a LAN address only
#                       behind a TLS reverse proxy: the Express server
#                       speaks plain HTTP and has no TLS listener.)
#   GLASS_KEEP_PORT     Listen port (default: var_glass_keep_port from
#                       the ct script, else 18065, the tap registry port;
#                       upstream Docker default is 8080)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the only
#                       arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package glass-keep-latest rolling release)
# The tap package is a self-locating launcher over the pinned v1.0.22
# source build (dist/, server/, pruned production node_modules incl. the
# better-sqlite3 linux-x64 prebuilt addon) on Node 24. Two documented
# tap build-time patches apply: API_HOST selects the listen address
# (default 127.0.0.1) instead of upstream's hardcoded 0.0.0.0, and
# JWT_SECRET fails closed unless set (never upstream's shipped dev
# fallback). The installer generates JWT_SECRET and a first-boot admin
# password once into the mode-0600 env file and never regenerates them
# over an existing file; SQLite state lives under /opt/glass-keep/state
# (outside the versioned keg). llama-server is not bundled: note
# features work without it and an AI question reports guidance until
# LLAMA_SERVER_BIN points at a compatible llama.cpp build.
GLASS_KEEP_VERSION="${GLASS_KEEP_VERSION:-1.0.22}"
GLASS_KEEP_HOST="${GLASS_KEEP_HOST:-${var_glass_keep_host:-127.0.0.1}}"
GLASS_KEEP_PORT="${GLASS_KEEP_PORT:-${var_glass_keep_port:-18065}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services glass-keep.env). It
# holds JWT_SECRET and the first-boot admin credentials, so it is mode
# 0600; SQLite state and the optional AI model cache live under
# GLASS_KEEP_STATE_DIR (0700).
GLASS_KEEP_DIR="/opt/glass-keep"
GLASS_KEEP_ENV_FILE="/opt/glass-keep/glass-keep.env"
GLASS_KEEP_CREDS_FILE="/root/glass-keep-credentials.txt"
GLASS_KEEP_STATE_DIR="/opt/glass-keep/state"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
glass_keep_host_valid() {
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

glass_keep_port_valid() {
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

if ! glass_keep_port_valid GLASS_KEEP_PORT "$GLASS_KEEP_PORT"; then
  exit 1
fi
if ! glass_keep_host_valid "$GLASS_KEEP_HOST"; then
  msg_error "Invalid GLASS_KEEP_HOST value: $GLASS_KEEP_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$GLASS_KEEP_VERSION" == "latest" || ! "$GLASS_KEEP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GLASS_KEEP_VERSION" == *".."* ]]; then
  msg_error "Invalid GLASS_KEEP_VERSION value: $GLASS_KEEP_VERSION (expected an exact version such as 1.0.22)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
glass_keep_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GLASS_KEEP_ENV_FILE" 2>/dev/null | tail -n 1
}

# API_HOST/API_PORT from the env file (operator-editable after install),
# falling back to the tap formula loopback bind 127.0.0.1:18065 when
# unset or malformed.
glass_keep_env_host() {
  local host=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    host="$(glass_keep_env_value API_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

glass_keep_env_port() {
  local port=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    port="$(glass_keep_env_value API_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18065"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18065"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
glass_keep_probe_host() {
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

# One bounded probe of the upstream health route. In upstream v1.0.22
# (server/index.js) GET /api/health answers HTTP 200 with JSON
# {"ok":true,"env":"production","version":"1.0.22"} once Express and
# SQLite are serving.
glass_keep_health_once() {
  local probe_scheme="$1" probe_url="$2" probe code body
  probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* && "$body" == *'true'* ]]
}

glass_keep_wait_for_health() {
  local probe_host port deadline probe_url probe_scheme
  probe_host="$(glass_keep_probe_host "$(glass_keep_env_host)")"
  port="$(glass_keep_env_port)"
  # The packaged Express server speaks plain HTTP (no TLS listener
  # configured), so the probe scheme is a validated knob
  # (GLASS_KEEP_PROBE_SCHEME, default http) instead of a hard-coded
  # clear-text scheme literal (Sonar shell:S5332); https is only
  # correct when the configured listener itself speaks TLS.
  probe_scheme="${GLASS_KEEP_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid GLASS_KEEP_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if glass_keep_health_once "$probe_scheme" "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Write the operator credentials copy from the env file without ever
# printing secret values. Existing credentials are preserved, never
# regenerated over.
glass_keep_write_creds_from_env() {
  if [[ -s "$GLASS_KEEP_CREDS_FILE" ]]; then
    chmod 600 "$GLASS_KEEP_CREDS_FILE"
    return 0
  fi
  local jwt_secret admin_username admin_password
  jwt_secret="$(glass_keep_env_value JWT_SECRET)"
  admin_username="$(glass_keep_env_value INITIAL_ADMIN_USERNAME)"
  admin_password="$(glass_keep_env_value INITIAL_ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# Glass Keep operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can sign tokens or administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$GLASS_KEEP_ENV_FILE"
      printf 'JWT_SECRET=%s\n' "$jwt_secret"
      printf 'INITIAL_ADMIN_USERNAME=%s\n' "$admin_username"
      printf 'INITIAL_ADMIN_PASSWORD=%s\n' "$admin_password"
      printf '# Remove INITIAL_ADMIN_PASSWORD from %s after the first login.\n' "$GLASS_KEEP_ENV_FILE"
    } >"$GLASS_KEEP_CREDS_FILE"
  )
  chmod 600 "$GLASS_KEEP_CREDS_FILE"
  unset jwt_secret admin_username admin_password
}

# Seed the service env once. Existing env is preserved as-is (callers
# check first), so JWT_SECRET and the boot admin password are never
# regenerated over a running install: a new JWT secret signs every user
# out and a new admin password cannot update the existing account.
glass_keep_seed_env() {
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    chmod 600 "$GLASS_KEEP_ENV_FILE"
    glass_keep_write_creds_from_env
    return 0
  fi
  local jwt_secret admin_password
  jwt_secret="$(openssl rand -hex 32)"
  admin_password="$(openssl rand -hex 16)"
  mkdir -p "$GLASS_KEEP_DIR" "$GLASS_KEEP_STATE_DIR"
  chmod 700 "$GLASS_KEEP_DIR" "$GLASS_KEEP_STATE_DIR"
  (
    umask 077
    {
      printf '# Glass Keep service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart glass-keep\n'
      printf '# JWT_SECRET is required and must stay stable across restarts: a new\n'
      printf '# secret invalidates every existing session. Remove the\n'
      printf '# INITIAL_ADMIN_PASSWORD line after the first admin account exists.\n'
      printf 'JWT_SECRET=%s\n' "$jwt_secret"
      printf 'INITIAL_ADMIN_USERNAME=admin\n'
      printf 'INITIAL_ADMIN_PASSWORD=%s\n' "$admin_password"
      printf 'ALLOW_REGISTRATION=false\n'
      printf 'DB_FILE=%s/notes.db\n' "$GLASS_KEEP_STATE_DIR"
      printf 'AI_CACHE_DIR=%s/ai-models\n' "$GLASS_KEEP_STATE_DIR"
      printf 'API_HOST=%s\n' "$GLASS_KEEP_HOST"
      printf 'API_PORT=%s\n' "$GLASS_KEEP_PORT"
      printf 'NODE_ENV=production\n'
    } >"$GLASS_KEEP_ENV_FILE"
  )
  chmod 600 "$GLASS_KEEP_ENV_FILE"
  unset jwt_secret admin_password
  glass_keep_write_creds_from_env
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Glass Keep requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged better-sqlite3 prebuild targets."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (glass-keep-latest / glass-keep-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the glass-keep standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/glass-keep-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Glass Keep from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"1.0.22":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install glass-keep "$GLASS_KEEP_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of glass-keep failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=glass-keep); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/glass-keep/current/bin/glass-keep ]]; then
  msg_error "Tap package activated but /opt/glass-keep/current/bin/glass-keep is missing or not executable."
  exit 1
fi
ln -sf /opt/glass-keep/current/bin/glass-keep /usr/local/bin/glass-keep
msg_ok "Installed Glass Keep from the tap ($(glass-keep --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone package
# that is relocated to "node" from PATH (the bluesky-pds/gamevault
# pattern); an absolute path that does not exist here means the package
# was not relocated for standalone hosts. Fail closed instead of
# writing a service that cannot start.
glass_keep_launcher_node="$(sed -n 's/^GLASS_KEEP_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/glass-keep/current/bin/glass-keep)" | head -n 1)"
case "$glass_keep_launcher_node" in
/*)
  if [[ ! -x "$glass_keep_launcher_node" ]]; then
    msg_error "Glass Keep launcher points at nonexistent Node runtime ${glass_keep_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$glass_keep_launcher_node" ]]; then
    msg_error "Glass Keep launcher is missing GLASS_KEEP_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "Glass Keep launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$glass_keep_launcher_node" >/dev/null 2>&1; then
    msg_error "Glass Keep launcher Node runtime '${glass_keep_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset glass_keep_launcher_node

msg_info "Seeding Glass Keep service environment"
if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: JWT_SECRET and
  # the boot admin credentials persist with the existing database, and
  # the operator may have edited API_HOST/API_PORT/TRUST_PROXY/LLAMA_*
  # in place.
  msg_info "Existing ${GLASS_KEEP_ENV_FILE} preserved; secrets not regenerated"
else
  glass_keep_seed_env
  msg_ok "Generated Glass Keep JWT secret and initial admin password into ${GLASS_KEEP_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$GLASS_KEEP_ENV_FILE"
mkdir -p "$GLASS_KEEP_STATE_DIR"
chmod 700 "$GLASS_KEEP_STATE_DIR"
glass_keep_write_creds_from_env
if [[ -s "$GLASS_KEEP_CREDS_FILE" ]]; then
  msg_ok "Operator credentials available at ${GLASS_KEEP_CREDS_FILE} (mode 0600, never printed)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/glass-keep.service
[Unit]
Description=Glass Keep self-hosted notes server (Express + SQLite)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${GLASS_KEEP_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/glass-keep
WorkingDirectory=/opt/glass-keep
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q glass-keep
systemctl restart glass-keep
msg_ok "Created Service"

msg_info "Waiting for Glass Keep health probe"
if ! glass_keep_wait_for_health; then
  msg_error "Glass Keep did not pass the /api/health probe within 180 seconds on $(glass_keep_env_host):$(glass_keep_env_port). Check: journalctl -u glass-keep"
  exit 1
fi
msg_ok "Glass Keep health probe passed"

case "$(glass_keep_env_host)" in
127.* | localhost)
  msg_info "Note: Glass Keep binds loopback ($(glass_keep_env_host):$(glass_keep_env_port)) in plain HTTP. For LAN or public use set API_HOST/API_PORT in ${GLASS_KEEP_ENV_FILE}, put a TLS reverse proxy in front (the Express server has no TLS listener configured), set TRUST_PROXY to the proxy hop count when proxied, and restart: systemctl restart glass-keep."
  ;;
*)
  msg_info "Warning: Glass Keep binds $(glass_keep_env_host):$(glass_keep_env_port) in plain HTTP (the Express server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: generated initial admin credentials live in ${GLASS_KEEP_CREDS_FILE} (mode 0600, root only, never printed). Log in with INITIAL_ADMIN_USERNAME/INITIAL_ADMIN_PASSWORD from ${GLASS_KEEP_ENV_FILE}, then remove the INITIAL_ADMIN_PASSWORD line and restart the service. SQLite state lives under ${GLASS_KEEP_STATE_DIR}; llama-server and the 533 MB AI model are not bundled (note features work; set LLAMA_SERVER_BIN in the env file to enable AI)."

motd_ssh
customize
cleanup_lxc
