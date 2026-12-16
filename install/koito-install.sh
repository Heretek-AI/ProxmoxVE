#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gabehf/Koito

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Koito settings. All values can be preset for unattended installs.
#   KOITO_VERSION     Tap package version (default: 0.3.2, the version
#                     pinned by homebrew-tap pkg/packages.json and its
#                     formula; exact versions only, "latest" is refused).
#   KOITO_BIND_ADDR   Listen address written to the env file as
#                     KOITO_BIND_ADDR (default: var_koito_host from the
#                     ct script, else 127.0.0.1, the tap formula service
#                     bind. Set 0.0.0.0 or a LAN address only behind a
#                     TLS reverse proxy: the Go server speaks plain HTTP.)
#   KOITO_LISTEN_PORT Listen port (default: var_koito_port from the ct
#                     script, else 18117, the tap registry port;
#                     upstream's default is 4110)
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the only
#                     arch the standalone pipeline publishes for this
#                     package)
#   TAP_RELEASE_BASE  Tap release base override (default: the per-package
#                     koito-latest rolling release)
# Koito v0.3.2 is SQLite-only: the database, imports and image cache live
# under /opt/koito/var/koito/config (mode 0700, outside the versioned tap
# keg) and embedded migrations run at startup; no external database is
# provisioned and KOITO_DATABASE_URL must stay unset. The Go server links
# host libvips.so.42, installed below via Debian libvips42t64 (trixie; libvips42 on bookworm). The admin
# password is generated once (openssl rand -hex 32) into the mode-0600
# env file and never regenerated over an existing file; upstream logs the
# created credentials on first start, so the install output never prints
# them and the operator should change the password after first login.
KOITO_VERSION="${KOITO_VERSION:-0.3.2}"
KOITO_BIND_ADDR="${KOITO_BIND_ADDR:-${var_koito_host:-127.0.0.1}}"
KOITO_LISTEN_PORT="${KOITO_LISTEN_PORT:-${var_koito_port:-18117}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services koito.env). It holds
# the generated admin password, so it is mode 0600.
KOITO_ENV_FILE="/opt/koito/koito.env"
KOITO_CREDS_FILE="/root/koito-credentials.txt"
KOITO_CONFIG_DIR="/opt/koito/var/koito/config"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
koito_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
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
    return 0
  fi
  return 1
}

koito_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  0*)
    msg_error "Invalid ${name} value: $port (no leading zeros)"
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

if ! koito_port_valid KOITO_LISTEN_PORT "$KOITO_LISTEN_PORT"; then
  exit 1
fi
if ! koito_bind_valid "$KOITO_BIND_ADDR"; then
  msg_error "Invalid KOITO_BIND_ADDR value: $KOITO_BIND_ADDR (expected 127.0.0.1, 0.0.0.0, localhost, or an IPv4 address)"
  exit 1
fi
if [[ "$KOITO_VERSION" == "latest" || ! "$KOITO_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$KOITO_VERSION" == *".."* ]]; then
  msg_error "Invalid KOITO_VERSION value: $KOITO_VERSION (expected an exact version such as 0.3.2)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
koito_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOITO_ENV_FILE" 2>/dev/null | tail -n 1
}

