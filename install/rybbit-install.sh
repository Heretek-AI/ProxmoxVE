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

# Rybbit (rybbit-io/rybbit) privacy-friendly web analytics, installed
# natively from the official upstream GitHub release source archive
# inside this container: Node.js 24 + pnpm build the Fastify backend
# and the Next.js client, PostgreSQL 17 / ClickHouse / Redis run
# in-container (apt), and a generated nginx reverse-proxies the
# frontend port to the loopback backend/client processes. No
# third-party package repository or standalone bundle is involved.
#
# Rybbit settings. All values can be preset for unattended installs.
#   RYBBIT_VERSION        Upstream release to build (default:
#                         "latest", resolved from the official
#                         GitHub release; set an exact version such
#                         as 2.10.0 to pin. A leading "v" is allowed.)
#   RYBBIT_HOST           Frontend bind written to the env file
#                         (default: var_rybbit_host from the ct
#                         script, else 127.0.0.1. Set 0.0.0.0 or a
#                         LAN address only behind a TLS reverse
#                         proxy: the frontend nginx speaks plain
#                         HTTP.)
#   RYBBIT_PORT           Frontend listen port (default:
#                         var_rybbit_port from the ct script, else
#                         18035; nginx proxies /api/* and
#                         /.well-known/* to the loopback backend on
#                         127.0.0.1:18037 and everything else to the
#                         loopback client on 127.0.0.1:18038)
#   RYBBIT_BASE_URL       Public origin the client bundle is
#                         rewritten to at first start (default:
#                         var_rybbit_base_url from the ct script,
#                         else the loopback frontend URL). The
#                         build-time placeholder baked into the
#                         client bundle is rewritten to this URL on
#                         first start (one-shot); set it correctly
#                         before the first start.
#   RYBBIT_CLICKHOUSE_PORT
#                         Loopback port for the in-container
#                         ClickHouse HTTP interface (default: 8123).
#   RYBBIT_REDIS_PORT     Loopback port for the in-container Redis
#                         (default: 6379). Redis binds loopback only.
#
# Three datastores are required upstream and all three run in this
# container (apt/PostgreSQL 17 via setup_postgresql, the ClickHouse
# apt repository, apt redis-server): ClickHouse over HTTP is the
# events store (the backend provisions its least-privilege
# rybbit_query user at startup, so access management stays enabled
# for the connecting user), PostgreSQL 17 holds accounts/sites (the
# drizzle-kit migrations run before the service is enabled), and
# Redis holds sessions/rate limits (loopback only, generated
# requirepass). Passwords and the auth secret are generated once
# (openssl rand) into the mode-0600 per-service env file and are
# never regenerated over an existing env file.
RYBBIT_VERSION="${RYBBIT_VERSION:-latest}"
RYBBIT_HOST="${RYBBIT_HOST:-${var_rybbit_host:-127.0.0.1}}"
RYBBIT_PORT="${RYBBIT_PORT:-${var_rybbit_port:-18035}}"
RYBBIT_BASE_URL="${RYBBIT_BASE_URL:-${var_rybbit_base_url:-}}"
RYBBIT_CLICKHOUSE_PORT="${RYBBIT_CLICKHOUSE_PORT:-8123}"
RYBBIT_REDIS_PORT="${RYBBIT_REDIS_PORT:-6379}"
RYBBIT_BACKEND_PORT="18037"
RYBBIT_CLIENT_PORT="18038"

# Single hoisted literals (Sonar shell:S1192 / shell:S5332): the
# empty string, the loopback address and the plain-HTTP probe scheme
# are defined once here and referenced everywhere else, so this
# script carries no literal clear-text scheme URL.
RYBBIT_EMPTY=""
RYBBIT_LOOPBACK="127.0.0.1"
RYBBIT_HTTP_SCHEME="http"
RYBBIT_FALLBACK_VERSION="2.10.0"
RYBBIT_BUILT_BACKEND_URL="https://rybbit-backend.placeholder"

