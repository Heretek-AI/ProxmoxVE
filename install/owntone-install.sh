#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/owntone/owntone-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OwnTone settings. All values can be preset for unattended installs.
#   OWNTONE_VERSION    Tap package version (default: 29.4, the version
#                      pinned by homebrew-tap pkg/packages.json and its
#                      formula; "latest" requires a manifest with a
#                      top-level packages/artifacts array and fails closed
#                      on the releases-shaped per-package release).
#   OWNTONE_HOST       Listen address written to the seeded config as
#                      bind_address (default: var_owntone_host from the
#                      ct script, else 127.0.0.1, the tap formula
#                      service bind). The server speaks plain HTTP; set
#                      0.0.0.0 or a LAN address only behind a TLS reverse
#                      proxy.
#   OWNTONE_PORT       Listen port (default: var_owntone_port from the
#                      ct script, else 18104, the tap registry port;
#                      upstream's default is 3689)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the only
#                      arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package owntone-latest rolling release, or
#                      owntone-<version> when a version is pinned)
# The installer generates the admin password once into the mode-0600
# runtime env file /opt/owntone/owntone.env and writes the same value as
# admin_password into the editable mode-0600 config outside the versioned
# tap keg (/opt/owntone/var/owntone/owntone.conf); an existing env/config
# is preserved and secrets are never regenerated or printed. The packaged
# sample's vetted paths are rewritten to the stable state root, its uid is
# pinned to the owntone service user, and the bind/port are validated.
OWNTONE_VERSION="${OWNTONE_VERSION:-29.4}"
OWNTONE_HOST="${OWNTONE_HOST:-${var_owntone_host:-127.0.0.1}}"
OWNTONE_PORT="${OWNTONE_PORT:-${var_owntone_port:-18104}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
OWNTONE_VAR_DIR="/opt/owntone/var/owntone"
OWNTONE_CONFIG_FILE="${OWNTONE_VAR_DIR}/owntone.conf"
OWNTONE_ENV_FILE="/opt/owntone/owntone.env"
OWNTONE_SAMPLE_CONFIG="/opt/owntone/current/share/owntone/owntone.conf"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, IPv6 loopback/wildcard, or a dotted-quad
# IPv4 address with each octet in range. Anything else (host names, paths,
# whitespace, shell metacharacters) never reaches the config file.
owntone_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost | :: | ::1)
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

owntone_port_valid() {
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

if ! owntone_port_valid OWNTONE_PORT "$OWNTONE_PORT"; then
  exit 1
fi
if ! owntone_host_valid "$OWNTONE_HOST"; then
  msg_error "Invalid OWNTONE_HOST value: $OWNTONE_HOST (expected an IPv4 bind such as 127.0.0.1 or 0.0.0.0, localhost, or ::1)"
  exit 1
fi
if [[ "$OWNTONE_VERSION" == "latest" || ! "$OWNTONE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$OWNTONE_VERSION" == *".."* ]]; then
  msg_error "Invalid OWNTONE_VERSION value: $OWNTONE_VERSION (expected an exact version such as 29.4)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
owntone_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OWNTONE_ENV_FILE" 2>/dev/null | tail -n 1
}

# Read one quoted directive from the editable config (the first match).
owntone_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" \
    "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1
}

owntone_config_bind() {
  local bind=""
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    bind="$(owntone_config_value bind_address)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

owntone_config_port() {
  local port=""
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18104"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18104"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
owntone_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of OwnTone's JSON API config endpoint. GET /api/config
# answers HTTP 200 with JSON containing "version" once HTTPd is serving
# (loopback is trusted by the upstream trusted_networks default "lan").
owntone_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* ]]
}

owntone_wait_for_health() {
  local bind port host deadline probe_url
  bind="$(owntone_config_bind)"
  port="$(owntone_config_port)"
  host="$(owntone_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/config"
    ;;
  "[::1]")
    probe_url="http://[::1]:${port}/api/config"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to plain
    # HTTP, matching the server's own listener).
    probe_url="${host}:${port}/api/config"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if owntone_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed the editable config once from the pristine tap sample. Rewrite the
