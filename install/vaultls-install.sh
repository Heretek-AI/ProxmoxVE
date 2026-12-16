#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/7ritn/VaulTLS

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# VaulTLS settings. All values can be preset for unattended installs.
#   VAULTLS_VERSION    Tap package version (default: 1.4.1, the version
#                      pinned by homebrew-tap Formula/vaultls.rb). Must
#                      be an exact version: the per-package release
#                      manifest is releases-shaped, so "latest"
#                      resolution fails closed.
#   VAULTLS_HOST       Listen address written to the env file as
#                      VAULTLS_HOST (default: var_vaultls_host from the
#                      ct script, else 127.0.0.1, the tap formula
#                      service bind. Set 0.0.0.0 or a LAN IPv4 address
#                      only behind a TLS reverse proxy: the nginx
#                      frontend speaks plain HTTP.)
#   VAULTLS_PORT       Listen port (default: var_vaultls_port from the
#                      ct script, else 18063, the tap registry port;
#                      upstream's container maps frontend 80)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the
#                      only arch the standalone pipeline publishes for
#                      this Linux-only package)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package vaultls-latest rolling release)
# The tap package is a self-locating launcher (nginx frontend plus the
# Rust/Rocket backend and built Vue UI) with the backend requiring the
# openssl@3 runtime libraries; nginx, openssl, jq, python3 and zstd are
# provisioned in this container. State (database.db3, settings.json,
# ca/, crl/, krl/) lives outside the versioned tap keg under
# /opt/vaultls/var/vaultls (mode 0700) because settings.json can hold
# OIDC/mail secrets saved in the web UI. VAULTLS_API_SECRET is
# generated once into the mode-0600 per-service env file and never
# regenerated over an existing env file: the backend refuses to start
# without it, and a new secret may invalidate existing sessions. The
# tap formula ships no editable config sample: the launcher renders
# nginx.conf under VAULTLS_VAR/run/nginx on each start and the backend
# creates settings.json/database.db3 on first setup, so the env file is
# the editable operator configuration.
VAULTLS_VERSION="${VAULTLS_VERSION:-1.4.1}"
VAULTLS_HOST="${VAULTLS_HOST:-${var_vaultls_host:-127.0.0.1}}"
VAULTLS_PORT="${VAULTLS_PORT:-${var_vaultls_port:-18063}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services vaultls.env). It
# holds the generated API secret, so it is mode 0600.
VAULTLS_ENV_FILE="/opt/vaultls/vaultls.env"
VAULTLS_STATE_DIR="/opt/vaultls/var/vaultls"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
vaultls_host_valid() {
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

vaultls_port_valid() {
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

if ! vaultls_port_valid VAULTLS_PORT "$VAULTLS_PORT"; then
  exit 1
fi
if ! vaultls_host_valid "$VAULTLS_HOST"; then
  msg_error "Invalid VAULTLS_HOST value: $VAULTLS_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$VAULTLS_VERSION" == "latest" || ! "$VAULTLS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$VAULTLS_VERSION" == *".."* ]]; then
  msg_error "Invalid VAULTLS_VERSION value: $VAULTLS_VERSION (expected an exact version such as 1.4.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
vaultls_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$VAULTLS_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
vaultls_config_host() {
  local host=""
  if [[ -s "$VAULTLS_ENV_FILE" ]]; then
    host="$(vaultls_env_value VAULTLS_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="${VAULTLS_HOST:-127.0.0.1}"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

vaultls_config_port() {
  local port="" default_port="${VAULTLS_PORT:-18063}"
  if [[ -s "$VAULTLS_ENV_FILE" ]]; then
    port="$(vaultls_env_value VAULTLS_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$default_port"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$default_port"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
vaultls_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream version route. GET
# /api/server/version exercises the nginx frontend and its /api/ proxy
# to the Rust backend and answers HTTP 200 with a non-empty body (the
# body reports upstream's compiled-in v1.4.0 at the v1.4.1 tag).
vaultls_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && -n "$body" ]]
}