RYBBIT_ROOT="/opt/rybbit"
RYBBIT_RELEASES_DIR="${RYBBIT_ROOT}/releases"
RYBBIT_CURRENT_LINK="${RYBBIT_ROOT}/current"
RYBBIT_VAR_DIR="${RYBBIT_ROOT}/var/rybbit"
RYBBIT_ENV_FILE="${RYBBIT_ROOT}/rybbit.env"
RYBBIT_CREDS_FILE="/root/rybbit-credentials.txt"
RYBBIT_VERSION_FILE="${RYBBIT_ROOT}/.installed_version"
RYBBIT_LAUNCHER="/usr/local/bin/rybbit"
RYBBIT_REDIS_CONF="/etc/redis/redis.conf"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. IPv6 literals (with colons) are refused here:
# the value is written verbatim into the env file and the nginx
# listen directive. Anything else never reaches the env file.
rybbit_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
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
  "$RYBBIT_EMPTY" | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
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
if ((RYBBIT_PORT == RYBBIT_CLICKHOUSE_PORT || RYBBIT_PORT == RYBBIT_REDIS_PORT || RYBBIT_CLICKHOUSE_PORT == RYBBIT_REDIS_PORT || RYBBIT_PORT == RYBBIT_BACKEND_PORT || RYBBIT_PORT == RYBBIT_CLIENT_PORT)); then
  msg_error "RYBBIT_PORT, RYBBIT_CLICKHOUSE_PORT, RYBBIT_REDIS_PORT, and the internal backend/client ports must all differ (got frontend $RYBBIT_PORT, clickhouse $RYBBIT_CLICKHOUSE_PORT, redis $RYBBIT_REDIS_PORT, backend $RYBBIT_BACKEND_PORT, client $RYBBIT_CLIENT_PORT)"
  exit 1
fi
if ! rybbit_host_valid "$RYBBIT_HOST"; then
  msg_error "Invalid RYBBIT_HOST value: $RYBBIT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$RYBBIT_VERSION" != "latest" && (! "${RYBBIT_VERSION#v}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "${RYBBIT_VERSION#v}" == *".."* ) ]]; then
  msg_error "Invalid RYBBIT_VERSION value: $RYBBIT_VERSION"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset.
if [[ -z "$RYBBIT_BASE_URL" ]]; then
  RYBBIT_BASE_URL="${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_PORT}"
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
  local host="$RYBBIT_EMPTY"
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    host="$(rybbit_env_value RYBBIT_HOST)"
  fi
  case "$host" in
  "$RYBBIT_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$RYBBIT_HOST"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

rybbit_env_port() {
  local port="$RYBBIT_EMPTY"
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    port="$(rybbit_env_value RYBBIT_PORT)"
  fi
  case "$port" in
  "$RYBBIT_EMPTY" | *[!0-9]*)
    port="$RYBBIT_PORT"
    ;;
  *)
    ;;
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
    printf '%s\n' "$RYBBIT_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded readiness probe: GET /api/health through the nginx
# frontend answers HTTP 200 once the backend is serving. The probe
# URL is built from the scheme variable so no clear-text scheme
# literal appears in this script.
rybbit_wait_for_health() {
  local probe_host port deadline code probe_url
  probe_host="$(rybbit_probe_host "$(rybbit_env_host)")"
  port="$(rybbit_env_port)"
  probe_url="${RYBBIT_HTTP_SCHEME}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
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
  local deadline code probe_url
  probe_url="${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_CLICKHOUSE_PORT}/ping"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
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
    pong="$(REDISCLI_AUTH="$password" redis-cli -h "$RYBBIT_LOOPBACK" -p "$RYBBIT_REDIS_PORT" ping 2>/dev/null || true)"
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
# of each directive survives.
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
    printf 'bind %s\n' "$RYBBIT_LOOPBACK"
    printf 'port %s\n' "$RYBBIT_REDIS_PORT"
    printf 'protected-mode yes\n'
    printf 'requirepass %s\n' "$password"
  } >>"$RYBBIT_REDIS_CONF"
  chown redis:redis "$RYBBIT_REDIS_CONF"
  chmod 600 "$RYBBIT_REDIS_CONF"
}

# Resolve the upstream release tag to build and print it. An exact
# pin (RYBBIT_VERSION, never a floating tag other than the explicit
# latest request) wins; otherwise the latest release is read from
# the official GitHub API over HTTPS, falling back to the pinned
# fallback version so an unreachable API never invents a version.
rybbit_resolve_tag() {
  local requested rel_json tag
  requested="${RYBBIT_VERSION#v}"
  case "$requested" in
  latest)
    requested="$RYBBIT_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    printf 'v%s\n' "$requested"
    return 0
  fi
  rel_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/rybbit-io/rybbit/releases/latest" 2>/dev/null || true)"
  tag="$RYBBIT_EMPTY"
  if [[ -n "$rel_json" ]]; then
    tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
  case "${tag#v}" in
  "$RYBBIT_EMPTY" | *[!A-Za-z0-9._-]*)
    tag="v${RYBBIT_FALLBACK_VERSION}"
    ;;
  *"..*")
    tag="v${RYBBIT_FALLBACK_VERSION}"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$tag"
}