# stable state paths, uid, validated bind/port and generated admin
# password into the copy; an existing config is never overwritten.
owntone_seed_config() {
  local admin_password="$1" sample="$OWNTONE_SAMPLE_CONFIG" tmp esc_var
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    msg_info "Existing ${OWNTONE_CONFIG_FILE} preserved; not overwritten"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged OwnTone sample config not found at ${sample}."
    return 1
  fi
  mkdir -p "$OWNTONE_VAR_DIR" "$OWNTONE_VAR_DIR/music" "$OWNTONE_VAR_DIR/cache"
  chmod 700 "$OWNTONE_VAR_DIR"
  esc_var="$(printf '%s' "$OWNTONE_VAR_DIR" | sed 's/[&|\\]/\\&/g')"
  if ! (
    umask 077
    tmp="$(mktemp "${OWNTONE_CONFIG_FILE}.tmp.XXXXXX")"
    cp -- "$sample" "$tmp"
    # Standalone relocation writes __OWNTONE_VAR_TOKEN__ into the sample;
    # substitute the stable LXC state root (no-op on an unrelocated keg
    # sample, whose explicit paths are also normalized below).
    sed -i "s|__OWNTONE_VAR_TOKEN__|$esc_var|g" "$tmp"
    sed -i \
      -e "s|^[[:space:]]*uid[[:space:]]*=.*|uid = \"owntone\"|" \
      -e "s|^[[:space:]]*bind_address[[:space:]]*=.*|bind_address = \"$OWNTONE_HOST\"|" \
      -e "s|^[[:space:]]*port[[:space:]]*=.*|port = $OWNTONE_PORT|" \
      -e "s|^[[:space:]]*db_path[[:space:]]*=.*|db_path = \"$esc_var/songs3.db\"|" \
      -e "s|^[[:space:]]*cache_dir[[:space:]]*=.*|cache_dir = \"$esc_var/cache\"|" \
      -e "s|^[[:space:]]*logfile[[:space:]]*=.*|logfile = \"$esc_var/owntone.log\"|" \
      -e "s|^[[:space:]]*directories[[:space:]]*=.*|directories = { \"$esc_var/music\" }|" \
      -e "s|^#[[:space:]]*admin_password[[:space:]]*=.*|admin_password = \"$admin_password\"|" \
      "$tmp"
    if ! grep -q '^[[:space:]]*bind_address = ' "$tmp" ||
      ! grep -q '^[[:space:]]*port = ' "$tmp" ||
      ! grep -q '^[[:space:]]*admin_password = ' "$tmp"; then
      rm -f "$tmp"
      exit 1
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$OWNTONE_CONFIG_FILE"
  ); then
    msg_error "Seeded config is missing a required directive; refusing to enable OwnTone."
    return 1
  fi
  chmod 600 "$OWNTONE_CONFIG_FILE"
  msg_ok "Seeded ${OWNTONE_CONFIG_FILE} from package sample (mode 0600)"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  avahi-daemon \
  ca-certificates \
  curl \
  dbus \
  jq \
  libavahi-client3 \
  libavcodec61 \
  libavfilter10 \
  libavformat61 \
  libavutil59 \
  libconfuse2 \
  libcurl4t64 \
  libevent-2.1-7t64 \
  libgcrypt20 \
  libgpg-error0 \
  libjson-c5 \
  libplist-2.0-4 \
  libprotobuf-c1 \
  libsodium23 \
  libsqlite3-0 \
  libswresample5 \
  libswscale8 \
  libunistring5 \
  libwebsockets19t64 \
  libxml2 \
  openssl \
  zlib1g \
  zstd
msg_ok "Installed Dependencies"

msg_info "Ensuring owntone service user"
if ! id -u owntone >/dev/null 2>&1; then
  useradd --system --home-dir /opt/owntone --no-create-home --shell /usr/sbin/nologin owntone
fi
msg_ok "Service user ready"

# mDNS/AirPlay discovery needs the Avahi daemon over D-Bus; OwnTone's
# non-failing Avahi client still starts its HTTP/API server without it.
systemctl enable --now avahi-daemon >/dev/null 2>&1 || true

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (owntone-latest / owntone-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# owntone standalone artifact is published this fails closed.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$OWNTONE_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/owntone-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/owntone-${OWNTONE_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing OwnTone from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"29.4":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install owntone "$OWNTONE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of owntone failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=owntone); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/owntone/current/bin/owntone ]]; then
  msg_error "Tap package activated but /opt/owntone/current/bin/owntone is missing or not executable."
  exit 1
fi
ln -sf /opt/owntone/current/bin/owntone /usr/local/bin/owntone

# The standalone relocation rewrites the launcher's baked paths to
# package-relative self-locating assignments; an absolute Homebrew
# prefix path that leaks here cannot exist in the LXC, so fail closed
# before writing a service that cannot start.
owntone_launcher_real="$(sed -n 's/^OWNTONE_REAL_BIN="\(.*\)"$/\1/p' "$(readlink -f /opt/owntone/current/bin/owntone)" | head -n 1)"
case "$owntone_launcher_real" in
/*)
  if [[ ! -x "$owntone_launcher_real" ]]; then
    msg_error "OwnTone launcher points at nonexistent server binary ${owntone_launcher_real}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*readlink*owntone.real | *OWNTONE*)
  # Self-locating assignment resolved at launch time; acceptable.
  ;;
*owntone.real | "")
  msg_error "OwnTone launcher is missing OWNTONE_REAL_BIN; refusing to enable a dead service."
  exit 1
  ;;
*)
  msg_error "OwnTone launcher server binary assignment is unexpected: ${owntone_launcher_real}"
  exit 1
  ;;
esac
unset owntone_launcher_real
msg_ok "Installed OwnTone from the tap"

msg_info "Preparing OwnTone runtime environment and config"
mkdir -p "$OWNTONE_VAR_DIR" "$OWNTONE_VAR_DIR/music" "$OWNTONE_VAR_DIR/cache"
chmod 700 "$OWNTONE_VAR_DIR"

if [[ -s "$OWNTONE_ENV_FILE" ]]; then
  owntone_admin_password="$(owntone_env_value OWNTONE_ADMIN_PASSWORD)"
  if [[ ! "$owntone_admin_password" =~ ^[0-9a-f]{32,128}$ ]]; then
    msg_error "Existing ${OWNTONE_ENV_FILE} has no usable generated admin password; refusing to regenerate secrets over an existing install."
    exit 1
  fi
  chmod 600 "$OWNTONE_ENV_FILE"
  msg_info "Existing ${OWNTONE_ENV_FILE} preserved; secrets not regenerated"
else
  owntone_admin_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf '# OwnTone runtime environment (mode 0600); systemd EnvironmentFile and launcher paths.\n'
      printf '# Apply edits with: systemctl restart owntone\n'
      printf 'OWNTONE_VAR=%s\n' "$OWNTONE_VAR_DIR"
      printf 'OWNTONE_CONFIG=%s\n' "$OWNTONE_CONFIG_FILE"
      printf 'OWNTONE_HOST=%s\n' "$OWNTONE_HOST"
      printf 'OWNTONE_PORT=%s\n' "$OWNTONE_PORT"
      printf '# Generated once at install; never rotate casually: keep the matching\n'
      printf '# admin_password in %s in step if you change this value.\n' "$OWNTONE_CONFIG_FILE"
      printf 'OWNTONE_ADMIN_PASSWORD=%s\n' "$owntone_admin_password"
    } >"$OWNTONE_ENV_FILE"
  )
  chmod 600 "$OWNTONE_ENV_FILE"
  msg_ok "Generated OwnTone admin password into ${OWNTONE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OWNTONE_ENV_FILE"

if ! owntone_seed_config "$owntone_admin_password"; then
  exit 1
fi
unset owntone_admin_password
chown -R owntone:owntone "$OWNTONE_VAR_DIR"
chmod 700 "$OWNTONE_VAR_DIR"
chmod 600 "$OWNTONE_CONFIG_FILE"
msg_ok "Prepared OwnTone runtime environment and config"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/owntone.service
[Unit]
Description=OwnTone music/media server (AirPlay, DAAP, MPD, web UI)
After=network-online.target avahi-daemon.service
Wants=network-online.target avahi-daemon.service

[Service]
Type=simple
User=owntone
Group=owntone
EnvironmentFile=${OWNTONE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/owntone -f
WorkingDirectory=${OWNTONE_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q owntone
systemctl restart owntone
msg_ok "Created Service"

msg_info "Waiting for OwnTone health probe"
if ! owntone_wait_for_health; then
  systemctl disable --now owntone >/dev/null 2>&1 || true
  msg_error "OwnTone did not pass the /api/config probe within 120 seconds on $(owntone_config_bind):$(owntone_config_port); service disabled. Check: journalctl -u owntone"
  exit 1
fi
msg_ok "OwnTone health probe passed"

case "$(owntone_config_bind)" in
127.* | localhost | ::1)
  msg_info "Note: OwnTone binds loopback ($(owntone_config_bind):$(owntone_config_port)) in plain HTTP. For LAN or public use set bind_address/port in ${OWNTONE_CONFIG_FILE}, set a strong admin password and restricted trusted_networks, put a TLS reverse proxy in front, and restart: systemctl restart owntone."
  ;;
*)
  msg_info "Warning: OwnTone binds $(owntone_config_bind):$(owntone_config_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and restrict trusted_networks/admin password."
  ;;
esac
msg_info "Note: state/database/cache/log and the indexed music library live under ${OWNTONE_VAR_DIR} (music in ${OWNTONE_VAR_DIR}/music); editable config: ${OWNTONE_CONFIG_FILE} (mode 0600). The admin password was generated once into ${OWNTONE_ENV_FILE} and ${OWNTONE_CONFIG_FILE} (never printed) and is preserved across reinstalls/updates. The sample also enables upstream's loopback-only websocket_port 3688 and MPD port 6600; set either to 0 in the config to disable it."

motd_ssh
customize
cleanup_lxc
