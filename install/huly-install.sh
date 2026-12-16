#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hcengineering/huly-selfhost

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Huly settings. All values can be preset for unattended installs.
#   HULY_VERSION       Tap package version (default: 0.7.242, the version
#                      pinned by homebrew-tap Formula/huly.rb and
#                      pkg/packages.json; upstream selfhost tag v0.7.242)
#   HULY_HOST          Compose nginx bind address (default: var_huly_host
#                      from the ct script, else 127.0.0.1, the tap formula
#                      loopback bind; set 0.0.0.0 or a LAN address only
#                      behind a TLS reverse proxy: nginx speaks plain HTTP)
#   HULY_PORT          Compose nginx bind port (default: var_huly_port from
#                      the ct script, else 18119, the tap registry port;
#                      upstream's sample defaults to 8080)
#   HULY_HOST_ADDRESS  Public origin host[:port] baked into Huly URLs
#                      (default: var_huly_host_address from the ct script,
#                      else localhost:<port>; for public use preset your
#                      domain such as huly.example.com and set SECURE=true
#                      in the env file behind a TLS reverse proxy)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the only
#                      arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE   Tap release base override (default: the per-package
#                      huly-latest rolling release)
# The tap package is a script-only text-keg wrapper over upstream
# hcengineering/huly-selfhost v0.7.242's 13-service Docker Compose stack
# (nginx, CockroachDB, Redpanda, MinIO, Elasticsearch, rekoni, transactor,
# collaborator, account, workspace, front, fulltext, stats). Upstream
# publishes no native binary, so Docker Engine with Compose v2 is
# provisioned here via the core setup_docker helper; the launcher drives
# docker compose. Secrets (SECRET, CR_USER_PASSWORD, REDPANDA_ADMIN_PWD)
# are generated once into the mode-0600 per-instance env file outside the
# versioned tap keg and never regenerated over an existing file; values are
# never printed. No application account is seeded: upstream leaves sign-up
# enabled by default, so create the first account in the web UI promptly.
HULY_VERSION="${HULY_VERSION:-0.7.242}"
HULY_HOST="${HULY_HOST:-${var_huly_host:-127.0.0.1}}"
HULY_PORT="${HULY_PORT:-${var_huly_port:-18119}}"
HULY_HOST_ADDRESS="${HULY_HOST_ADDRESS:-${var_huly_host_address:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
HULY_STATE_DIR="/opt/huly"
HULY_ENV_FILE="${HULY_STATE_DIR}/huly.env"
HULY_CREDS_FILE="/root/huly-credentials.txt"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the Compose env file.
huly_host_valid() {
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

huly_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

huly_host_address_valid() {
  local value="$1"
  if [[ "$value" == *..* ]]; then
    return 1
  fi
  [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]
}

if ! huly_port_valid "$HULY_PORT"; then
  msg_error "Invalid HULY_PORT value: $HULY_PORT (expected 1-65535)"
  exit 1
fi
if ! huly_host_valid "$HULY_HOST"; then
  msg_error "Invalid HULY_HOST value: $HULY_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$HULY_VERSION" == "latest" || ! "$HULY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$HULY_VERSION" == *".."* ]]; then
  msg_error "Invalid HULY_VERSION value: $HULY_VERSION (expected an exact version such as 0.7.242)"
  exit 1
fi
if [[ -z "$HULY_HOST_ADDRESS" ]]; then
  HULY_HOST_ADDRESS="localhost:${HULY_PORT}"
fi
if ! huly_host_address_valid "$HULY_HOST_ADDRESS"; then
  msg_error "Invalid HULY_HOST_ADDRESS value: $HULY_HOST_ADDRESS (expected a bare host or host:port such as huly.example.com or localhost:18119, no scheme or path)"
  exit 1
fi

# Read one KEY from the per-instance env file without printing secrets.
huly_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HULY_ENV_FILE" 2>/dev/null | tail -n 1
}