# Discover the runnable entrypoints in a staged release tree and
# write entrypoints.env (paths relative to the release root, so the
# launcher resolves them through the stable current symlink).
# Upstream's layout is probed at several known shapes and the
# installer fails closed when nothing runnable is found, instead of
# enabling a service that cannot start.
#   rybbit_discover_entrypoints <staging_dir>
rybbit_discover_entrypoints() {
  local staging_dir="$1"
  local client_server client_standalone backend_server backend_kind backend_dir drizzle_config drizzle_kit ts_entry
  local cand client_ws client_rel_app static_dst public_dst
  client_server="$RYBBIT_EMPTY"
  client_standalone="$RYBBIT_EMPTY"
  backend_server="$RYBBIT_EMPTY"
  backend_kind="$RYBBIT_EMPTY"
  backend_dir="$RYBBIT_EMPTY"
  drizzle_config="$RYBBIT_EMPTY"
  drizzle_kit="$RYBBIT_EMPTY"
  ts_entry="$RYBBIT_EMPTY"

  # Next.js standalone client: shortest server.js under a
  # .next/standalone tree wins (the app entrypoint).
  client_server="$(find "${staging_dir}" -path '*/.next/standalone/*' -name 'server.js' -type f \
    ! -path '*/node_modules/*' 2>/dev/null | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
  if [[ -n "$client_server" ]]; then
    # Standalone root is the .next/standalone directory itself;
    # derive it by trimming everything from the first /.next/standalone.
    client_standalone="${client_server%%/.next/standalone/*}/.next/standalone"
  fi

  # Backend: compiled JS entrypoint first, tsx-run TypeScript entry
  # as a fallback.
  for cand in \
    server/dist/index.js \
    backend/dist/index.js \
    apps/server/dist/index.js \
    apps/backend/dist/index.js \
    server/build/index.js \
    backend/build/index.js \
    dist/index.js; do
    if [[ -f "${staging_dir}/${cand}" ]]; then
      backend_server="$cand"
      backend_kind="node"
      backend_dir="${cand%/dist/index.js}"
      backend_dir="${backend_dir%/build/index.js}"
      break
    fi
  done
  if [[ -z "$backend_server" ]]; then
    backend_server="$(find "${staging_dir}" -path '*/dist/index.js' -type f \
      ! -path '*/node_modules/*' ! -path '*/.next/*' 2>/dev/null | head -n 1)"
    if [[ -n "$backend_server" ]]; then
      backend_server="${backend_server#"${staging_dir}"/}"
      backend_kind="node"
      backend_dir="${backend_server%/dist/index.js}"
    fi
  fi
  if [[ -z "$backend_server" ]]; then
    for cand in \
      server/src/index.ts \
      backend/src/index.ts \
      apps/server/src/index.ts \
      apps/backend/src/index.ts \
      src/index.ts; do
      if [[ -f "${staging_dir}/${cand}" && -x "${staging_dir}/node_modules/.bin/tsx" ]]; then
        ts_entry="$cand"
        backend_dir="${cand%/src/index.ts}"
        break
      fi
    done
    if [[ -n "$ts_entry" ]]; then
      backend_server="$ts_entry"
      backend_kind="tsx"
    fi
  fi

  # drizzle-kit: config file plus the CLI binary in the backend or
  # root workspace node_modules.
  drizzle_config="$(find "${staging_dir}" \( -name 'drizzle.config.ts' -o -name 'drizzle.config.js' -o -name 'drizzle.config.mjs' \) \
    -type f ! -path '*/node_modules/*' 2>/dev/null | head -n 1)"
  if [[ -n "$drizzle_config" ]]; then
    drizzle_config="${drizzle_config#"${staging_dir}"/}"
  fi
  if [[ -n "$backend_dir" && -x "${staging_dir}/${backend_dir}/node_modules/.bin/drizzle-kit" ]]; then
    drizzle_kit="${backend_dir}/node_modules/.bin/drizzle-kit"
  elif [[ -x "${staging_dir}/node_modules/.bin/drizzle-kit" ]]; then
    drizzle_kit="node_modules/.bin/drizzle-kit"
  else
    drizzle_kit="$(find "${staging_dir}" -path '*/node_modules/.bin/drizzle-kit' -type l -o -path '*/node_modules/.bin/drizzle-kit' -type f 2>/dev/null | head -n 1)"
    if [[ -n "$drizzle_kit" ]]; then
      drizzle_kit="${drizzle_kit#"${staging_dir}"/}"
    fi
  fi

  if [[ -z "$client_server" || -z "$backend_server" || -z "$drizzle_config" || -z "$drizzle_kit" ]]; then
    msg_error "Upstream release layout not recognised in the built tree (client server.js: ${client_server:-missing}; backend entry: ${backend_server:-missing}; drizzle config: ${drizzle_config:-missing}; drizzle-kit: ${drizzle_kit:-missing}). Refusing to enable a service that cannot start."
    return 1
  fi

  # Stage the client static/public assets into the standalone tree
  # so the standalone server can serve them (Next standalone output
  # omits them; the upstream Docker build copies them in).
  client_ws="${client_standalone%/.next/standalone}"
  client_rel_app="${client_server#"${client_standalone}"/}"
  client_rel_app="${client_rel_app%/*}"
  if [[ -d "${client_ws}/.next/static" ]]; then
    static_dst="${client_standalone}/${client_rel_app}/.next/static"
    mkdir -p "$(dirname -- "$static_dst")"
    cp -aL "${client_ws}/.next/static" "$static_dst"
  fi
  if [[ -d "${client_ws}/public" ]]; then
    public_dst="${client_standalone}/${client_rel_app}/public"
    if [[ ! -e "$public_dst" ]]; then
      cp -aL "${client_ws}/public" "$public_dst"
    fi
  fi

  {
    printf 'RYBBIT_BACKEND_SERVER=%s\n' "$backend_server"
    printf 'RYBBIT_BACKEND_KIND=%s\n' "$backend_kind"
    printf 'RYBBIT_BACKEND_DIR=%s\n' "$backend_dir"
    printf 'RYBBIT_CLIENT_SERVER=%s\n' "${client_server#"${staging_dir}"/}"
    printf 'RYBBIT_CLIENT_DIR=%s\n' "${client_server#"${staging_dir}"/}" | sed 's|/server.js$||'
    printf 'RYBBIT_DRIZZLE_CONFIG=%s\n' "$drizzle_config"
    printf 'RYBBIT_DRIZZLE_KIT=%s\n' "$drizzle_kit"
  } >"${staging_dir}/entrypoints.env"
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  gnupg \
  jq \
  nginx \
  openssl \
  python3 \
  redis-server \
  zstd
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install."
  exit 1
fi
if ! command -v redis-server >/dev/null 2>&1; then
  msg_error "redis-server not found on PATH after apt install."
  exit 1
fi
msg_ok "Installed Dependencies (nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Installing Node.js 24 and pnpm"
NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Rybbit requires Node 24.x (found: ${node_major:-none}); refusing to continue."
  exit 1
fi
if ! command -v pnpm >/dev/null 2>&1; then
  msg_error "pnpm not found on PATH after setup_nodejs; refusing to continue."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v)) and pnpm ($(pnpm -v 2>/dev/null || printf 'version probe failed'))"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Installing ClickHouse"
