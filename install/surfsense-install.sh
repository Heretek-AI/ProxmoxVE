#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MODSetter/SurfSense

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SurfSense settings. All values can be preset for unattended installs.
#   SURFSENSE_VERSION         Tap package version (default: 2.4.0, the
#                             version pinned by homebrew-tap pkg/packages.json
#                             and its formula). Must be an exact version; the
#                             per-package release manifest is releases-shaped,
#                             so tap_pkg_install "latest" fails closed.
#   SURFSENSE_HOST            Listen address written to the env file as
#                             SURFSENSE_HOST (default: var_surfsense_host from
#                             the ct script, else 127.0.0.1, the tap formula
#                             service bind; upstream Docker publishes 0.0.0.0).
#                             Set 0.0.0.0 or a LAN address only behind a TLS
#                             reverse proxy: Caddy serves plain HTTP here.
#   SURFSENSE_PORT            Listen port (default: var_surfsense_port from the
#                             ct script, else 18142, the tap registry port;
#                             upstream's Docker default publishes 4929 -> 80).
#   SURFSENSE_ALLOWED_HOSTS   Optional comma-separated hostnames/IPs accepted
#                             by the access service (var_surfsense_allowed_hosts
#                             may preset it). Needed for direct LAN access and
#                             strongly recommended with SURFSENSE_AUTH=none.
#   TAP_ARCH                  Tap package arch (default: linux-x86_64, the only
#                             arch the standalone pipeline publishes).
#   TAP_RELEASE_BASE          Tap release base override (default: the
#                             per-package surfsense-latest rolling release).
# The tap package repacks the official v2.4.0 Linux release resources (frozen
# Python backend, built SPA, bundled embedding/Docling/Silero/Kokoro models and
# CPU/Vulkan llama.cpp/sd.cpp/audio.cpp/opencode runtimes) and runs the upstream
# headless Node supervisor + Caddy with node@24. SurfSense v2.4.0 is a
# single-user, local-first app with SQLite + files under /opt/surfsense/var:
# no external PostgreSQL/Redis is needed (the legacy multi-container stack is
# not what this release ships). The installer generates SURFSENSE_LOCAL_SECRET
# once into the mode-0600 env file and never regenerates it: it encrypts stored
# provider API keys, so changing it makes existing keys unreadable. The app
# password is not seeded by default: the first browser visit creates the single
# password (set SURFSENSE_PASSWORD in the env file to preset or reset it).
SURFSENSE_VERSION="${SURFSENSE_VERSION:-2.4.0}"
SURFSENSE_HOST="${SURFSENSE_HOST:-${var_surfsense_host:-127.0.0.1}}"
SURFSENSE_PORT="${SURFSENSE_PORT:-${var_surfsense_port:-18142}}"
SURFSENSE_ALLOWED_HOSTS="${SURFSENSE_ALLOWED_HOSTS:-${var_surfsense_allowed_hosts:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable service env and state directories outside the versioned tap keg.
# SURFSENSE_VAR is passed explicitly so a tap update swapping current never
# orphans data or the per-install secret.
SURFSENSE_ENV_FILE="/opt/surfsense/surfsense.env"
SURFSENSE_VAR_DIR="/opt/surfsense/var/surfsense"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each octet
# in range. Anything else (host names, IPv6 literals, paths, whitespace) is
# refused before it reaches the env file or the Caddy listener.
surfsense_host_valid() {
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

surfsense_port_valid() {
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

# Optional comma-separated hostnames/IPs with optional ports. Values reach
# the env file verbatim, so forbid whitespace, quotes and shell metacharacters.
surfsense_allowed_hosts_valid() {
  local hosts="$1"
  [[ -z "$hosts" ]] && return 0
  [[ "$hosts" =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?(,[A-Za-z0-9.-]+(:[0-9]{1,5})?)*$ ]]
}

if ! surfsense_port_valid SURFSENSE_PORT "$SURFSENSE_PORT"; then
  exit 1
fi
if ! surfsense_host_valid "$SURFSENSE_HOST"; then
  msg_error "Invalid SURFSENSE_HOST value: $SURFSENSE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! surfsense_allowed_hosts_valid "$SURFSENSE_ALLOWED_HOSTS"; then
  msg_error "Invalid SURFSENSE_ALLOWED_HOSTS value: $SURFSENSE_ALLOWED_HOSTS (expected comma-separated bare hostnames/IPs with optional ports, no spaces)"
  exit 1
fi
if [[ "$SURFSENSE_VERSION" == "latest" || ! "$SURFSENSE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$SURFSENSE_VERSION" == *".."* ]]; then
  msg_error "Invalid SURFSENSE_VERSION value: $SURFSENSE_VERSION (expected an exact version such as 2.4.0; the per-package release manifest is releases-shaped so latest is not resolvable)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to the
# terminal. Callers pass only the fixed non-secret bind keys below.
surfsense_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$SURFSENSE_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind values from the env file (operator-editable after install), falling
# back to the validated install-time values.
surfsense_env_host() {
  local host=""
  if [[ -s "$SURFSENSE_ENV_FILE" ]]; then
    host="$(surfsense_env_value SURFSENSE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$SURFSENSE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

surfsense_env_port() {
  local port=""
  if [[ -s "$SURFSENSE_ENV_FILE" ]]; then
    port="$(surfsense_env_value SURFSENSE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$SURFSENSE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$SURFSENSE_PORT"
  fi
  printf '%s\n' "$port"
}

surfsense_probe_host() {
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

# One bounded probe of GET /api/health (public through the access service,
# HTTP 200 with JSON {"status":"ok"} once the API is serving).
surfsense_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

surfsense_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(surfsense_probe_host "$(surfsense_env_host)")"
  port="$(surfsense_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/health"
    ;;
  *)
    probe_url="${probe_host}:${port}/api/health"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if surfsense_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Write the fresh mode-0600 service env file. Existing files are preserved
# byte-for-byte (mode tightened to 0600) and never regenerated over: the
# generated SURFSENSE_LOCAL_SECRET encrypts stored provider keys, so replacing
# it makes existing encrypted keys unreadable. Prints only created/preserved,
# never the secret value.
surfsense_seed_env() {
  local secret="$1"
  if [[ -s "$SURFSENSE_ENV_FILE" ]]; then
    chmod 600 "$SURFSENSE_ENV_FILE"
    printf 'preserved\n'
    return 0
  fi
  (
    umask 077
    {
      printf '# SurfSense service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart surfsense\n'
      printf '# SURFSENSE_LOCAL_SECRET encrypts stored provider API keys; generate it\n'
      printf '# once and never rotate it casually or existing encrypted keys break.\n'
      printf 'SURFSENSE_LOCAL_SECRET=%s\n' "$secret"
      printf 'SURFSENSE_HOST=%s\n' "$SURFSENSE_HOST"
      printf 'SURFSENSE_PORT=%s\n' "$SURFSENSE_PORT"
      printf 'SURFSENSE_VAR=%s\n' "$SURFSENSE_VAR_DIR"
      printf 'SURFSENSE_ALLOWED_HOSTS=%s\n' "$SURFSENSE_ALLOWED_HOSTS"
      printf '# No SURFSENSE_PASSWORD is seeded: the first browser visit creates the\n'
      printf '# single application password. To preset or reset it, add a line here:\n'
      printf '#   SURFSENSE_PASSWORD=<strong password>\n'
      printf '# SURFSENSE_AUTH=none disables the app password; use it only behind your\n'
      printf '# own auth proxy/VPN and set SURFSENSE_ALLOWED_HOSTS as well.\n'
    } >"$SURFSENSE_ENV_FILE"
  )
  chmod 600 "$SURFSENSE_ENV_FILE"
  printf 'created\n'
}

# Roll the tap package back, relink the launcher, restart the previous version
# and probe it. Used when an update fails after the current swap.
surfsense_rollback_and_probe() {
  if tap_pkg_rollback surfsense; then
    ln -sf /opt/surfsense/current/bin/surfsense /usr/local/bin/surfsense
    systemctl restart surfsense || true
    if surfsense_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u surfsense"
    fi
  else
    msg_error "Rollback failed; check journalctl -u surfsense"
  fi
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  caddy \
  curl \
  fonts-dejavu-core \
  jq \
  libcairo2 \
  libcups2t64 \
  libdbus-1-3 \
  libfontconfig1 \
  libglib2.0-0t64 \
  libgomp1 \
  libnss3 \
  libsm6 \
  libssl3t64 \
  libvulkan1 \
  libx11-xcb1 \
  libxext6 \
  libxinerama1 \
  openssl \
  zstd
# The Debian caddy package ships a default :80 service; this container runs
# Caddy as a supervised sidecar of SurfSense on the tap loopback port, so
# stop and disable the distro unit.
systemctl disable --now caddy.service >/dev/null 2>&1 || true
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "SurfSense requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged launcher targets."
  exit 1
fi
if ! command -v caddy >/dev/null 2>&1; then
  msg_error "Caddy not found on PATH after apt install; the standalone launcher resolves caddy from PATH."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v)) and Caddy ($(caddy version | head -n 1))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (surfsense-latest / surfsense-<version>, never the repository-wide latest),
# so point tap-pkg at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the surfsense
# standalone artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/surfsense-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing SurfSense from the homebrew-tap standalone release"
# The version is pinned deliberately: tap_pkg_install's "latest" resolution
# reads a top-level packages/artifacts array, while the per-package release
# ships a releases-shaped manifest ({"schema_version":1,"package":...,
# "latest":...,"releases":{"2.4.0":{"linux-x86_64":{...}}}}), so "latest"
# fails closed. Keep the pin in step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install surfsense "$SURFSENSE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of surfsense failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=surfsense); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/surfsense/current/bin/surfsense ]]; then
  msg_error "Tap package activated but /opt/surfsense/current/bin/surfsense is missing or not executable."
  exit 1
fi
ln -sf /opt/surfsense/current/bin/surfsense /usr/local/bin/surfsense
msg_ok "Installed SurfSense from the tap ($(surfsense --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds baked Node/Caddy runtime paths. In the standalone package
# they are relocated to "node"/"caddy" from PATH; fail closed if the installed
# package points at a missing Homebrew path instead of writing a dead service.
surfsense_launcher_path="$(readlink -f /opt/surfsense/current/bin/surfsense)"
surfsense_launcher_node="$(sed -n 's/^SURFSENSE_NODE="\(.*\)"$/\1/p' "$surfsense_launcher_path" | head -n 1)"
case "$surfsense_launcher_node" in
/*)
  if [[ ! -x "$surfsense_launcher_node" ]]; then
    msg_error "SurfSense launcher points at nonexistent Node runtime ${surfsense_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$surfsense_launcher_node" ]]; then
    msg_error "SurfSense launcher is missing SURFSENSE_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "SurfSense launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$surfsense_launcher_node" >/dev/null 2>&1; then
    msg_error "SurfSense launcher Node runtime '${surfsense_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
surfsense_launcher_caddy="$(sed -n 's/^SURFSENSE_CADDY="\(.*\)"$/\1/p' "$surfsense_launcher_path" | head -n 1)"
case "$surfsense_launcher_caddy" in
/*)
  if [[ ! -x "$surfsense_launcher_caddy" ]]; then
    msg_error "SurfSense launcher points at nonexistent Caddy runtime ${surfsense_launcher_caddy}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
caddy | "")
  if [[ -z "$surfsense_launcher_caddy" ]]; then
    msg_error "SurfSense launcher is missing SURFSENSE_CADDY; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v caddy >/dev/null 2>&1; then
    msg_error "SurfSense launcher Caddy runtime 'caddy' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$surfsense_launcher_caddy" >/dev/null 2>&1; then
    msg_error "SurfSense launcher Caddy runtime '${surfsense_launcher_caddy}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset surfsense_launcher_path surfsense_launcher_node surfsense_launcher_caddy

msg_info "Creating SurfSense state directory"
mkdir -p "$SURFSENSE_VAR_DIR"
chmod 700 /opt/surfsense/var "$SURFSENSE_VAR_DIR"
msg_ok "Created state directory ${SURFSENSE_VAR_DIR} (mode 0700)"

msg_info "Seeding SurfSense service environment"
if [[ -s "$SURFSENSE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: SURFSENSE_LOCAL_SECRET
  # encrypts stored provider keys, so a new value makes them unreadable.
  surfsense_seed_env "" >/dev/null
  msg_info "Existing ${SURFSENSE_ENV_FILE} preserved; secrets not regenerated"
else
  surfsense_local_secret="$(openssl rand -hex 32)"
  surfsense_seed_env "$surfsense_local_secret" >/dev/null
  unset surfsense_local_secret
  msg_ok "Generated SurfSense service environment and secret into ${SURFSENSE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$SURFSENSE_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/surfsense.service
[Unit]
Description=SurfSense local-first AI document research assistant
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${SURFSENSE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/surfsense
WorkingDirectory=/opt/surfsense
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q surfsense
systemctl restart surfsense
msg_ok "Created Service"

msg_info "Waiting for SurfSense health probe"
if ! surfsense_wait_for_health; then
  msg_error "SurfSense did not pass the /api/health probe within 180 seconds on $(surfsense_env_host):$(surfsense_env_port). Check: journalctl -u surfsense"
  exit 1
fi
msg_ok "SurfSense health probe passed"

case "$(surfsense_env_host)" in
127.* | localhost)
  msg_info "Note: SurfSense binds loopback ($(surfsense_env_host):$(surfsense_env_port)) in plain HTTP. For LAN or public use set SURFSENSE_HOST/SURFSENSE_PORT and SURFSENSE_ALLOWED_HOSTS in ${SURFSENSE_ENV_FILE}, put your own TLS reverse proxy in front, and restart: systemctl restart surfsense. Upstream low-port TLS modes (SURFSENSE_TLS/SURFSENSE_DOMAIN) are not supported by this unprivileged launch."
  ;;
*)
  msg_info "Warning: SurfSense binds $(surfsense_env_host):$(surfsense_env_port) in plain HTTP (Caddy has no TLS listener configured by the tap launcher). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. Also list your hostname(s) in SURFSENSE_ALLOWED_HOSTS in ${SURFSENSE_ENV_FILE} and restart."
  ;;
esac
msg_info "Note: no default app credentials are seeded. The first browser visit creates the single SurfSense password; set SURFSENSE_PASSWORD in ${SURFSENSE_ENV_FILE} to preset or reset it. SURFSENSE_LOCAL_SECRET is generated once and preserved across reinstall/update; back it up with /opt/surfsense/var/surfsense/data. GET /api/health is public for local probes."
msg_info "Note: optional Office conversions download LibreOffice into the data directory on first use and need the installed Office libs; other non-default models download through the UI. The bundled default embedding/parser/voice models work offline."

motd_ssh
customize
cleanup_lxc