# HTTP_BIND/HTTP_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
huly_config_host() {
  local host=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    host="$(huly_env_value HTTP_BIND)"
  fi
  if ! huly_host_valid "$host"; then
    host="$HULY_HOST"
  fi
  if ! huly_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

huly_config_port() {
  local port=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    port="$(huly_env_value HTTP_PORT)"
  fi
  if ! huly_port_valid "$port"; then
    port="$HULY_PORT"
  fi
  if ! huly_port_valid "$port"; then
    port="18119"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
huly_probe_host() {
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

# One bounded probe of the compose nginx front. Once Huly is serving, GET /
# answers an HTTP 2xx (the front login/UI page) or a 3xx redirect. Nginx
# answers 502/503 while the front container is still starting, so only 2xx
# and 3xx pass; every other result keeps the loop going until the deadline.
huly_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' \
    --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' \
    "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2[0-9][0-9] | 3[0-9][0-9])
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

huly_wait_for_health() {
  local host port probe_host deadline probe_url
  host="$(huly_config_host)"
  port="$(huly_config_port)"
  probe_host="$(huly_probe_host "$host")"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if huly_health_once "$probe_url"; then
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
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Docker Engine"
if ! setup_docker; then
  msg_error "Failed to install Docker Engine via setup_docker"
  exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Compose v2 plugin is not available (docker compose failed); refusing to enable Huly"
  exit 1
fi
msg_ok "Installed Docker Engine ($(docker --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (huly-latest / huly-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# huly standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/huly-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Huly from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.7.242":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json and Formula/huly.rb.
if ! tap_pkg_install huly "$HULY_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of huly failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=huly); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/huly/current/bin/huly ]]; then
  msg_error "Tap package activated but /opt/huly/current/bin/huly is missing or not executable."
  exit 1
fi
ln -sf /opt/huly/current/bin/huly /usr/local/bin/huly
msg_ok "Installed Huly from the tap ($(huly --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Huly service environment"
if [[ -s "$HULY_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new SECRET or
  # database password breaks existing CockroachDB/MinIO/Huly state.
  msg_info "Existing ${HULY_ENV_FILE} preserved; secrets not regenerated"
else
  huly_secret="$(openssl rand -hex 32)"
  huly_cr_password="$(openssl rand -hex 32)"
  huly_rp_password="$(openssl rand -hex 32)"
  mkdir -p "$HULY_STATE_DIR"
  (
    umask 077
    {
      printf '# Huly per-instance environment (Docker Compose --env-file, mode 0600).\n'
      printf '# Generated once at install time; edit deliberately and restart.\n'
      printf '# SECRET, CR_USER_PASSWORD and REDPANDA_ADMIN_PWD protect all\n'
      printf '# application state; preserve this file with the Docker volumes.\n'
      printf '# HULY_VERSION is exported by the huly launcher from the\n'
      printf '# installed package (v%s) so images match the pinned release.\n' "$HULY_VERSION"
      printf 'DOCKER_NAME=huly_v7\n'
      printf 'HOST_ADDRESS=%s\n' "$HULY_HOST_ADDRESS"
      printf 'SECURE=\n'
      printf 'HTTP_BIND=%s\n' "$HULY_HOST"
      printf 'HTTP_PORT=%s\n' "$HULY_PORT"
      printf 'TITLE=Huly Self Host\n'
      printf 'DEFAULT_LANGUAGE=en\n'
      printf 'LAST_NAME_FIRST=true\n'
      printf 'CR_DATABASE=defaultdb\n'
      printf 'CR_USERNAME=selfhost\n'
      printf 'CR_USER_PASSWORD=%s\n' "$huly_cr_password"
      printf 'CR_DB_URL=postgres://selfhost:%s@cockroach:26257/defaultdb\n' "$huly_cr_password"
      printf 'REDPANDA_ADMIN_USER=superadmin\n'
      printf 'REDPANDA_ADMIN_PWD=%s\n' "$huly_rp_password"
      printf '# Optional absolute host paths; empty selects Docker named volumes\n'
      printf '# (huly_v7_elastic, huly_v7_files, huly_v7_cr_data, huly_v7_cr_certs, huly_v7_redpanda).\n'
      printf 'VOLUME_ELASTIC_PATH=\n'
      printf 'VOLUME_FILES_PATH=\n'
      printf 'VOLUME_CR_DATA_PATH=\n'
      printf 'VOLUME_CR_CERTS_PATH=\n'
      printf 'VOLUME_REDPANDA_PATH=\n'
      printf 'SECRET=%s\n' "$huly_secret"
    } >"$HULY_ENV_FILE"
  )
  unset huly_secret huly_cr_password huly_rp_password
  msg_ok "Generated Huly secrets into ${HULY_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$HULY_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and written
# without ever being printed to the terminal or journal.
if [[ ! -s "$HULY_CREDS_FILE" ]]; then
  ops_cr_password="$(huly_env_value CR_USER_PASSWORD)"
  ops_rp_password="$(huly_env_value REDPANDA_ADMIN_PWD)"
  ops_secret="$(huly_env_value SECRET)"
  ops_db_url="$(huly_env_value CR_DB_URL)"
  ops_host="$(huly_config_host)"
  ops_port="$(huly_config_port)"
  ops_host_address="$(huly_env_value HOST_ADDRESS)"
  (
    umask 077
    {
      printf '# Huly operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$HULY_ENV_FILE"
      printf 'HOST_ADDRESS=%s\n' "$ops_host_address"
      printf 'HTTP_BIND=%s\n' "$ops_host"
      printf 'HTTP_PORT=%s\n' "$ops_port"
      printf 'CR_DB_URL=%s\n' "$ops_db_url"
      printf 'CR_USER_PASSWORD=%s\n' "$ops_cr_password"
      printf 'REDPANDA_ADMIN_PWD=%s\n' "$ops_rp_password"
      printf 'SECRET=%s\n' "$ops_secret"
      printf '# No default application login is seeded: sign up in the UI promptly.\n'
    } >"$HULY_CREDS_FILE"
  )
  unset ops_cr_password ops_rp_password ops_secret ops_db_url ops_host ops_port ops_host_address
  msg_ok "Wrote operator credentials to ${HULY_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$HULY_CREDS_FILE"

msg_info "Preparing Huly runtime files"
if ! HULY_VAR="$HULY_STATE_DIR" HULY_ENV_FILE="$HULY_ENV_FILE" /usr/local/bin/huly init; then
  msg_error "huly init failed while materializing compose.yml/.huly.nginx from the tap package"
  exit 1
fi
msg_ok "Prepared Huly runtime files"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/huly.service
[Unit]
Description=Huly all-in-one team workspace (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=simple
Environment=HULY_VAR=/opt/huly
Environment=HULY_ENV_FILE=/opt/huly/huly.env
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/huly up
ExecStop=/usr/local/bin/huly down --remove-orphans
WorkingDirectory=/opt/huly
Restart=on-failure
RestartSec=10
TimeoutStopSec=120
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q huly
systemctl restart huly
msg_ok "Created Service"

msg_info "Waiting for Huly health probe"
if ! huly_wait_for_health; then
  msg_error "Huly did not pass the HTTP / probe within 600 seconds on $(huly_config_host):$(huly_config_port). Check: journalctl -u huly and docker compose logs in /opt/huly"
  exit 1
fi
msg_ok "Huly health probe passed"

case "$(huly_config_host)" in
127.* | localhost)
  msg_info "Note: Huly binds loopback ($(huly_config_host):$(huly_config_port)) in plain HTTP. For LAN or public use edit HTTP_BIND/HTTP_PORT/HOST_ADDRESS (and SECURE=true behind HTTPS) in ${HULY_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart huly"
  ;;
*)
  msg_info "Warning: Huly binds $(huly_config_host):$(huly_config_port) in plain HTTP (the packaged nginx container has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$HULY_HOST_ADDRESS" == "localhost:${HULY_PORT}" ]]; then
  msg_info "Note: HOST_ADDRESS is the loopback default ${HULY_HOST_ADDRESS}; for real users set HOST_ADDRESS to your public origin (e.g. huly.example.com) in ${HULY_ENV_FILE} and restart huly."
fi
msg_info "Note: Huly has no default application account. Upstream leaves sign-up enabled; open the UI and create the first account promptly, then disable public sign-up if needed (see upstream README's DISABLE_SIGNUP setting). Secrets and operator copy: ${HULY_ENV_FILE} and ${HULY_CREDS_FILE} (mode 0600, never printed)."
msg_info "Note: Data lives in Docker named volumes (huly_v7_elastic, huly_v7_files, huly_v7_cr_data, huly_v7_cr_certs, huly_v7_redpanda) unless VOLUME_*_PATH is set. Upstream warns that its shipped CockroachDB/Redpanda settings are not production-ready, and its services use hardcoded internal MinIO credentials on the private Compose network. Licence: EPL-2.0."

motd_ssh
customize
cleanup_lxc