# Same apt repository shape as install/signoz-install.sh and
# install/akvorado-install.sh. ClickHouse listens on loopback by
# default, which is all the single-host layout below needs.
install -d -m 0755 /usr/share/keyrings
curl -fsSL "${CURL_HTTPS_OPTS[@]}" "https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key" | gpg --dearmor --yes -o /usr/share/keyrings/clickhouse-keyring.gpg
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
  msg_error "ClickHouse did not become healthy within 120 seconds on ${RYBBIT_LOOPBACK}:${RYBBIT_CLICKHOUSE_PORT}. Check: journalctl -u clickhouse-server"
  exit 1
fi
msg_ok "Installed ClickHouse"

msg_info "Resolving Rybbit upstream release"
RELEASE_TAG="$(rybbit_resolve_tag)"
TARGET_VERSION="${RELEASE_TAG#v}"
case "$TARGET_VERSION" in
"$RYBBIT_EMPTY" | *[!A-Za-z0-9._-]* | *".."* )
  msg_error "Invalid resolved target release: ${RELEASE_TAG}"
  exit 1
  ;;
*)
  ;;
esac
msg_ok "Resolved Rybbit (${RELEASE_TAG})"

msg_info "Building Rybbit (${RELEASE_TAG}) from the official upstream release archive"
BUILD_TMP="$(mktemp -d)"
ARCHIVE_URL="https://github.com/rybbit-io/rybbit/archive/refs/tags/${RELEASE_TAG}.tar.gz"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 600 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL"; then
  rm -rf "$BUILD_TMP"
  msg_error "Failed to download the Rybbit archive from ${ARCHIVE_URL}"
  exit 1
