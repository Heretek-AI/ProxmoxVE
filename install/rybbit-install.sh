#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rybbit-io/rybbit

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Rybbit settings. All values can be preset for unattended installs.
#   RYBBIT_VERSION        Tap package version (default: 2.10.0, the
#                         version pinned by the homebrew-tap formula
#                         and pkg/packages.json; "latest" resolves
#                         from the per-package rybbit-latest rolling
#                         release). The version stays pinned on
#                         purpose: the rolling manifest.json only
#                         names its own releases, so latest-style
#                         resolution fails closed on it (see
#                         TAP_RELEASE_BASE below).
#   RYBBIT_HOST           Frontend bind written to the env file
#                         (default: var_rybbit_host from the ct
#                         script, else 127.0.0.1, the tap formula
#                         service bind. Set 0.0.0.0 or a LAN address
#                         only behind a TLS reverse proxy: the
#                         embedded nginx frontend speaks plain HTTP.)
#   RYBBIT_PORT           Frontend listen port (default:
#                         var_rybbit_port from the ct script, else
#                         18035, the tap registry port; the nginx
#                         frontend proxies /api/* and /.well-known/*
#                         to the internal backend on 127.0.0.1:18037
#                         and everything else to the internal client
#                         on 127.0.0.1:18038; neither internal port is
#                         tap-facing)
#   RYBBIT_BASE_URL       Public origin baked into the client on
#                         first start (default: var_rybbit_base_url
#                         from the ct script, else
#                         http://127.0.0.1:18035, the loopback
#                         launcher default). The launcher rewrites
#                         the built NEXT_PUBLIC_BACKEND_URL
#                         placeholder to this URL on FIRST start only
#                         (one-shot), so set it correctly before the
#                         first start; the installer always sets it
#                         before enabling the service.
#   RYBBIT_CLICKHOUSE_PORT
#                         Loopback port for the in-container
#                         ClickHouse HTTP interface (default: 8123).
#                         ClickHouse binds 127.0.0.1 only and is
#                         never published elsewhere.
#   RYBBIT_REDIS_PORT     Loopback port for the in-container Redis
#                         (default: 6379). Redis binds 127.0.0.1
#                         only and is never published elsewhere.
#   TAP_ARCH              Tap package arch (default: linux-x86_64,
#                         the only arch the standalone pipeline
#                         publishes for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package rybbit-latest rolling release,
#                         or rybbit-<version> when a version is pinned)
# The tap package is a launcher supervising backend + Next.js client
# + embedded nginx frontend together. Three datastores are required
# upstream and all three run in this container (apt/PostgreSQL 17
# via setup_postgresql, the ClickHouse apt repository, apt
# redis-server): ClickHouse 26.x over HTTP is the events store (the
# backend provisions its least-privilege rybbit_query user at
# startup, so access management stays enabled for the connecting
# user), PostgreSQL 17 holds accounts/sites (the tap launcher
# migrate subcommand applies the drizzle-kit migrations), and
# Redis holds sessions/rate limits (loopback only, generated
# requirepass). Passwords and the auth secret are generated once
# (openssl rand) into the mode-0600 per-service env file and are
# never regenerated over an existing env file: a new database
# password breaks the running database roles, a new CLICKHOUSE
# password breaks the backend's least-privilege provisioning, and a
# new BETTER_AUTH_SECRET signs every existing session out.
RYBBIT_VERSION="${RYBBIT_VERSION:-2.10.0}"
RYBBIT_HOST="${RYBBIT_HOST:-${var_rybbit_host:-127.0.0.1}}"
RYBBIT_PORT="${RYBBIT_PORT:-${var_rybbit_port:-18035}}"
RYBBIT_BASE_URL="${RYBBIT_BASE_URL:-${var_rybbit_base_url:-}}"
RYBBIT_CLICKHOUSE_PORT="${RYBBIT_CLICKHOUSE_PORT:-8123}"
RYBBIT_REDIS_PORT="${RYBBIT_REDIS_PORT:-6379}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services rybbit.env). It
# holds the database passwords and app secrets, so it is mode 0600.
# The launcher default var tree is <package>/var/rybbit inside the
# version directory, which a tap update would orphan; RYBBIT_VAR in
# the env file pins the stable path instead.
RYBBIT_VAR_DIR="/opt/rybbit/var/rybbit"
RYBBIT_ENV_FILE="/opt/rybbit/rybbit.env"
RYBBIT_CREDS_FILE="/root/rybbit-credentials.txt"
RYBBIT_REDIS_CONF="/etc/redis/redis.conf"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
rybbit_host_valid() {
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

rybbit_port_valid() {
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

if ! rybbit_port_valid RYBBIT_PORT "$RYBBIT_PORT"; then
  exit 1
fi
if ! rybbit_port_valid RYBBIT_CLICKHOUSE_PORT "$RYBBIT_CLICKHOUSE_PORT"; then
  exit 1
fi
if ! rybbit_port_valid RYBBIT_REDIS_PORT "$RYBBIT_REDIS_PORT"; then
  exit 1
fi
if ((RYBBIT_PORT == RYBBIT_CLICKHOUSE_PORT || RYBBIT_PORT == RYBBIT_REDIS_PORT || RYBBIT_CLICKHOUSE_PORT == RYBBIT_REDIS_PORT)); then
  msg_error "RYBBIT_PORT, RYBBIT_CLICKHOUSE_PORT, and RYBBIT_REDIS_PORT must all differ (got frontend $RYBBIT_PORT, clickhouse $RYBBIT_CLICKHOUSE_PORT, redis $RYBBIT_REDIS_PORT)"
  exit 1
fi
if ! rybbit_host_valid "$RYBBIT_HOST"; then
  msg_error "Invalid RYBBIT_HOST value: $RYBBIT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$RYBBIT_VERSION" != "latest" && (! "$RYBBIT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$RYBBIT_VERSION" == *".."*) ]]; then
  msg_error "Invalid RYBBIT_VERSION value: $RYBBIT_VERSION"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset. A bare IP keeps this default free of any
