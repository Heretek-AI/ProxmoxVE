#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/metabrainz/musicbrainz-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MusicBrainz Server settings. All values can be preset for unattended installs.
#   MUSICBRAINZ_SERVER_VERSION  Tap package version (default: 2026-12-03.0,
#                               the version pinned by homebrew-tap
#                               pkg/packages.json and its formula). Keep the
#                               pin in step with the tap package; see the
#                               releases-shaped manifest note at
#                               tap_pkg_install below.
#   MUSICBRAINZ_SERVER_HOST     Published bind address written to the env
#                               file as MUSICBRAINZ_BIND_HOST (default:
#                               var_musicbrainz_server_host from the ct
#                               script, else 127.0.0.1, the tap formula
#                               service bind. Set 0.0.0.0 or a LAN address
#                               only behind a TLS reverse proxy: the server
#                               speaks plain HTTP behind Docker's port map.)
#   MUSICBRAINZ_SERVER_PORT     Published port (default: var_musicbrainz_server_port
#                               from the ct script, else 18125, the tap
#                               registry port; upstream's Docker default is
#                               host port 5000 -> container port 5000)
#   MUSICBRAINZ_SERVER_PUBLIC_HOST  Canonical hostname written to the env
#                               file as MUSICBRAINZ_PUBLIC_HOST for generated
#                               URLs (default: var_musicbrainz_server_public_host
#                               from the ct script, else the bind host, or
#                               127.0.0.1 when the bind is 0.0.0.0/localhost)
#   TAP_ARCH                    Tap package arch (default: linux-x86_64, the
#                               only arch the standalone pipeline publishes
#                               for this package)
#   TAP_RELEASE_BASE            Tap release base override (default: the
#                               per-package musicbrainz-server-latest rolling
#                               release)
# The tap package is a text-only Docker Compose wrapper around upstream
# metabrainz/musicbrainz-docker v-2026-12-03.0: it ships the compose files,
# build contexts and a launcher (no ELF, no Perl/PostgreSQL/Solr/Valkey
# runtime). Docker Engine with the Compose v2 plugin is provisioned in this
# container via the core setup_docker helper, mirroring upstream's documented
# docker.io + docker-compose-v2 install; the stack then pulls/builds the
# pinned official images (musicbrainz-docker-musicbrainz, musicbrainz-docker-db
# 18, mb-solr 4.1.0, metabrainz/python 3.13, valkey 9) and runs PostgreSQL 18,
# Valkey 9, Solr and the indexer as containers in the same LXC. Default mode
# is upstream standalone sample mode; the installer runs the upstream
# createdb.sh -sample import (small download from data.metabrainz.org) once
# before enabling the service so the root page probe can pass. The PostgreSQL
# password is generated once (openssl rand -hex 32) into the mode-0600 env
# file and the operator copy and never regenerated over an existing env file.
MUSICBRAINZ_SERVER_VERSION="${MUSICBRAINZ_SERVER_VERSION:-2026-12-03.0}"
MUSICBRAINZ_SERVER_HOST="${MUSICBRAINZ_SERVER_HOST:-${var_musicbrainz_server_host:-127.0.0.1}}"
MUSICBRAINZ_SERVER_PORT="${MUSICBRAINZ_SERVER_PORT:-${var_musicbrainz_server_port:-18125}}"
MUSICBRAINZ_SERVER_PUBLIC_HOST="${MUSICBRAINZ_SERVER_PUBLIC_HOST:-${var_musicbrainz_server_public_host:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the standalone
# analogue of the formula's var/musicbrainz-server/musicbrainz-server.env).
# It holds the generated PostgreSQL password, so it is mode 0600.
MUSICBRAINZ_SERVER_ENV_FILE="/opt/musicbrainz-server/musicbrainz-server.env"
MUSICBRAINZ_SERVER_VAR_DIR="/opt/musicbrainz-server/var"
MUSICBRAINZ_SERVER_CREDS_FILE="/root/musicbrainz-server-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file; Docker's short port syntax also
# requires an IP address, and localhost is normalized by the launcher.
musicbrainz_server_host_valid() {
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

musicbrainz_server_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: ${port}"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): ${port}"
    return 1
  fi
  return 0
}