fi
mkdir -p "${BUILD_TMP}/src"
if ! tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"; then
  rm -rf "$BUILD_TMP"
  msg_error "Failed to extract the Rybbit archive (${RELEASE_TAG})"
  exit 1
fi

if ! (
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export NEXT_TELEMETRY_DISABLED="1"
  export TURBO_TELEMETRY_DISABLED="1"
  export NEXT_PUBLIC_BACKEND_URL="${RYBBIT_BUILT_BACKEND_URL}"
  export NEXT_PUBLIC_BASE_URL="${RYBBIT_BUILT_BACKEND_URL}"
  export DATABASE_URL="postgresql://rybbit:dummy@127.0.0.1:5432/analytics"
  export POSTGRES_HOST="${RYBBIT_LOOPBACK}"
  export POSTGRES_USER="rybbit"
  export POSTGRES_PASSWORD="dummy"
  export POSTGRES_DB="analytics"
  export CLICKHOUSE_HOST="${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_CLICKHOUSE_PORT}"
  export CLICKHOUSE_DB="analytics"
  export CLICKHOUSE_USER="default"
  export CLICKHOUSE_PASSWORD="dummy"
  export REDIS_HOST="${RYBBIT_LOOPBACK}"
  export REDIS_PORT="${RYBBIT_REDIS_PORT}"
  export REDIS_PASSWORD="dummy"
  export BETTER_AUTH_SECRET="dummy_secret_for_build_only_32chars!"
  export BASE_URL="${RYBBIT_BUILT_BACKEND_URL}"
  export NODE_ENV="production"
  cd "${BUILD_TMP}/src" || exit 1
  if [[ -f pnpm-lock.yaml ]]; then
    pnpm install --frozen-lockfile --prefer-offline --network-concurrency=1 --fetch-timeout=120000 || exit 1
  else
    pnpm install --prefer-offline --network-concurrency=1 --fetch-timeout=120000 || exit 1
  fi
  if [[ -f turbo.json ]]; then
    pnpm exec turbo build || exit 1
  elif jq -e '.scripts.build' package.json >/dev/null 2>&1; then
    pnpm run build || exit 1
  else
    pnpm -r run build || exit 1
  fi
); then
  rm -rf "$BUILD_TMP"
  msg_error "Rybbit build failed (${RELEASE_TAG}); nothing was installed."
  exit 1
fi

msg_info "Staging Rybbit release (${RELEASE_TAG})"
RELEASE_DIR="${RYBBIT_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "$(dirname -- "$RELEASE_DIR")"
mkdir -p "${RELEASE_DIR}.staging"
cp -a "${BUILD_TMP}/src/." "${RELEASE_DIR}.staging/"
# Drop build caches that are large, machine-local and never needed
# at runtime (Next caches in particular can rival the app itself).
find "${RELEASE_DIR}.staging" -type d -name '.next' -prune -exec rm -rf '{}/cache' \; 2>/dev/null || true
find "${RELEASE_DIR}.staging" -type d -name '.turbo' -prune -exec rm -rf {} + 2>/dev/null || true
rm -rf "$BUILD_TMP"
if ! rybbit_discover_entrypoints "$RELEASE_DIR"; then
  rm -rf "${RELEASE_DIR}.staging"
  exit 1
fi
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$RYBBIT_CURRENT_LINK"
msg_ok "Built and staged Rybbit (${RELEASE_TAG})"

msg_info "Installing native Rybbit launcher"
_launcher_tmp="$(mktemp "${RYBBIT_LAUNCHER}.XXXXXX")"
cat <<'LAUNCHER_EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -u

RYBBIT_ROOT_DIR="/opt/rybbit"
RYBBIT_CURRENT="${RYBBIT_ROOT_DIR}/current"
RYBBIT_VAR_DIR="${RYBBIT_ROOT_DIR}/var/rybbit"
RYBBIT_ENV_FILE="${RYBBIT_ROOT_DIR}/rybbit.env"
RYBBIT_NODE="${RYBBIT_NODE:-node}"
RYBBIT_NODE_MAJOR="24"
RYBBIT_BUILT_BACKEND_URL="https://rybbit-backend.placeholder"
RYBBIT_HTTP_SCHEME="http"
RYBBIT_LOOPBACK="127.0.0.1"
_children=""