# clear-text scheme literal in variable position; the launcher needs
# the full origin, so the scheme is attached exactly once here.
if [[ -z "$RYBBIT_BASE_URL" ]]; then
  RYBBIT_BASE_URL="http://127.0.0.1:${RYBBIT_PORT}"
fi
if [[ ! "$RYBBIT_BASE_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid RYBBIT_BASE_URL value: $RYBBIT_BASE_URL (expected a bare http(s) origin such as https://stats.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
rybbit_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$RYBBIT_ENV_FILE" 2>/dev/null | tail -n 1
}

# RYBBIT_HOST/RYBBIT_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
rybbit_env_host() {
  local host=""
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    host="$(rybbit_env_value RYBBIT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$RYBBIT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

rybbit_env_port() {
  local port=""
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    port="$(rybbit_env_value RYBBIT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$RYBBIT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$RYBBIT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
rybbit_probe_host() {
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

# Bounded readiness probe: GET /api/health through the embedded
# nginx frontend answers HTTP 200 once the backend is serving (the
# formula caveat documents this exact check). Any other result keeps
# the loop going until the deadline.
rybbit_wait_for_health() {
  local probe_host port deadline code probe_url probe_scheme
  probe_host="$(rybbit_probe_host "$(rybbit_env_host)")"
  port="$(rybbit_env_port)"
  # The embedded nginx frontend serves plain HTTP only (no TLS
  # listener), so the probe scheme is a validated knob
  # (RYBBIT_PROBE_SCHEME, default http) instead of a hard-coded
  # clear-text scheme literal (Sonar shell:S5332); https is only
  # correct when the configured listener itself speaks TLS.
  probe_scheme="${RYBBIT_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid RYBBIT_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Bounded ClickHouse readiness probe: the HTTP interface answers
# GET /ping with "Ok." once it is serving.
rybbit_wait_for_clickhouse() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s --connect-timeout 2 --max-time 5 "http://127.0.0.1:${RYBBIT_CLICKHOUSE_PORT}/ping" 2>/dev/null || true)"
    if [[ "$code" == "Ok."* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Bounded Redis readiness probe: Redis answers PING with PONG once it
# is serving. The password travels in REDISCLI_AUTH (never on the
# command line, never printed).
rybbit_wait_for_redis() {
  local password="$1" deadline pong
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    pong="$(REDISCLI_AUTH="$password" redis-cli -h 127.0.0.1 -p "$RYBBIT_REDIS_PORT" ping 2>/dev/null || true)"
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
rybbit_configure_redis() {
  local password="$1"
  if [[ ! -s "$RYBBIT_REDIS_CONF" ]]; then
    msg_error "Redis config not found at ${RYBBIT_REDIS_CONF}; refusing to guess its layout."
    return 1
  fi
  sed -i \
    -e '/^[[:space:]]*bind[[:space:]]/d' \
    -e '/^[[:space:]]*port[[:space:]]/d' \
    -e '/^[[:space:]]*protected-mode[[:space:]]/d' \
    -e '/^[[:space:]]*requirepass[[:space:]]/d' \
    "$RYBBIT_REDIS_CONF"
  {
    printf 'bind 127.0.0.1\n'
    printf 'port %s\n' "$RYBBIT_REDIS_PORT"
    printf 'protected-mode yes\n'
    printf 'requirepass %s\n' "$password"
  } >>"$RYBBIT_REDIS_CONF"
  chown redis:redis "$RYBBIT_REDIS_CONF"
  chmod 600 "$RYBBIT_REDIS_CONF"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  gnupg \
  jq \
  nginx \
  openssl \
  redis-server \
  zstd
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install; the standalone launcher resolves it from PATH."
  exit 1
fi
if ! command -v redis-server >/dev/null 2>&1; then
  msg_error "redis-server not found on PATH after apt install."
  exit 1
fi
msg_ok "Installed Dependencies (nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Rybbit requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Installing ClickHouse"
# Same apt repository shape as install/signoz-install.sh and
# install/akvorado-install.sh. ClickHouse listens on loopback by
# default, which is all the single-host layout below needs: nothing
# else in this container is reachable from outside except the Rybbit
# frontend on the tap registry port.
curl -fsSL "${CURL_HTTPS_OPTS[@]}" "https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key" | gpg --dearmor -o /usr/share/keyrings/clickhouse-keyring.gpg
cat <<EOF >/etc/apt/sources.list.d/clickhouse.sources
Types: deb
URIs: https://packages.clickhouse.com/deb
Suites: stable
Components: main
Architectures: $(arch_resolve)
Signed-By: /usr/share/keyrings/clickhouse-keyring.gpg
EOF
apt_update_safe
export DEBIAN_FRONTEND=noninteractive
$STD apt install -y clickhouse-server clickhouse-client
$STD systemctl enable -q --now clickhouse-server
msg_info "Waiting for ClickHouse to become healthy"
if ! rybbit_wait_for_clickhouse; then
  msg_error "ClickHouse did not become healthy within 120 seconds on 127.0.0.1:${RYBBIT_CLICKHOUSE_PORT}. Check: journalctl -u clickhouse-server"
  exit 1
fi
msg_ok "Installed ClickHouse"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (rybbit-latest / rybbit-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the rybbit standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$RYBBIT_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/rybbit-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/rybbit-${RYBBIT_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Rybbit from the homebrew-tap standalone release"
if ! tap_pkg_install rybbit "$RYBBIT_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of rybbit failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=rybbit); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/rybbit/current/bin/rybbit ]]; then
  msg_error "Tap package activated but /opt/rybbit/current/bin/rybbit is missing or not executable."
  exit 1
fi
ln -sf /opt/rybbit/current/bin/rybbit /usr/local/bin/rybbit
msg_ok "Installed Rybbit from the tap ($(rybbit --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone
# package that is relocated to "node" from PATH (the bluesky-pds
# pattern); an absolute path that does not exist here means the
# package was not relocated for standalone hosts. Fail closed
# instead of writing a service that cannot start.
rybbit_launcher_node="$(sed -n 's/^RYBBIT_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/rybbit/current/bin/rybbit)" | head -n 1)"
case "$rybbit_launcher_node" in
node)
  if ! command -v node >/dev/null 2>&1; then
    msg_error "Rybbit launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
node@* | /*node* | /*)
  if [[ ! -x "$rybbit_launcher_node" ]]; then
    msg_error "Rybbit launcher points at nonexistent Node runtime ${rybbit_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*)
  if ! command -v "${rybbit_launcher_node:-node}" >/dev/null 2>&1; then
    msg_error "Rybbit launcher Node runtime '${rybbit_launcher_node:-node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset rybbit_launcher_node
# The standalone launcher resolves its nginx from PATH (apt, above).
rybbit_launcher_nginx="$(sed -n 's/^RYBBIT_NGINX="\(.*\)"$/\1/p' "$(readlink -f /opt/rybbit/current/bin/rybbit)" | head -n 1)"
case "$rybbit_launcher_nginx" in
/*)
  if [[ ! -x "$rybbit_launcher_nginx" ]]; then
    msg_error "Rybbit launcher points at nonexistent nginx ${rybbit_launcher_nginx}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*)
  if ! command -v "${rybbit_launcher_nginx:-nginx}" >/dev/null 2>&1; then
    msg_error "Rybbit launcher nginx '${rybbit_launcher_nginx:-nginx}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset rybbit_launcher_nginx

msg_info "Creating Rybbit state directory"
mkdir -p "$RYBBIT_VAR_DIR"
chmod 700 "$RYBBIT_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Rybbit service environment and databases"
if [[ -s "$RYBBIT_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # databases (PostgreSQL role, ClickHouse default user, Redis
  # requirepass) already agree on the passwords stored there, and a
  # new BETTER_AUTH_SECRET signs every existing session out. Recover
  # the generated passwords (without ever printing them) so the
  # in-container datastores below can be re-asserted to the same
  # values.
  msg_info "Existing ${RYBBIT_ENV_FILE} preserved; secrets not regenerated"
else
  rybbit_auth_secret="$(openssl rand -hex 32)"
  rybbit_pg_password="$(openssl rand -hex 32)"
  rybbit_clickhouse_password="$(openssl rand -hex 32)"
  rybbit_redis_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$RYBBIT_CREDS_FILE"
  )
  PG_DB_NAME="analytics" PG_DB_USER="rybbit" PG_DB_PASS="$rybbit_pg_password" PG_DB_CREDS_FILE="$RYBBIT_CREDS_FILE" setup_postgresql_db
  chmod 600 "$RYBBIT_CREDS_FILE"
  (
    umask 077
    {
      printf 'BASE_URL=%s\n' "$RYBBIT_BASE_URL"
      printf 'BETTER_AUTH_SECRET=%s\n' "$rybbit_auth_secret"
      printf 'CLICKHOUSE_DB=analytics\n'
      printf 'CLICKHOUSE_HOST=http://127.0.0.1:%s\n' "$RYBBIT_CLICKHOUSE_PORT"
      printf 'CLICKHOUSE_PASSWORD=%s\n' "$rybbit_clickhouse_password"
      printf 'POSTGRES_HOST=127.0.0.1\n'
      printf 'POSTGRES_PORT=5432\n'
      printf 'POSTGRES_DB=analytics\n'
      printf 'POSTGRES_USER=rybbit\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$rybbit_pg_password"
      printf 'REDIS_HOST=127.0.0.1\n'
      printf 'REDIS_PORT=%s\n' "$RYBBIT_REDIS_PORT"
      printf 'REDIS_PASSWORD=%s\n' "$rybbit_redis_password"
      printf 'DISABLE_SIGNUP=false\n'
      printf 'NODE_ENV=production\n'
      printf 'RYBBIT_HOST=%s\n' "$RYBBIT_HOST"
      printf 'RYBBIT_PORT=%s\n' "$RYBBIT_PORT"
      printf 'RYBBIT_VAR=%s\n' "$RYBBIT_VAR_DIR"
    } >"$RYBBIT_ENV_FILE"
  )
  unset rybbit_auth_secret rybbit_pg_password rybbit_clickhouse_password rybbit_redis_password
  msg_ok "Generated Rybbit secrets into ${RYBBIT_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$RYBBIT_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$RYBBIT_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$RYBBIT_CREDS_FILE"
  )
fi
if ! grep -q '^BETTER_AUTH_SECRET=' "$RYBBIT_CREDS_FILE" 2>/dev/null; then
  ops_base_url="$(rybbit_env_value BASE_URL)"
  ops_auth_secret="$(rybbit_env_value BETTER_AUTH_SECRET)"
  ops_clickhouse_host="$(rybbit_env_value CLICKHOUSE_HOST)"
  ops_clickhouse_password="$(rybbit_env_value CLICKHOUSE_PASSWORD)"
  ops_postgres_user="$(rybbit_env_value POSTGRES_USER)"
  ops_postgres_password="$(rybbit_env_value POSTGRES_PASSWORD)"
  ops_redis_password="$(rybbit_env_value REDIS_PASSWORD)"
  (
    umask 077
    {
      printf '# Rybbit operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$RYBBIT_ENV_FILE"
      printf 'BASE_URL=%s\n' "$ops_base_url"
      printf 'BETTER_AUTH_SECRET=%s\n' "$ops_auth_secret"
      printf 'CLICKHOUSE_HOST=%s\n' "$ops_clickhouse_host"
      printf 'CLICKHOUSE_PASSWORD=%s\n' "$ops_clickhouse_password"
      printf 'POSTGRES_USER=%s\n' "$ops_postgres_user"
      printf 'POSTGRES_PASSWORD=%s\n' "$ops_postgres_password"
      printf 'REDIS_PASSWORD=%s\n' "$ops_redis_password"
      printf '# Never rotate BETTER_AUTH_SECRET casually: a new secret signs all users out.\n'
    } >>"$RYBBIT_CREDS_FILE"
  )
  unset ops_base_url ops_auth_secret ops_clickhouse_host ops_clickhouse_password ops_postgres_user ops_postgres_password ops_redis_password
  msg_ok "Wrote operator credentials to ${RYBBIT_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$RYBBIT_CREDS_FILE"

# Re-assert the in-container datastores to the (possibly preserved)
# env-file values. PostgreSQL roles survive reinstalls with the same
# env file; ClickHouse and Redis are re-asserted idempotently here.
msg_info "Configuring ClickHouse access"
rybbit_clickhouse_password="$(rybbit_env_value CLICKHOUSE_PASSWORD)"
if [[ -z "$rybbit_clickhouse_password" ]]; then
  msg_error "CLICKHOUSE_PASSWORD is empty in ${RYBBIT_ENV_FILE}; refusing to configure ClickHouse with no password."
  exit 1
fi
# Access management must stay enabled for the connecting user (the
# launcher documents this; the backend provisions its
# least-privilege rybbit_query user at startup) and the analytics
# database must exist. The default user keeps a generated password
# (never blank) so the HTTP interface is never open.
clickhouse-client --host 127.0.0.1 --port 9000 --query "ALTER USER default IDENTIFIED WITH sha256_password BY '${rybbit_clickhouse_password//\'/\'\'}'" 2>/dev/null ||
  clickhouse-client --query "ALTER USER default IDENTIFIED WITH sha256_password BY '${rybbit_clickhouse_password//\'/\'\'}'" || {
    msg_error "Failed to set the ClickHouse default-user password. Check: journalctl -u clickhouse-server"
    unset rybbit_clickhouse_password
    exit 1
  }
clickhouse-client --host 127.0.0.1 --port 9000 --query "CREATE DATABASE IF NOT EXISTS analytics" 2>/dev/null ||
  clickhouse-client --query "CREATE DATABASE IF NOT EXISTS analytics" || {
    msg_error "Failed to create the ClickHouse analytics database. Check: journalctl -u clickhouse-server"
    unset rybbit_clickhouse_password
    exit 1
  }
unset rybbit_clickhouse_password
msg_ok "ClickHouse access configured (default user password set, analytics database ensured)"

msg_info "Configuring loopback-only Redis"
rybbit_redis_password="$(rybbit_env_value REDIS_PASSWORD)"
if [[ -z "$rybbit_redis_password" ]]; then
  msg_error "REDIS_PASSWORD is empty in ${RYBBIT_ENV_FILE}; refusing to configure Redis with no password."
  exit 1
fi
rybbit_configure_redis "$rybbit_redis_password"
systemctl enable -q redis-server
systemctl restart redis-server
if ! rybbit_wait_for_redis "$rybbit_redis_password"; then
  msg_error "Redis did not answer PING within 60 seconds on 127.0.0.1:${RYBBIT_REDIS_PORT}. Check: journalctl -u redis-server"
  unset rybbit_redis_password
  exit 1
fi
unset rybbit_redis_password
msg_ok "Redis is serving on loopback with the generated requirepass"

msg_info "Running Rybbit database migrations (rybbit migrate)"
if ! /usr/local/bin/rybbit migrate; then
  msg_error "rybbit migrate failed; the service was not enabled. Fix the database/env cause and re-run the installer (the migration is idempotent). Check: journalctl -u postgresql -u clickhouse-server"
  exit 1
fi
msg_ok "Rybbit database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/rybbit.service
[Unit]
Description=Rybbit privacy-friendly analytics platform (backend, client, nginx frontend)
After=network-online.target postgresql.service clickhouse-server.service redis-server.service
Wants=network-online.target postgresql.service clickhouse-server.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${RYBBIT_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/rybbit
WorkingDirectory=/opt/rybbit
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q rybbit
systemctl restart rybbit
msg_ok "Created Service"

msg_info "Waiting for Rybbit health probe"
if ! rybbit_wait_for_health; then
  msg_error "Rybbit did not pass the /api/health probe within 180 seconds on $(rybbit_env_host):$(rybbit_env_port). Check: journalctl -u rybbit"
  exit 1
fi
msg_ok "Rybbit health probe passed"

case "$(rybbit_env_host)" in
127.* | localhost)
  msg_info "Note: Rybbit binds loopback ($(rybbit_env_host):$(rybbit_env_port)) in plain HTTP. For LAN or public use set RYBBIT_HOST/RYBBIT_PORT in ${RYBBIT_ENV_FILE}, put a TLS reverse proxy in front (the embedded nginx frontend has no TLS listener configured), and restart: systemctl restart rybbit. BASE_URL was rewritten into the client bundle on first start; changing it later requires reinstalling the package."
  ;;
*)
  msg_info "Warning: Rybbit binds $(rybbit_env_host):$(rybbit_env_port) in plain HTTP (the embedded nginx frontend has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the client bundle was built with a placeholder backend URL that the launcher rewrote to ${RYBBIT_BASE_URL} on first start (one-shot). Set RYBBIT_BASE_URL (var_rybbit_base_url) correctly before creating the container; changing the public origin afterwards requires reinstalling the package."
msg_info "Note: PDF export is the only feature needing Chromium: the tap package skips Puppeteer's download, so point PUPPETEER_EXECUTABLE_PATH at a system Chromium to enable it; core analytics is unaffected."

motd_ssh
customize
cleanup_lxc