# Bare public hostname or IPv4 address (no scheme, path or port).
musicbrainz_server_public_host_valid() {
  local host="$1"
  if musicbrainz_server_host_valid "$host"; then
    return 0
  fi
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

if ! musicbrainz_server_port_valid MUSICBRAINZ_SERVER_PORT "$MUSICBRAINZ_SERVER_PORT"; then
  exit 1
fi
if ! musicbrainz_server_host_valid "$MUSICBRAINZ_SERVER_HOST"; then
  msg_error "Invalid MUSICBRAINZ_SERVER_HOST value: $MUSICBRAINZ_SERVER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MUSICBRAINZ_SERVER_VERSION" == "latest" || ! "$MUSICBRAINZ_SERVER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MUSICBRAINZ_SERVER_VERSION" == *".."* ]]; then
  msg_error "Invalid MUSICBRAINZ_SERVER_VERSION value: $MUSICBRAINZ_SERVER_VERSION (expected an exact version such as 2026-12-03.0)"
  exit 1
fi
if [[ -z "$MUSICBRAINZ_SERVER_PUBLIC_HOST" ]]; then
  case "$MUSICBRAINZ_SERVER_HOST" in
  0.0.0.0 | localhost)
    MUSICBRAINZ_SERVER_PUBLIC_HOST="127.0.0.1"
    ;;
  *)
    MUSICBRAINZ_SERVER_PUBLIC_HOST="$MUSICBRAINZ_SERVER_HOST"
    ;;
  esac
fi
if ! musicbrainz_server_public_host_valid "$MUSICBRAINZ_SERVER_PUBLIC_HOST"; then
  msg_error "Invalid MUSICBRAINZ_SERVER_PUBLIC_HOST value: $MUSICBRAINZ_SERVER_PUBLIC_HOST (expected a bare host name or IP, no scheme or path)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
musicbrainz_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MUSICBRAINZ_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind/port from the env file (operator-editable after install), falling
# back to the validated install-time values.
musicbrainz_server_config_host() {
  local host=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    host="$(musicbrainz_server_env_value MUSICBRAINZ_BIND_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MUSICBRAINZ_SERVER_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

musicbrainz_server_config_port() {
  local port=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    port="$(musicbrainz_server_env_value MUSICBRAINZ_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MUSICBRAINZ_SERVER_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MUSICBRAINZ_SERVER_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
musicbrainz_server_probe_host() {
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

# One bounded probe of the MusicBrainz root page. Upstream serves the
# site at http://<host>:<port> (container port 5000 mapped to the tap
# host port); the rendered HTML title includes "MusicBrainz" once the
# sample database and server are up. The probe checks both HTTP 200 and
# the MusicBrainz body token.
musicbrainz_server_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 10 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *MusicBrainz* ]]
}