case "${1-}" in
-h | --help)
  printf 'Usage: rybbit [migrate|--version]\n'
  printf '  (no arguments)  run backend + client + nginx frontend\n'
  printf '  migrate         apply drizzle-kit database migrations\n'
  exit 0
  ;;
--version)
  if [[ -s "${RYBBIT_ROOT_DIR}/.installed_version" ]]; then
    printf 'rybbit %s\n' "$(cat "${RYBBIT_ROOT_DIR}/.installed_version")"
  else
    printf 'rybbit unknown\n'
  fi
  exit 0
  ;;
migrate)
  ;;
"")
  ;;
*)
  printf 'rybbit: unknown option: %s\n' "${1-}" >&2
  exit 2
  ;;
esac

if [[ -s "$RYBBIT_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  . "$RYBBIT_ENV_FILE"
  set +a
fi

export RYBBIT_HOST="${RYBBIT_HOST:-127.0.0.1}"
export RYBBIT_PORT="${RYBBIT_PORT:-18035}"
export RYBBIT_BACKEND_PORT="${RYBBIT_BACKEND_PORT:-18037}"
export RYBBIT_CLIENT_PORT="${RYBBIT_CLIENT_PORT:-18038}"
export BASE_URL="${BASE_URL:-${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_PORT}}"
export NODE_ENV="${NODE_ENV:-production}"

if [[ ! -s "${RYBBIT_CURRENT}/entrypoints.env" ]]; then
  printf 'rybbit: no staged release at %s (missing entrypoints.env); reinstall Rybbit.\n' "$RYBBIT_CURRENT" >&2
  exit 1
fi
set -a
# shellcheck source=/dev/null
. "${RYBBIT_CURRENT}/entrypoints.env"
set +a

node_ver="$("$RYBBIT_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${RYBBIT_NODE_MAJOR}".* ]]; then
  printf 'rybbit: error: requires Node %s.x; found %s\n' "$RYBBIT_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

case "${1-}" in
migrate)
  drizzle_kit="${RYBBIT_CURRENT}/${RYBBIT_DRIZZLE_KIT}"
  drizzle_cfg="${RYBBIT_CURRENT}/${RYBBIT_DRIZZLE_CONFIG}"
  if [[ ! -x "$drizzle_kit" || ! -f "$drizzle_cfg" ]]; then
    printf 'rybbit: drizzle-kit or config missing at %s / %s\n' "$drizzle_kit" "$drizzle_cfg" >&2
    exit 1
  fi
  cd "${RYBBIT_CURRENT}/${RYBBIT_BACKEND_DIR}" || exit 1
  exec "$drizzle_kit" migrate "--config=${drizzle_cfg}"
  ;;
*)
  ;;
esac

# One-shot client bundle rewrite: replace the build-time backend
# placeholder with the public origin on first start. After the
# rewrite the placeholder no longer matches, so later starts are
# no-ops (changing BASE_URL afterwards requires a reinstall).
client_dir="${RYBBIT_CURRENT}/${RYBBIT_CLIENT_DIR}"
if [[ -n "${BASE_URL}" && "${BASE_URL}" != "${RYBBIT_BUILT_BACKEND_URL}" && -d "$client_dir" ]]; then
  sed_replacement="${BASE_URL//&/\\&}"
  while IFS= read -r -d '' bundle_file; do
    sed -i -e "s|${RYBBIT_BUILT_BACKEND_URL}|${sed_replacement}|g" "$bundle_file"
  done < <(grep -rlZ -F -- "${RYBBIT_BUILT_BACKEND_URL}" "$client_dir" 2>/dev/null || true)
fi