# KOITO_BIND_ADDR/KOITO_LISTEN_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
koito_env_host() {
  local host=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    host="$(koito_env_value KOITO_BIND_ADDR)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*) host="$KOITO_BIND_ADDR" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

koito_env_port() {
  local port=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    port="$(koito_env_value KOITO_LISTEN_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$KOITO_LISTEN_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KOITO_LISTEN_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
koito_probe_host() {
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

# One bounded probe of the upstream health route. Koito serves
# GET /apis/web/v1/health (engine/routes.go) with HTTP 200 and an empty
# body once ready, and 503 "not ready" before that.
koito_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

koito_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(koito_probe_host "$(koito_env_host)")"
  port="$(koito_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/apis/web/v1/health"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to HTTP;
    # the server has no TLS listener).
    probe_url="${probe_host}:${port}/apis/web/v1/health"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if koito_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libvips42t64 \
  openssl \
  zstd
msg_ok "Installed Dependencies"

if ! ldconfig -p 2>/dev/null | grep -q 'libvips\.so\.42'; then
  msg_error "libvips.so.42 is not available in the loader cache; the Koito server links it and cannot start. Install Debian's libvips42t64 package (trixie; libvips42 on bookworm) and retry."
  exit 1
fi

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (koito-latest / koito-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# koito standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/koito-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Koito from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.3.2":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install koito "$KOITO_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of koito failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=koito); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/koito/current/bin/koito ]]; then
  msg_error "Tap package activated but /opt/koito/current/bin/koito is missing or not executable."
  exit 1
fi
if [[ ! -x /opt/koito/current/libexec/koito-server ]]; then
  msg_error "Tap package activated but /opt/koito/current/libexec/koito-server is missing or not executable."
  exit 1
fi
ln -sf /opt/koito/current/bin/koito /usr/local/bin/koito
msg_ok "Installed Koito from the tap ($(koito --version 2>/dev/null || printf 'version probe failed'))"

# Generate the service env file once. Never regenerate secrets over an
# existing env file: the generated password is the admin password created
# in the SQLite database on first start, so an install rerun preserves
# the existing env file and database instead of changing credentials.
koito_seed_env() {
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    chmod 600 "$KOITO_ENV_FILE"
    msg_info "Existing ${KOITO_ENV_FILE} preserved; secrets not regenerated"
    return 0
  fi
  local koito_default_password
  koito_default_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf '# Koito service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart koito\n'
      printf '# KOITO_DEFAULT_PASSWORD is generated once and used only when the\n'
      printf '# SQLite database has no users yet. Changing it later does not alter\n'
      printf '# an existing password; use "koito reset-password" to reset instead.\n'
      printf 'KOITO_DEFAULT_USERNAME=admin\n'
      printf 'KOITO_DEFAULT_PASSWORD=%s\n' "$koito_default_password"
      printf 'KOITO_CONFIG_DIR=%s\n' "$KOITO_CONFIG_DIR"
      printf 'KOITO_BIND_ADDR=%s\n' "$KOITO_BIND_ADDR"
      printf 'KOITO_LISTEN_PORT=%s\n' "$KOITO_LISTEN_PORT"
      printf 'KOITO_LOG_LEVEL=info\n'
      printf '# Optional upstream settings (see https://koito.io/reference/configuration/):\n'
      printf '# KOITO_LOGIN_GATE=true\n'
      printf '# KOITO_ENABLE_LBZ_RELAY=true\n'
      printf '# KOITO_LBZ_RELAY_URL=https://listenbrainz.example.invalid\n'
      printf '# KOITO_LBZ_RELAY_TOKEN=\n'
      printf '# KOITO_DISABLE_DEEZER=true\n'
      printf '# KOITO_DISABLE_COVER_ART_ARCHIVE=true\n'
      printf '# KOITO_DISABLE_MUSICBRAINZ=true\n'
      printf '# KOITO_SUBSONIC_URL=\n'
      printf '# KOITO_SUBSONIC_PARAMS=\n'
      printf '# KOITO_LASTFM_API_KEY=\n'
      printf '# KOITO_CORS_ALLOWED_ORIGINS=\n'
    } >"$KOITO_ENV_FILE"
  )
  chmod 600 "$KOITO_ENV_FILE"
  msg_ok "Generated Koito admin password into ${KOITO_ENV_FILE} (mode 0600, never printed)"
}

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and
# written without ever being printed to the terminal or journal.
koito_write_creds() {
  if [[ ! -s "$KOITO_CREDS_FILE" ]]; then
    (
      umask 077
      : >"$KOITO_CREDS_FILE"
    )
  fi
  if ! grep -q '^KOITO_DEFAULT_PASSWORD=' "$KOITO_CREDS_FILE" 2>/dev/null; then
    local ops_username ops_password ops_bind ops_port
    ops_username="$(koito_env_value KOITO_DEFAULT_USERNAME)"
    ops_password="$(koito_env_value KOITO_DEFAULT_PASSWORD)"
    ops_bind="$(koito_env_value KOITO_BIND_ADDR)"
    ops_port="$(koito_env_value KOITO_LISTEN_PORT)"
    (
      umask 077
      {
        printf '# Koito operator credentials (generated at install time, mode 0600).\n'
        printf '# Keep this file private: anyone who can read it can administer this instance.\n'
        printf '# The same password lives in %s (mode 0600).\n' "$KOITO_ENV_FILE"
        printf 'KOITO_DEFAULT_USERNAME=%s\n' "$ops_username"
        printf 'KOITO_DEFAULT_PASSWORD=%s\n' "$ops_password"
        printf 'KOITO_BIND_ADDR=%s\n' "$ops_bind"
        printf 'KOITO_LISTEN_PORT=%s\n' "$ops_port"
        printf '# Sign in at the dashboard, then change the admin password in the UI.\n'
        printf '# Never rotate casually: changing it here does not alter an existing user.\n'
      } >"$KOITO_CREDS_FILE"
    )
    msg_ok "Wrote operator credentials to ${KOITO_CREDS_FILE} (mode 0600, never printed)"
  fi
  chmod 600 "$KOITO_CREDS_FILE"
}

msg_info "Seeding Koito service environment"
koito_seed_env
koito_write_creds

msg_info "Preparing Koito state directory"
(
  umask 077
  mkdir -p "$KOITO_CONFIG_DIR"
)
chmod 700 "$KOITO_CONFIG_DIR"
msg_ok "Prepared ${KOITO_CONFIG_DIR} (mode 0700)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/koito.service
[Unit]
Description=Koito music scrobbler (standalone tap package)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${KOITO_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/koito
WorkingDirectory=/opt/koito
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q koito
systemctl restart koito
msg_ok "Created Service"

msg_info "Waiting for Koito health probe"
if ! koito_wait_for_health; then
  msg_error "Koito did not pass the /apis/web/v1/health probe within 180 seconds on $(koito_env_host):$(koito_env_port). Check: journalctl -u koito"
  exit 1
fi
msg_ok "Koito health probe passed"

case "$(koito_env_host)" in
127.* | localhost)
  msg_info "Note: Koito binds loopback ($(koito_env_host):$(koito_env_port)) in plain HTTP. For LAN or public use set KOITO_BIND_ADDR/KOITO_LISTEN_PORT in ${KOITO_ENV_FILE}, put a TLS reverse proxy in front (the packaged Go server has no TLS listener), and restart: systemctl restart koito."
  ;;
*)
  msg_info "Warning: Koito binds $(koito_env_host):$(koito_env_port) in plain HTTP (the packaged Go server has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: on first start Koito logs the created admin credentials to journalctl -u koito. Sign in with the generated password, change it in the web UI (or run koito reset-password, which sets and prints a random password once), and restrict/rotate the journal entry. Outbound metadata/cover-art lookups use MusicBrainz/Cover Art Archive/Deezer over HTTPS unless disabled in the env file."

motd_ssh
customize
cleanup_lxc