vaultls_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(vaultls_probe_host "$(vaultls_config_host)")"
  port="$(vaultls_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/server/version"
    ;;
  *)
    probe_url="${probe_host}:${port}/api/server/version"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if vaultls_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Print VAULTLS_NGINX from the packaged launcher (resolving the keg's
# bin symlink first). Returns non-zero when the launcher is missing or
# does not define it.
vaultls_launcher_nginx() {
  local launcher="$1" resolved=""
  resolved="$(readlink -f -- "$launcher" 2>/dev/null || true)"
  if [[ -z "$resolved" || ! -f "$resolved" ]]; then
    return 1
  fi
  sed -n 's/^VAULTLS_NGINX="\(.*\)"$/\1/p' "$resolved" | head -n 1
}

# A standalone launcher relocated for a Linux LXC points at "nginx" on
# PATH (or another runtime that exists on this host); an absolute
# Homebrew opt-bin path that does not exist here would only fail after
# the unit is enabled.
vaultls_nginx_runtime_ok() {
  local runtime="$1"
  case "$runtime" in
  '')
    return 1
    ;;
  /*)
    [[ -x "$runtime" ]]
    ;;
  *)
    command -v "$runtime" >/dev/null 2>&1
    ;;
  esac
}

# Write the initial service environment once. Values reaching printf
# are validated above or generated base64, so none can be a format
# directive problem; the caller never prints the secret.
vaultls_write_env_file() {
  local api_secret="$1"
  (
    umask 077
    {
      printf '# VaulTLS service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart vaultls\n'
      printf '# VAULTLS_API_SECRET is generated at install time; the backend\n'
      printf '# refuses to start without it. Keep this file private and back it\n'
      printf '# up together with %s. Rotating it may invalidate sessions.\n' "$VAULTLS_STATE_DIR"
      printf 'VAULTLS_API_SECRET=%s\n' "$api_secret"
      printf '# Plain-HTTP bind; loopback by default (the tap formula service bind).\n'
      printf '# Put a TLS reverse proxy in front for LAN or public use and set\n'
      printf '# VAULTLS_INSECURE=false so auth cookies stay Secure.\n'
      printf 'VAULTLS_HOST=%s\n' "$VAULTLS_HOST"
      printf 'VAULTLS_PORT=%s\n' "$VAULTLS_PORT"
      printf 'VAULTLS_INSECURE=true\n'
      printf '# State (database.db3, settings.json, ca/, crl/, krl/) outside the\n'
      printf '# versioned tap keg, mode 0700; preserves certificates across updates.\n'
      printf 'VAULTLS_VAR=%s\n' "$VAULTLS_STATE_DIR"
    } >"$VAULTLS_ENV_FILE"
  )
  chmod 600 "$VAULTLS_ENV_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl \
  python3 \
  zstd
msg_ok "Installed Dependencies"

# The packaged launcher runs nginx directly with its own generated
# config; disable Debian's default site (all-interfaces port 80) so only
# the loopback VaulTLS listener stays open.
systemctl disable --now nginx >/dev/null 2>&1 || true

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (vaultls-latest / vaultls-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# vaultls standalone artifact is published this fails closed and
# activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/vaultls-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing VaulTLS from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,"releases":{"1.4.1":
# {"linux-x86_64":{...}}}}), so resolving "latest" finds no entry and
# fails closed. Keep the pin in step with homebrew-tap Formula/vaultls.rb
# (and pkg/packages.json once the standalone entry is registered).
if ! tap_pkg_install vaultls "$VAULTLS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of vaultls failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=vaultls); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/vaultls/current/bin/vaultls ]]; then
  msg_error "Tap package activated but /opt/vaultls/current/bin/vaultls is missing or not executable."
  exit 1
fi
ln -sf /opt/vaultls/current/bin/vaultls /usr/local/bin/vaultls
msg_ok "Installed VaulTLS from the tap ($(/opt/vaultls/current/bin/vaultls --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its nginx path. In a standalone package relocated
# for a Linux LXC that is "nginx" from PATH (the phanpy/mermaid pattern);
# an absolute path that does not exist here means the package was not
# relocated for standalone hosts. Fail closed instead of enabling a
# service that cannot start.
vaultls_launcher_nginx_path="$(vaultls_launcher_nginx /opt/vaultls/current/bin/vaultls || true)"
if [[ -z "$vaultls_launcher_nginx_path" ]]; then
  msg_error "VaulTLS launcher is missing VAULTLS_NGINX; refusing to enable a dead service."
  exit 1
fi
if ! vaultls_nginx_runtime_ok "$vaultls_launcher_nginx_path"; then
  msg_error "VaulTLS launcher points at nginx runtime '${vaultls_launcher_nginx_path}' which is not available on this host; the standalone package is not relocated for Linux LXC hosts yet. Refusing to enable a dead service."
  exit 1
fi
unset vaultls_launcher_nginx_path

msg_info "Creating VaulTLS state directory"
(
  umask 077
  mkdir -p "$VAULTLS_STATE_DIR" "$VAULTLS_STATE_DIR/ca" "$VAULTLS_STATE_DIR/crl" "$VAULTLS_STATE_DIR/krl"
)
chmod 700 "$VAULTLS_STATE_DIR"
msg_ok "Created state directory ${VAULTLS_STATE_DIR} (mode 0700)"

msg_info "Seeding VaulTLS service environment"
mkdir -p "$(dirname "$VAULTLS_ENV_FILE")"
if [[ -s "$VAULTLS_ENV_FILE" ]]; then
  # Never regenerate the API secret over an existing env file: the
  # backend and its state agree on the stored secret, and replacing it
  # can invalidate existing sessions.
  msg_info "Existing ${VAULTLS_ENV_FILE} preserved; VAULTLS_API_SECRET not regenerated"
else
  vaultls_api_secret="$(openssl rand -base64 32 | tr -d '\n')"
  if [[ -z "$vaultls_api_secret" ]]; then
    msg_error "Failed to generate VAULTLS_API_SECRET with openssl; refusing to write an unusable env file"
    exit 1
  fi
  vaultls_write_env_file "$vaultls_api_secret"
  unset vaultls_api_secret
  msg_ok "Generated VaulTLS API secret into ${VAULTLS_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$VAULTLS_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/vaultls.service
[Unit]
Description=VaulTLS mTLS certificate manager (nginx frontend + Rust backend)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${VAULTLS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/vaultls
WorkingDirectory=/opt/vaultls
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q vaultls
systemctl restart vaultls
msg_ok "Created Service"

msg_info "Waiting for VaulTLS health probe"
if ! vaultls_wait_for_health; then
  msg_error "VaulTLS did not pass the /api/server/version probe within 120 seconds on $(vaultls_config_host):$(vaultls_config_port). Check: journalctl -u vaultls"
  exit 1
fi
msg_ok "VaulTLS health probe passed"

case "$(vaultls_config_host)" in
127.* | localhost)
  msg_info "Note: VaulTLS binds loopback ($(vaultls_config_host):$(vaultls_config_port)) in plain HTTP. For LAN or public use put a TLS reverse proxy in front of the bind, set VAULTLS_INSECURE=false in ${VAULTLS_ENV_FILE} so cookies stay Secure, and restart: systemctl restart vaultls."
  ;;
*)
  msg_info "Warning: VaulTLS binds $(vaultls_config_host):$(vaultls_config_port) in plain HTTP (the nginx frontend has no TLS listener configured). Do not expose it raw to the internet; set VAULTLS_INSECURE=false behind your TLS reverse proxy and/or restrict the bind to a trusted network."
  ;;
esac
msg_info "Note: complete the first-run web setup at the VaulTLS UI (upstream creates the initial TLS CA and the first admin account during setup); there are no default credentials. State lives under ${VAULTLS_STATE_DIR} (mode 0700) and the generated VAULTLS_API_SECRET lives only in ${VAULTLS_ENV_FILE} (mode 0600); back both up and never print or rotate them casually."
msg_info "Note: /api/server/version reports upstream's compiled-in v1.4.0 at the v1.4.1 tag; /opt/vaultls/current/bin/vaultls --version (and the tap package) is 1.4.1. Updates run tap_pkg_update with the exact pinned version ${VAULTLS_VERSION} because the per-package release manifest is releases-shaped; bump the pin when a newer tap build is published. Backend API port 3737 stays loopback-only behind nginx."

motd_ssh
customize
cleanup_lxc