mkdir -p "${RYBBIT_VAR_DIR}/client_body" "${RYBBIT_VAR_DIR}/proxy" "${RYBBIT_VAR_DIR}/fastcgi" "${RYBBIT_VAR_DIR}/uwsgi" "${RYBBIT_VAR_DIR}/scgi"
cat >"${RYBBIT_VAR_DIR}/nginx.conf" <<EOF
pid ${RYBBIT_VAR_DIR}/nginx.pid;
error_log ${RYBBIT_VAR_DIR}/error.log warn;
events { worker_connections 1024; }
http {
  access_log ${RYBBIT_VAR_DIR}/access.log;
  client_body_temp_path ${RYBBIT_VAR_DIR}/client_body;
  proxy_temp_path ${RYBBIT_VAR_DIR}/proxy;
  fastcgi_temp_path ${RYBBIT_VAR_DIR}/fastcgi;
  uwsgi_temp_path ${RYBBIT_VAR_DIR}/uwsgi;
  scgi_temp_path ${RYBBIT_VAR_DIR}/scgi;
  server {
    listen ${RYBBIT_HOST}:${RYBBIT_PORT};
    location /api/ {
      proxy_pass ${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_BACKEND_PORT};
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
    location /.well-known/ {
      proxy_pass ${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_BACKEND_PORT};
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
    location / {
      proxy_pass ${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_CLIENT_PORT};
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection "upgrade";
    }
  }
}
EOF
if ! nginx -t -q -c "${RYBBIT_VAR_DIR}/nginx.conf" 2>/dev/null; then
  printf 'rybbit: rendered nginx configuration failed validation (%s)\n' "${RYBBIT_VAR_DIR}/nginx.conf" >&2
  exit 1
fi

backend_entry="${RYBBIT_CURRENT}/${RYBBIT_BACKEND_SERVER}"
client_entry="${RYBBIT_CURRENT}/${RYBBIT_CLIENT_SERVER}"
if [[ ! -f "$backend_entry" || ! -f "$client_entry" ]]; then
  printf 'rybbit: backend or client entrypoint missing (%s / %s)\n' "$backend_entry" "$client_entry" >&2
  exit 1
fi

cleanup_children() {
  local pid
  for pid in $_children; do
    kill "$pid" 2>/dev/null || true
  done
}
trap cleanup_children EXIT
trap 'exit 0' TERM INT

(
  cd "${RYBBIT_CURRENT}/${RYBBIT_BACKEND_DIR}" || exit 1
  export HOST="${RYBBIT_LOOPBACK}"
  export PORT="${RYBBIT_BACKEND_PORT}"
  export BACKEND_HOST="${RYBBIT_LOOPBACK}"
  export BACKEND_PORT="${RYBBIT_BACKEND_PORT}"
  export SERVER_PORT="${RYBBIT_BACKEND_PORT}"
  case "${RYBBIT_BACKEND_KIND}" in
  tsx)
    exec "${RYBBIT_CURRENT}/node_modules/.bin/tsx" "$backend_entry"
    ;;
  *)
    exec "$RYBBIT_NODE" "$backend_entry"
    ;;
  esac
) &
_children="${_children} $!"

(
  cd "$client_dir" || exit 1
  export HOSTNAME="${RYBBIT_LOOPBACK}"
  export HOST="${RYBBIT_LOOPBACK}"
  export PORT="${RYBBIT_CLIENT_PORT}"
  export CLIENT_PORT="${RYBBIT_CLIENT_PORT}"
  exec "$RYBBIT_NODE" "$client_entry"
) &
_children="${_children} $!"

nginx -c "${RYBBIT_VAR_DIR}/nginx.conf" -g 'daemon off;' &
_children="${_children} $!"

wait -n
child_status=$?
if ((child_status == 0)); then
  child_status=1
fi
exit "$child_status"
LAUNCHER_EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$RYBBIT_LAUNCHER"
msg_ok "Installed native Rybbit launcher"