musicbrainz_server_wait_for_health() {
  local bind port host deadline probe_url
  bind="$(musicbrainz_server_config_host)"
  port="$(musicbrainz_server_config_port)"
  host="$(musicbrainz_server_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to plain
    # HTTP); never build an http:// literal with a variable remote host.
    probe_url="${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if musicbrainz_server_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the editable mode-0600 env file with the install-time bind/port and
# generated PostgreSQL password. Only called when no env file exists; an
# existing env file (and its password) is never overwritten.
musicbrainz_server_seed_env() {
  local db_password="$1"
  mkdir -p "$MUSICBRAINZ_SERVER_VAR_DIR"
  chmod 700 "$MUSICBRAINZ_SERVER_VAR_DIR"
  (
    umask 077
    {
      printf '# MusicBrainz Server Docker Compose environment (mode 0600).\n'
      printf '# Written by install/musicbrainz-server-install.sh on first install.\n'
      printf '# Apply edits with: systemctl restart musicbrainz-server\n'
      printf '# This file holds the generated PostgreSQL password used by the\n'
      printf '# pinned upstream musicbrainz-docker stack via docker compose --env-file.\n'
      printf 'MUSICBRAINZ_BIND_HOST=%s\n' "$MUSICBRAINZ_SERVER_HOST"
      printf 'MUSICBRAINZ_PORT=%s\n' "$MUSICBRAINZ_SERVER_PORT"
      printf 'MUSICBRAINZ_PUBLIC_HOST=%s\n' "$MUSICBRAINZ_SERVER_PUBLIC_HOST"
      printf '# Standalone sample mode is the wrapper default; set 0 only for an\n'
      printf '# operator-managed full mirror/import (not automated by this installer).\n'
      printf 'MUSICBRAINZ_STANDALONE_SERVER=1\n'
      printf 'MUSICBRAINZ_SERVER_PROCESSES=2\n'
      printf 'POSTGRES_USER=musicbrainz\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$db_password"
    } >"$MUSICBRAINZ_SERVER_ENV_FILE"
  )
  chmod 600 "$MUSICBRAINZ_SERVER_ENV_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; MusicBrainz Server needs Docker Engine with the Compose plugin"
  exit 1
fi
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Engine with the Compose v2 plugin is not available after setup_docker; refusing to enable a stack that cannot start."
  exit 1
fi
msg_ok "Installed Docker ($(docker --version 2>/dev/null || printf 'version unknown'))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (musicbrainz-server-latest / musicbrainz-server-<version>,
# never the repository-wide latest), so point tap-pkg at the per-package
# tag unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the musicbrainz-server standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/musicbrainz-server-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing MusicBrainz Server from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"2026-12-03.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install musicbrainz-server "$MUSICBRAINZ_SERVER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of musicbrainz-server failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=musicbrainz-server); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/musicbrainz-server/current/bin/musicbrainz-server ]]; then
  msg_error "Tap package activated but /opt/musicbrainz-server/current/bin/musicbrainz-server is missing or not executable."
  exit 1
fi
ln -sf /opt/musicbrainz-server/current/bin/musicbrainz-server /usr/local/bin/musicbrainz-server
msg_ok "Installed MusicBrainz Server from the tap ($(musicbrainz-server --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding MusicBrainz Server service environment and PostgreSQL password"
if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new PostgreSQL
  # password breaks the running PostgreSQL role and the matching containers'
  # credentials. The env file lives outside the versioned keg so updates
  # preserve it untouched.
  msg_info "Existing ${MUSICBRAINZ_SERVER_ENV_FILE} preserved; secrets not regenerated"
else
  musicbrainz_server_db_password="$(openssl rand -hex 32)"
  if [[ ! "$musicbrainz_server_db_password" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Failed to generate a 32-byte hex PostgreSQL password"
    exit 1
  fi
  # Pre-create the credentials file mode 0600 before writing the operator
  # copy so the generated password never lands in a world-readable file.
  (
    umask 077
    : >"$MUSICBRAINZ_SERVER_CREDS_FILE"
  )
  musicbrainz_server_seed_env "$musicbrainz_server_db_password"
  chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE"
  (
    umask 077
    {
      printf '# MusicBrainz Server operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can access PostgreSQL.\n'
      printf '# The same values live in %s (mode 0600).\n' "$MUSICBRAINZ_SERVER_ENV_FILE"
      printf 'POSTGRES_USER=musicbrainz\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$musicbrainz_server_db_password"
    } >"$MUSICBRAINZ_SERVER_CREDS_FILE"
  )
  unset musicbrainz_server_db_password
  chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE"
  msg_ok "Generated MusicBrainz Server PostgreSQL password into ${MUSICBRAINZ_SERVER_ENV_FILE} and ${MUSICBRAINZ_SERVER_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$MUSICBRAINZ_SERVER_ENV_FILE"
# If a preserved env file exists but the operator copy was removed, recreate
# the copy from the env file without printing the password.
if [[ ! -s "$MUSICBRAINZ_SERVER_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$MUSICBRAINZ_SERVER_CREDS_FILE"
  )
  ops_db_password="$(musicbrainz_server_env_value POSTGRES_PASSWORD)"
  if [[ -n "$ops_db_password" ]]; then
    (
      umask 077
      {
        printf '# MusicBrainz Server operator credentials (generated at install time, mode 0600).\n'
        printf '# The same values live in %s (mode 0600).\n' "$MUSICBRAINZ_SERVER_ENV_FILE"
        printf 'POSTGRES_USER=musicbrainz\n'
        printf 'POSTGRES_PASSWORD=%s\n' "$ops_db_password"
      } >"$MUSICBRAINZ_SERVER_CREDS_FILE"
    )
  fi
  unset ops_db_password
  chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE"
fi
chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE" 2>/dev/null || true

msg_info "Building pinned MusicBrainz Server stack images (Docker Compose)"
# The launcher defaults to docker compose build over the packaged stack:
# it pulls the pinned upstream base images listed in the formula and builds
# the thin local wrapper images (db, musicbrainz, indexer, search). No
# container is started here other than the build.
if ! MUSICBRAINZ_SERVER_VAR="$MUSICBRAINZ_SERVER_VAR_DIR" MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE" /usr/local/bin/musicbrainz-server bootstrap; then
  msg_error "Building the pinned MusicBrainz Server stack images failed. Check that Docker is running and the pinned upstream registries are reachable; nothing was enabled."
  exit 1
fi
msg_ok "Built pinned MusicBrainz Server stack images"

msg_info "Loading MusicBrainz sample database (standalone mode)"
# Upstream requires the database to be populated before the website can
# render; standalone mode accepts the small sample dump. seed-sample is
# idempotent (it skips when the sample tables already exist) and never
# touches an operator-managed mirror database.
if ! MUSICBRAINZ_SERVER_VAR="$MUSICBRAINZ_SERVER_VAR_DIR" MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE" /usr/local/bin/musicbrainz-server seed-sample; then
  msg_error "Loading the MusicBrainz sample database failed. Ensure Docker is running and data.metabrainz.org is reachable, then re-run the installer (the import is idempotent). For an operator-managed full mirror, set MUSICBRAINZ_STANDALONE_SERVER=0 and import full dumps with upstream createdb.sh -fetch before enabling the service."
  exit 1
fi
msg_ok "Loaded MusicBrainz sample database"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/musicbrainz-server.service
[Unit]
Description=MusicBrainz Server (Docker Compose wrapper)
Documentation=https://github.com/metabrainz/musicbrainz-server
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
Environment=MUSICBRAINZ_SERVER_ENV_FILE=${MUSICBRAINZ_SERVER_ENV_FILE}
Environment=MUSICBRAINZ_SERVER_VAR=${MUSICBRAINZ_SERVER_VAR_DIR}
Environment=TAP_ARCH=${TAP_ARCH}
ExecStart=/usr/local/bin/musicbrainz-server serve
ExecStop=/usr/local/bin/musicbrainz-server down
WorkingDirectory=/opt/musicbrainz-server
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q musicbrainz-server
systemctl restart musicbrainz-server
msg_ok "Created Service"

msg_info "Waiting for MusicBrainz Server root page probe"
if ! musicbrainz_server_wait_for_health; then
  msg_error "MusicBrainz Server did not pass the root page probe within 300 seconds on $(musicbrainz_server_config_host):$(musicbrainz_server_config_port). Check: journalctl -u musicbrainz-server and docker compose logs."
  exit 1
fi
msg_ok "MusicBrainz Server root page probe passed"

case "$(musicbrainz_server_config_host)" in
127.* | localhost)
  msg_info "Note: MusicBrainz Server binds loopback ($(musicbrainz_server_config_host):$(musicbrainz_server_config_port)) in plain HTTP behind Docker's port mapping (MUSICBRAINZ_USE_PROXY=1). For LAN or public use set MUSICBRAINZ_BIND_HOST, MUSICBRAINZ_PORT and MUSICBRAINZ_PUBLIC_HOST in ${MUSICBRAINZ_SERVER_ENV_FILE}, put a TLS reverse proxy in front on the public hostname, and restart: systemctl restart musicbrainz-server."
  ;;
*)
  msg_info "Warning: MusicBrainz Server publishes $(musicbrainz_server_config_host):$(musicbrainz_server_config_port) in plain HTTP (no TLS listener in the container). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network, and set MUSICBRAINZ_PUBLIC_HOST to the public hostname."
  ;;
esac
msg_info "Note: standalone sample mode is active (MUSICBRAINZ_STANDALONE_SERVER=1); the installer loaded the upstream sample database. Full mirror mode with full dumps, replication token and schema upgrades is not automated by this installer, and search results stay empty until SIR reindexing (docker compose exec indexer python -m sir reindex) or Solr backup loading. Upstream recommends 16 threads/16 GB RAM/350 GB disk for a full indexed mirror (2 threads/4 GB/100 GB without search), and its compose reserves SOLR_HEAP=2g plus PostgreSQL shared_buffers=2048MB; size the LXC memory/disk accordingly."
msg_info "Note: PostgreSQL 18, Valkey 9, mb-solr 4.1.0 and the Search Index Rebuilder run as pinned upstream Docker containers inside this LXC; data persists in Docker named volumes under the musicbrainz-server Compose project. Back up ${MUSICBRAINZ_SERVER_ENV_FILE} together with those volumes."
msg_info "Note: MusicBrainz Server is GPL-2.0-or-later; MetaBrainz database terms apply. Upstream's full data dumps prompt for commercial/non-commercial use and commercial users are asked to support the MetaBrainz Foundation."

motd_ssh
customize
cleanup_lxc