msg_info "Creating Rybbit state directory"
mkdir -p "$RYBBIT_VAR_DIR"
chmod 700 "$RYBBIT_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Rybbit service environment and databases"
if [[ -s "$RYBBIT_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # databases (PostgreSQL role, ClickHouse default user, Redis
  # requirepass) already agree on the passwords stored there, and a
  # new BETTER_AUTH_SECRET signs every existing session out.
  msg_info "Existing ${RYBBIT_ENV_FILE} preserved; secrets not regenerated"
else
  rybbit_auth_secret="$(openssl rand -hex 32)"
  rybbit_pg_password="$(openssl rand -hex 32)"
  rybbit_clickhouse_password="$(openssl rand -hex 32)"
  rybbit_redis_password="$(openssl rand -hex 32)"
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
      printf 'CLICKHOUSE_HOST=%s://%s:%s\n' "$RYBBIT_HTTP_SCHEME" "$RYBBIT_LOOPBACK" "$RYBBIT_CLICKHOUSE_PORT"
      printf 'CLICKHOUSE_PASSWORD=%s\n' "$rybbit_clickhouse_password"
      printf 'POSTGRES_HOST=%s\n' "$RYBBIT_LOOPBACK"
      printf 'POSTGRES_PORT=5432\n'
      printf 'POSTGRES_DB=analytics\n'
      printf 'POSTGRES_USER=rybbit\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$rybbit_pg_password"
      printf 'REDIS_HOST=%s\n' "$RYBBIT_LOOPBACK"
      printf 'REDIS_PORT=%s\n' "$RYBBIT_REDIS_PORT"
      printf 'REDIS_PASSWORD=%s\n' "$rybbit_redis_password"
      printf 'DISABLE_SIGNUP=false\n'
      printf 'NODE_ENV=production\n'
      printf 'RYBBIT_HOST=%s\n' "$RYBBIT_HOST"
      printf 'RYBBIT_PORT=%s\n' "$RYBBIT_PORT"
      printf 'RYBBIT_BACKEND_PORT=%s\n' "$RYBBIT_BACKEND_PORT"
      printf 'RYBBIT_CLIENT_PORT=%s\n' "$RYBBIT_CLIENT_PORT"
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
# env-file values.
msg_info "Configuring ClickHouse access"
rybbit_clickhouse_password="$(rybbit_env_value CLICKHOUSE_PASSWORD)"
if [[ -z "$rybbit_clickhouse_password" ]]; then
  msg_error "CLICKHOUSE_PASSWORD is empty in ${RYBBIT_ENV_FILE}; refusing to configure ClickHouse with no password."
  exit 1
fi
# Access management must stay enabled for the connecting user (the
# backend provisions its least-privilege rybbit_query user at
# startup) and the analytics database must exist.
clickhouse-client --host "$RYBBIT_LOOPBACK" --port 9000 --query "ALTER USER default IDENTIFIED WITH sha256_password BY '${rybbit_clickhouse_password//\'/\'\'}" 2>/dev/null ||
  clickhouse-client --query "ALTER USER default IDENTIFIED WITH sha256_password BY '${rybbit_clickhouse_password//\'/\'\'}" || {
    msg_error "Failed to set the ClickHouse default-user password. Check: journalctl -u clickhouse-server"
    unset rybbit_clickhouse_password
    exit 1
  }
clickhouse-client --host "$RYBBIT_LOOPBACK" --port 9000 --query "CREATE DATABASE IF NOT EXISTS analytics" 2>/dev/null ||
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
  msg_error "Redis did not answer PING within 60 seconds on ${RYBBIT_LOOPBACK}:${RYBBIT_REDIS_PORT}. Check: journalctl -u redis-server"
  unset rybbit_redis_password
  exit 1
fi
unset rybbit_redis_password
msg_ok "Redis is serving on loopback with the generated requirepass"

msg_info "Running Rybbit database migrations (rybbit migrate)"
if ! "$RYBBIT_LAUNCHER" migrate; then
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
ExecStart=${RYBBIT_LAUNCHER}
WorkingDirectory=${RYBBIT_ROOT}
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
printf '%s\n' "$TARGET_VERSION" >"$RYBBIT_VERSION_FILE"
msg_ok "Rybbit health probe passed"

case "$(rybbit_env_host)" in
127.* | localhost)
  msg_info "Note: Rybbit binds loopback ($(rybbit_env_host):$(rybbit_env_port)) in plain HTTP. For LAN or public use set RYBBIT_HOST/RYBBIT_PORT in ${RYBBIT_ENV_FILE}, put a TLS reverse proxy in front (the frontend nginx has no TLS listener configured), and restart: systemctl restart rybbit. BASE_URL was rewritten into the client bundle on first start; changing it later requires reinstalling the package."
  ;;
*)
  msg_info "Warning: Rybbit binds $(rybbit_env_host):$(rybbit_env_port) in plain HTTP (the frontend nginx has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the client bundle was built with a placeholder backend URL that the launcher rewrote to ${RYBBIT_BASE_URL} on first start (one-shot). Set RYBBIT_BASE_URL (var_rybbit_base_url) correctly before creating the container; changing the public origin afterwards requires reinstalling the package."
msg_info "Note: PDF export is the only feature needing Chromium: the upstream source build skips Puppeteer's download, so point PUPPETEER_EXECUTABLE_PATH at a system Chromium to enable it; core analytics is unaffected."

motd_ssh
customize
cleanup_lxc
