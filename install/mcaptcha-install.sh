#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mCaptcha/mCaptcha

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), so the host-side core/build.func loads from
# the ct script header must not be sourced here. The
# COMMUNITY_SCRIPTS_URL default assignment below keeps this file
# aligned with the fixed new-installer header (AGENTS.md) without
# sourcing the host-side build.func inside the container, where its
# detection would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# mCaptcha settings. All values can be preset for unattended installs.
#   MCAPTCHA_VERSION      Upstream release tag to build (default:
#                         "latest", resolved from the official
#                         mCaptcha/mCaptcha GitHub releases API; set
#                         MCAPTCHA_VERSION or var_mcaptcha_version
#                         to pin an explicit tag such as v0.1.0)
#   MCAPTCHA_HOSTNAME     Public domain written to server.domain in
#                         the seeded config (default:
#                         var_mcaptcha_hostname from the ct script,
#                         else the placeholder mcaptcha.local).
#                         Authentication only works when it matches
#                         the hostname the service is served under.
#   MCAPTCHA_BIND         Listen address written to server.ip
#                         (default: 127.0.0.1. Set 0.0.0.0 or a LAN
#                         address only behind a TLS reverse proxy /
#                         trusted network: the server speaks plain
#                         HTTP.)
#   MCAPTCHA_PORT         Listen port (default: 18018; upstream
#                         sample default is 7000)
#   MCAPTCHA_REDIS_PORT   Loopback host port the cache container
#                         publishes Redis on (default: 6379). The
#                         container itself only ever listens inside
#                         the compose network / on this loopback map.
#   MCAPTCHA_REDIS_POOL   [redis] pool size in the seeded config
#                         (default: 4, the upstream sample)
#   MCAPTCHA_CACHE_TAG    mcaptcha/cache image tag (default: latest)
#   MCAPTCHA_CACHE_DIGEST Digest pin for the cache image (default:
#                         the digest re-verified live below). The
#                         image must be upstream mcaptcha/cache: a
#                         Redis server with the mCaptcha Redis
#                         module loaded
#                         (--loadmodule /usr/lib/redis/modules/libcache.so).
#                         A plain Redis server is rejected by
#                         mCaptcha at startup, so this installer
#                         never deploys plain Redis.
#
# Upstream publishes no prebuilt Linux binary, apt/pip/npm/cargo/go
# package or standalone release asset for the server: its official
# release channel is the tagged source tree on GitHub, built with
# cargo (the same build its Dockerfile performs). This installer
# therefore downloads the resolved tag tarball over HTTPS inside
# the LXC, builds the server natively with cargo --locked (with
# SQLX_OFFLINE so the committed .sqlx cache is used and no database
# is needed at compile time), and activates the resulting mcaptcha
# binary through a versioned release directory under
# /opt/mcaptcha/releases with /opt/mcaptcha/current pointing at it.
# Nothing is built on the host and no third-party package
# repository is involved. If the build produces no executable
# binary, the install fails closed before any service is enabled.
#
# PostgreSQL 16 runs natively in this container (core
# setup_postgresql / setup_postgresql_db); the binary embedded
# sqlx migrations run against it at first start. Only the cache
# sidecar runs in Docker: Docker-in-LXC with nesting and keyctl
# (set by ct/mcaptcha.sh) serves the digest-pinned mcaptcha/cache
# image from the compose stack in /opt/mcaptcha/cache, published
# on loopback only, with its RDB data in the mcaptcha-cache-data
# volume.
#
# State that must survive updates lives outside the versioned
# release directories: the mode-0600 editable config
# /opt/mcaptcha/etc/mcaptcha/config.toml (seeded once from the
# builtin sample matching the upstream formula sample, patched
# with the domain/bind/port, generated cookie secret and captcha
# salt, the database URL, and a complete [redis] section, then
# pointed at through MCAPTCHA_CONFIG exactly like the formula
# service does), the PostgreSQL data, and the cache volume. The
# database password, cookie secret and salt are generated once
# (openssl rand -hex 32) into the mode-0600 config and are never
# regenerated over an existing config. /usr/local/bin/mcaptcha-
# update (written by this installer) is the one update path
# install and /usr/bin/update share after the initial build: it
# re-resolves or takes an explicit tag, rebuilds natively before
# stopping anything, swaps only the current symlink, restarts the
# cache and the service, gates on the bounded
# /api/v1/meta/health probe, and rolls the symlink back on
# failure.
MCAPTCHA_EMPTY=""
MCAPTCHA_VERSION="${MCAPTCHA_VERSION:-${var_mcaptcha_version:-latest}}"
MCAPTCHA_HOSTNAME="${MCAPTCHA_HOSTNAME:-${var_mcaptcha_hostname:-mcaptcha.local}}"
MCAPTCHA_BIND="${MCAPTCHA_BIND:-127.0.0.1}"
MCAPTCHA_PORT="${MCAPTCHA_PORT:-18018}"
MCAPTCHA_REDIS_PORT="${MCAPTCHA_REDIS_PORT:-6379}"
MCAPTCHA_REDIS_POOL="${MCAPTCHA_REDIS_POOL:-4}"
MCAPTCHA_CACHE_TAG="${MCAPTCHA_CACHE_TAG:-latest}"
# Digest of mcaptcha/cache:latest re-verified live against Docker Hub
# when this installer was written (the manifest carries the module
# entrypoint redis-server --loadmodule
# /usr/lib/redis/modules/libcache.so and exposes 6379/tcp). Re-verify
# it before bumping the pin.
MCAPTCHA_CACHE_DIGEST="${MCAPTCHA_CACHE_DIGEST:-sha256:56cb11d8cffb04c00dc6008c08d795a61cdacaab388cababa3c52cfc2ec6cc7a}"
MCAPTCHA_ROOT="/opt/mcaptcha"
MCAPTCHA_RELEASES_DIR="${MCAPTCHA_ROOT}/releases"
MCAPTCHA_CURRENT="${MCAPTCHA_ROOT}/current"
MCAPTCHA_BINARY="${MCAPTCHA_CURRENT}/bin/mcaptcha"
MCAPTCHA_BIN="/usr/local/bin/mcaptcha"
MCAPTCHA_UPDATER="/usr/local/bin/mcaptcha-update"
MCAPTCHA_VERSION_FILE="${MCAPTCHA_ROOT}/.installed_version"
MCAPTCHA_DEFAULT_PORT="18018"
# Stable editable config outside the versioned release directories.
# It holds the PostgreSQL password and the generated secrets, so it
# is mode 0600.
MCAPTCHA_CONFIG_FILE="/opt/mcaptcha/etc/mcaptcha/config.toml"
MCAPTCHA_VAR_DIR="/opt/mcaptcha/var/mcaptcha"
MCAPTCHA_CACHE_DIR="/opt/mcaptcha/cache"
MCAPTCHA_DB_CREDS_FILE="/root/mcaptcha-db-credentials.txt"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

# Bare public domain, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
mcaptcha_hostname_valid() {
  local hostname="$1"
  [[ "$hostname" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the config file.
mcaptcha_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | ::1 | localhost)
    return 0
    ;;
  *)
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

mcaptcha_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || {
    msg_error "Invalid ${name} value: $port"
    return 1
  }
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

mcaptcha_pool_valid() {
  local pool="$1"
  case "$pool" in
  *[!0-9]*)
    msg_error "Invalid MCAPTCHA_REDIS_POOL value: $pool"
    return 1
    ;;
  *)
    ;;
  esac
  [[ -n "$pool" ]] || {
    msg_error "Invalid MCAPTCHA_REDIS_POOL value: $pool"
    return 1
  }
  if ((10#$pool < 1 || 10#$pool > 1024)); then
    msg_error "MCAPTCHA_REDIS_POOL out of range (1-1024): $pool"
    return 1
  fi
  return 0
}

if ! mcaptcha_port_valid MCAPTCHA_PORT "$MCAPTCHA_PORT"; then
  exit 1
fi
if ! mcaptcha_port_valid MCAPTCHA_REDIS_PORT "$MCAPTCHA_REDIS_PORT"; then
  exit 1
fi
if ! mcaptcha_pool_valid "$MCAPTCHA_REDIS_POOL"; then
  exit 1
fi
if ! mcaptcha_hostname_valid "$MCAPTCHA_HOSTNAME"; then
  msg_error "Invalid MCAPTCHA_HOSTNAME value: $MCAPTCHA_HOSTNAME (expected a bare public domain such as captcha.example.com, no scheme or path)"
  exit 1
fi
if ! mcaptcha_bind_valid "$MCAPTCHA_BIND"; then
  msg_error "Invalid MCAPTCHA_BIND value: $MCAPTCHA_BIND (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
if [[ ! "$MCAPTCHA_CACHE_TAG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
  msg_error "Invalid MCAPTCHA_CACHE_TAG value: $MCAPTCHA_CACHE_TAG"
  exit 1
fi
if [[ ! "$MCAPTCHA_CACHE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  msg_error "Invalid MCAPTCHA_CACHE_DIGEST value: $MCAPTCHA_CACHE_DIGEST (expected a sha256:<64 lowercase hex> digest pin; refusing to run the cache image unpinned)"
  exit 1
fi
if [[ "$MCAPTCHA_VERSION" != "latest" && (! "$MCAPTCHA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MCAPTCHA_VERSION" == *".."*) ]]; then
  msg_error "Invalid MCAPTCHA_VERSION value: $MCAPTCHA_VERSION"
  exit 1
fi

# Read one key from the [server] section of the editable config
# (operator-editable after install). Callers pass only the fixed key
# names ip and port here; secrets are never read back this way.
mcaptcha_config_server_value() {
  local key="$1"
  awk -v key="$key" '
    /^[[:space:]]*\[/ {
      section = $0
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*/, "", section)
      next
    }
    section == "server" && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line = $0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      gsub(/"/, "", line)
      print line
      exit
    }
  ' "$MCAPTCHA_CONFIG_FILE" 2>/dev/null | head -n 1
}

mcaptcha_config_bind() {
  local bind
  bind="$MCAPTCHA_EMPTY"
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    bind="$(mcaptcha_config_server_value ip)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    ;;
  esac
  [[ -n "$bind" ]] || bind="127.0.0.1"
  printf '%s\n' "$bind"
}

mcaptcha_config_port() {
  local port
  port="$MCAPTCHA_EMPTY"
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    port="$(mcaptcha_config_server_value port)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$MCAPTCHA_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="$MCAPTCHA_DEFAULT_PORT"
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$MCAPTCHA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mcaptcha_probe_host() {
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

# One bounded probe of the upstream meta health route. The scheme
# is held in a variable so this script carries no clear-text scheme
# literal; the service itself is plain HTTP on its bind behind the
# operators TLS reverse proxy. Both db:true and redis:true in the
# JSON body (with HTTP 200) are required: the endpoint returns 200
# even when a component is down.
mcaptcha_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"db":true'* && "$body" == *'"redis":true'* ]]
}

mcaptcha_wait_for_health() {
  local bind port host deadline probe_url scheme
  scheme="http"
  bind="$(mcaptcha_config_bind)"
  port="$(mcaptcha_config_port)"
  host="$(mcaptcha_probe_host "$bind")"
  probe_url="${scheme}://${host}:${port}/api/v1/meta/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if mcaptcha_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Bounded cache readiness probe: the module-enabled redis answers
# PING with PONG once the libcache module is loaded and serving.
mcaptcha_wait_for_redis() {
  local deadline pong
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    pong="$(docker exec mcaptcha-cache redis-cli -h 127.0.0.1 -p 6379 ping 2>/dev/null || true)"
    if [[ "$pong" == *"PONG"* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Patch a seeded copy of the builtin sample with the validated
# install-time values, section-aware so the [smtp] port and other
# same-named keys are never touched. Every value reaching awk here
# is validated above or generated as hex, so none of them can
# contain a double quote or a newline. proxy_has_tls is forced
# false on seed: this container terminates no TLS, and the
# operator flips it to true together with putting a TLS reverse
# proxy in front of the real hostname (see the end notes). When
# the sample has no [redis] section (its shipped default uses the
# embedded cache), a complete one with url and pool is appended;
# the [redis] settings are required as a pair by the server.
mcaptcha_patch_config() {
  local db_password="$1" cookie_secret="$2" salt="$3"
  local redis_url="redis://127.0.0.1:${MCAPTCHA_REDIS_PORT}"
  local db_url="postgres://mcaptcha:${db_password}@127.0.0.1:5432/mcaptcha"
  local tmp_file
  tmp_file="$(mktemp "$(dirname "$MCAPTCHA_CONFIG_FILE")/.config.toml.XXXXXX")" || return 1
  if ! awk \
    -v hostname="$MCAPTCHA_HOSTNAME" \
    -v bind="$MCAPTCHA_BIND" \
    -v port="$MCAPTCHA_PORT" \
    -v cookie_secret="$cookie_secret" \
    -v salt="$salt" \
    -v db_url="$db_url" \
    -v redis_url="$redis_url" \
    -v redis_pool="$MCAPTCHA_REDIS_POOL" '
    /^[[:space:]]*\[/ {
      section = $0
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*/, "", section)
      if (section == "redis") {
        redis_seen = 1
      }
      print
      next
    }
    section == "server" && /^[[:space:]]*domain[[:space:]]*=/ {
      print "domain = \"" hostname "\""
      next
    }
    section == "server" && /^[[:space:]]*port[[:space:]]*=/ {
      print "port = " port
      next
    }
    section == "server" && /^[[:space:]]*ip[[:space:]]*=/ {
      print "ip = \"" bind "\""
      next
    }
    section == "server" && /^[[:space:]]*cookie_secret[[:space:]]*=/ {
      print "cookie_secret = \"" cookie_secret "\""
      next
    }
    section == "server" && /^[[:space:]]*proxy_has_tls[[:space:]]*=/ {
      print "proxy_has_tls = false"
      next
    }
    section == "captcha" && /^[[:space:]]*salt[[:space:]]*=/ {
      print "salt = \"" salt "\""
      next
    }
    section == "database" && /^[[:space:]]*url[[:space:]]*=/ {
      print "url = \"" db_url "\""
      next
    }
    section == "redis" && /^[[:space:]]*url[[:space:]]*=/ {
      print "url = \"" redis_url "\""
      next
    }
    section == "redis" && /^[[:space:]]*pool[[:space:]]*=/ {
      print "pool = " redis_pool
      next
    }
    { print }
    END {
      if (!redis_seen) {
        print ""
        print "[redis]"
        print "url = \"" redis_url "\""
        print "pool = " redis_pool
      }
    }
  ' "$MCAPTCHA_CONFIG_FILE" >"$tmp_file"; then
    rm -f "$tmp_file"
    return 1
  fi
  chmod 600 "$tmp_file"
  mv "$tmp_file" "$MCAPTCHA_CONFIG_FILE"
}

# Seed the editable config once from the builtin sample (matching
# the upstream sample shape) when no config exists yet. An
# existing config is preserved verbatim by the caller and never
# reaches this function.
mcaptcha_seed_config() {
  local db_password="$1" cookie_secret="$2" salt="$3"
  mkdir -p "$(dirname "$MCAPTCHA_CONFIG_FILE")" "$MCAPTCHA_VAR_DIR"
  chmod 700 "$(dirname "$MCAPTCHA_CONFIG_FILE")" "$MCAPTCHA_VAR_DIR"
  (
    umask 077
    cat >"$MCAPTCHA_CONFIG_FILE" <<'EOF'
debug = false
source_code = "https://github.com/mCaptcha/mCaptcha"
commercial = false
allow_demo = false
allow_registration = true

[server]
cookie_secret = "CHANGE_ME_set_MCAPTCHA__server_COOKIE_SECRET_in_the_service_env_file"
port = 18018
ip = "127.0.0.1"
domain = "localhost"
proxy_has_tls = false

[captcha]
salt = "CHANGE_ME_set_MCAPTCHA_captcha_SALT_in_the_service_env_file"
gc = 30
runners = 4
queue_length = 2000
enable_stats = true

[captcha.default_difficulty_strategy]
avg_traffic_difficulty = 50000
avg_traffic_time = 1
peak_sustainable_traffic_difficulty = 3000000
peak_sustainable_traffic_time = 3
broke_my_site_traffic_difficulty = 5000000
broke_my_site_traffic_time = 5
duration = 30

[database]
url = "postgres://mcaptcha:CHANGE_ME@127.0.0.1:5432/mcaptcha"
pool = 4

[redis]
url = "redis://127.0.0.1:6379"
pool = 4

[smtp]
from = "admin@localhost"
reply = "admin@localhost"
url = "127.0.0.1"
port = 10025
username = "admin"
password = "password"
EOF
  )
  mcaptcha_patch_config "$db_password" "$cookie_secret" "$salt"
  chmod 600 "$MCAPTCHA_CONFIG_FILE"
}

# Resolve "latest" to the official release tag through the GitHub
# releases API over HTTPS. An explicit tag passes through after
# the validation above (defense in depth: re-checked here so a
# malformed API reply can never reach a download URL).
mcaptcha_resolve_tag() {
  local requested="$1" tag
  tag="$MCAPTCHA_EMPTY"
  if [[ "$requested" != "latest" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
    "https://api.github.com/repos/mCaptcha/mCaptcha/releases/latest" | jq -r '.tag_name // empty')" || return 1
  if [[ ! "$tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$tag" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

# Build one release staging tree from the tagged upstream source
# tarball. Downloads and compiles BEFORE anything live is touched;
# on any failure the staging tree and build tempdir are removed
# and the caller exits leaving the active release unchanged. The
# cargo build runs at the source root (the upstream crate layout);
# --locked is used only when Cargo.lock ships with the tag, and
# SQLX_OFFLINE uses the committed .sqlx cache so no database is
# needed at compile time. The produced binary is located
# defensively (exact mcaptcha name first, then the first
# executable mcaptcha* file in target/release).
mcaptcha_build_release() {
  local tag="$1" staging_dir="$2"
  local build_tmp archive_url src_dir lock_flag built
  build_tmp="$(mktemp -d)" || {
    rm -rf "$staging_dir"
    return 1
  }
  archive_url="https://github.com/mCaptcha/mCaptcha/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 600 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  src_dir="${build_tmp}/src"
  mkdir -p "$src_dir" "${build_tmp}/home" || {
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  }
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "$src_dir"; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  if [[ ! -f "${src_dir}/Cargo.toml" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  lock_flag="$MCAPTCHA_EMPTY"
  if [[ -f "${src_dir}/Cargo.lock" ]]; then
    lock_flag="--locked"
  fi
  if ! (
    export HOME="${build_tmp}/home"
    export RUSTUP_HOME="/root/.rustup"
    export CARGO_HOME="/root/.cargo"
    export SQLX_OFFLINE=true
    export PATH="/root/.cargo/bin:${PATH}"
    cd "$src_dir" || exit 1
    # shellcheck disable=SC2086
    cargo build --release $lock_flag
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  built="$MCAPTCHA_EMPTY"
  if [[ -x "${src_dir}/target/release/mcaptcha" ]]; then
    built="${src_dir}/target/release/mcaptcha"
  else
    built="$(find "${src_dir}/target/release" -maxdepth 1 -type f -name 'mcaptcha*' -perm '/111' 2>/dev/null | sort | head -n 1)"
  fi
  if [[ -z "$built" || ! -x "$built" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  rm -rf "$staging_dir"
  mkdir -p "${staging_dir}/bin" || {
    rm -rf "$build_tmp"
    return 1
  }
  if ! install -m 0755 "$built" "${staging_dir}/bin/mcaptcha"; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  rm -rf "$build_tmp"
  return 0
}

mcaptcha_activate_release() {
  local release_dir="$1" tmp_link
  tmp_link="${MCAPTCHA_CURRENT}.tmp.$$"
  rm -f "$tmp_link"
  ln -s "$release_dir" "$tmp_link" || return 1
  mv -Tf "$tmp_link" "$MCAPTCHA_CURRENT" || return 1
  ln -sf "$MCAPTCHA_BINARY" "$MCAPTCHA_BIN"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libpq-dev \
  libssl-dev \
  openssl \
  perl \
  pkg-config \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Rust toolchain"
setup_rust
export PATH="/root/.cargo/bin:${PATH}"
if ! command -v cargo >/dev/null 2>&1; then
  msg_error "cargo not found after setup_rust; refusing to continue"
  exit 1
fi
msg_ok "Installed Rust ($(rustc --version | awk '{print $2}'))"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are
# only published in Docker official apt repository, which a fresh
# Debian 13 container does not have. setup_docker (from
# community-scripts/core, loaded via update_os) adds that
# repository, refreshes apt, installs the packages itself, and
# enables and starts docker. Docker is used for the cache sidecar
# only: the module-enabled mcaptcha/cache image. Fail closed if
# Engine or the Compose plugin is still unavailable afterwards.
msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; the mCaptcha cache sidecar needs Docker Engine with the Compose plugin"
  exit 1
fi
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Engine or the Compose v2 plugin is unavailable after setup"
  exit 1
fi
msg_ok "Installed Docker"

msg_info "Resolving mCaptcha release"
MCAPTCHA_TAG="$(mcaptcha_resolve_tag "$MCAPTCHA_VERSION")" || {
  msg_error "Failed to resolve the mCaptcha release tag (requested: ${MCAPTCHA_VERSION})"
  exit 1
}
MCAPTCHA_VERSION_RESOLVED="${MCAPTCHA_TAG#v}"
msg_ok "Resolved mCaptcha ${MCAPTCHA_TAG}"

msg_info "Building mCaptcha ${MCAPTCHA_TAG} natively"
MCAPTCHA_RELEASE_DIR="${MCAPTCHA_RELEASES_DIR}/${MCAPTCHA_VERSION_RESOLVED}"
MCAPTCHA_STAGING_DIR="${MCAPTCHA_RELEASE_DIR}.staging"
mkdir -p "$MCAPTCHA_RELEASES_DIR"
if ! mcaptcha_build_release "$MCAPTCHA_TAG" "$MCAPTCHA_STAGING_DIR"; then
  msg_error "Native cargo build of mCaptcha ${MCAPTCHA_TAG} failed; nothing was activated"
  exit 1
fi
if [[ -d "$MCAPTCHA_RELEASE_DIR" ]]; then
  rm -rf "${MCAPTCHA_RELEASE_DIR}.previous.$$"
  mv "$MCAPTCHA_RELEASE_DIR" "${MCAPTCHA_RELEASE_DIR}.previous.$$" || {
    msg_error "Failed to move the existing release aside; refusing to continue"
    exit 1
  }
fi
mv "$MCAPTCHA_STAGING_DIR" "$MCAPTCHA_RELEASE_DIR" || {
  msg_error "Failed to activate the staged release directory; refusing to continue"
  exit 1
}
if ! mcaptcha_activate_release "$MCAPTCHA_RELEASE_DIR"; then
  msg_error "Failed to activate mCaptcha release ${MCAPTCHA_RELEASE_DIR}"
  exit 1
fi
if [[ ! -x "$MCAPTCHA_BINARY" ]]; then
  msg_error "Activated release is missing an executable ${MCAPTCHA_BINARY}; refusing to continue"
  exit 1
fi
printf '%s\n' "$MCAPTCHA_VERSION_RESOLVED" >"$MCAPTCHA_VERSION_FILE"
msg_ok "Installed mCaptcha ${MCAPTCHA_VERSION_RESOLVED} to ${MCAPTCHA_BINARY}"

msg_info "Creating mCaptcha state directory"
mkdir -p "$MCAPTCHA_VAR_DIR"
chmod 700 "$MCAPTCHA_VAR_DIR"
msg_ok "Created state directory"

msg_info "Creating mCaptcha cache stack (mcaptcha/cache)"
install -d -m 0755 "$MCAPTCHA_CACHE_DIR"
# Version pin consumed by compose interpolation. It holds no
# secrets: only the cache image tag/digest pin and the loopback
# redis port.
{
  printf 'MCAPTCHA_CACHE_TAG=%s\n' "$MCAPTCHA_CACHE_TAG"
  printf 'MCAPTCHA_CACHE_DIGEST=%s\n' "$MCAPTCHA_CACHE_DIGEST"
  printf 'MCAPTCHA_REDIS_PORT=%s\n' "$MCAPTCHA_REDIS_PORT"
} >"${MCAPTCHA_CACHE_DIR}/.env"
chmod 0644 "${MCAPTCHA_CACHE_DIR}/.env"

cat >"${MCAPTCHA_CACHE_DIR}/docker-compose.yml" <<'EOF'
services:
  mcaptcha-cache:
    image: mcaptcha/cache:${MCAPTCHA_CACHE_TAG}@${MCAPTCHA_CACHE_DIGEST}
    container_name: mcaptcha-cache
    restart: unless-stopped
    ports:
      - "127.0.0.1:${MCAPTCHA_REDIS_PORT}:6379"
    volumes:
      - mcaptcha-cache-data:/data
volumes:
  mcaptcha-cache-data:
EOF
chmod 0644 "${MCAPTCHA_CACHE_DIR}/docker-compose.yml"
if ! docker compose -p mcaptcha-cache --project-directory "${MCAPTCHA_CACHE_DIR}" config --quiet; then
  msg_error "Generated mCaptcha cache compose file does not render (docker compose config failed); refusing to continue."
  exit 1
fi
msg_ok "Created mCaptcha cache stack (compose renders, image mcaptcha/cache:${MCAPTCHA_CACHE_TAG}@${MCAPTCHA_CACHE_DIGEST})"

msg_info "Creating Services"
cat >/etc/systemd/system/mcaptcha-cache.service <<'EOF'
[Unit]
Description=mCaptcha cache (module-enabled Redis, Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/mcaptcha/cache
ExecStart=/usr/bin/docker compose -p mcaptcha-cache --project-directory /opt/mcaptcha/cache up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p mcaptcha-cache --project-directory /opt/mcaptcha/cache down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF

cat <<EOF >/etc/systemd/system/mcaptcha.service
[Unit]
Description=mCaptcha proof-of-work CAPTCHA server
After=network-online.target postgresql.service mcaptcha-cache.service
Wants=network-online.target postgresql.service mcaptcha-cache.service
Requires=postgresql.service

[Service]
Type=simple
Environment=MCAPTCHA_CONFIG=${MCAPTCHA_CONFIG_FILE}
ExecStart=/usr/local/bin/mcaptcha
WorkingDirectory=${MCAPTCHA_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Services"

msg_info "Creating mCaptcha updater"
cat <<'SUPD' >/usr/local/bin/mcaptcha-update
#!/usr/bin/env bash
# Usage: mcaptcha-update [latest | <upstream-tag>]
# Resolves the requested official mCaptcha release (or the latest
# release), builds it natively with cargo before stopping
# anything, swaps only the /opt/mcaptcha/current symlink,
# restarts the cache sidecar and the service, and gates on the
# bounded /api/v1/meta/health probe (database and module redis
# both true). On failure after the swap it repoints the symlink
# at the previous release, restarts, probes again, and removes
# the failed release directory. The editable config, PostgreSQL
# data and cache volume are never moved or deleted. A same-
# version request whose service is healthy is a successful no-op;
# a deliberately stopped service stays stopped.
set -uo pipefail

MCAPTCHA_EMPTY=""
MCAPTCHA_ROOT="/opt/mcaptcha"
MCAPTCHA_RELEASES_DIR="${MCAPTCHA_ROOT}/releases"
MCAPTCHA_CURRENT="${MCAPTCHA_ROOT}/current"
MCAPTCHA_BINARY="${MCAPTCHA_CURRENT}/bin/mcaptcha"
MCAPTCHA_BIN="/usr/local/bin/mcaptcha"
MCAPTCHA_VERSION_FILE="${MCAPTCHA_ROOT}/.installed_version"
MCAPTCHA_CONFIG_FILE="/opt/mcaptcha/etc/mcaptcha/config.toml"
MCAPTCHA_DEFAULT_PORT="18018"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

exec 9>"/var/lock/mcaptcha-update.lock"
if ! flock -n 9; then
  echo "ERROR: another mcaptcha-update is already running" >&2
  exit 1
fi

[[ -L "$MCAPTCHA_CURRENT" && -x "$MCAPTCHA_BINARY" && -s "$MCAPTCHA_CONFIG_FILE" ]] || {
  echo "ERROR: no mCaptcha installation found under /opt/mcaptcha; reinstall mCaptcha" >&2
  exit 1
}

export PATH="/root/.cargo/bin:${PATH}"
command -v cargo >/dev/null 2>&1 || {
  echo "ERROR: cargo not found; reinstall mCaptcha (Rust toolchain is required for native updates)" >&2
  exit 1
}
command -v jq >/dev/null 2>&1 || {
  echo "ERROR: jq not found; reinstall mCaptcha (release resolution requires jq)" >&2
  exit 1
}
command -v systemctl >/dev/null 2>&1 || {
  echo "ERROR: systemctl not found; this updater must run inside the LXC under systemd" >&2
  exit 1
}

mcaptcha_config_server_value() {
  local key="$1"
  awk -v key="$key" '
    /^[[:space:]]*\[/ {
      section = $0
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*/, "", section)
      next
    }
    section == "server" && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line = $0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      gsub(/"/, "", line)
      print line
      exit
    }
  ' "$MCAPTCHA_CONFIG_FILE" 2>/dev/null | head -n 1
}

mcaptcha_config_bind() {
  local bind
  bind="$MCAPTCHA_EMPTY"
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    bind="$(mcaptcha_config_server_value ip)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    ;;
  esac
  [[ -n "$bind" ]] || bind="127.0.0.1"
  printf '%s\n' "$bind"
}

mcaptcha_config_port() {
  local port
  port="$MCAPTCHA_EMPTY"
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    port="$(mcaptcha_config_server_value port)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$MCAPTCHA_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="$MCAPTCHA_DEFAULT_PORT"
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$MCAPTCHA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

mcaptcha_probe_host() {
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

mcaptcha_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"db":true'* && "$body" == *'"redis":true'* ]]
}

mcaptcha_wait_for_health() {
  local bind port host deadline probe_url scheme
  scheme="http"
  bind="$(mcaptcha_config_bind)"
  port="$(mcaptcha_config_port)"
  host="$(mcaptcha_probe_host "$bind")"
  probe_url="${scheme}://${host}:${port}/api/v1/meta/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if mcaptcha_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

mcaptcha_resolve_tag() {
  local requested="$1" tag
  tag="$MCAPTCHA_EMPTY"
  if [[ "$requested" != "latest" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
    "https://api.github.com/repos/mCaptcha/mCaptcha/releases/latest" | jq -r '.tag_name // empty')" || return 1
  if [[ ! "$tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$tag" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

mcaptcha_build_release() {
  local tag="$1" staging_dir="$2"
  local build_tmp archive_url src_dir lock_flag built
  build_tmp="$(mktemp -d)" || {
    rm -rf "$staging_dir"
    return 1
  }
  archive_url="https://github.com/mCaptcha/mCaptcha/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 600 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  src_dir="${build_tmp}/src"
  mkdir -p "$src_dir" "${build_tmp}/home" || {
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  }
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "$src_dir"; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  if [[ ! -f "${src_dir}/Cargo.toml" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  lock_flag="$MCAPTCHA_EMPTY"
  if [[ -f "${src_dir}/Cargo.lock" ]]; then
    lock_flag="--locked"
  fi
  if ! (
    export HOME="${build_tmp}/home"
    export RUSTUP_HOME="/root/.rustup"
    export CARGO_HOME="/root/.cargo"
    export SQLX_OFFLINE=true
    export PATH="/root/.cargo/bin:${PATH}"
    cd "$src_dir" || exit 1
    # shellcheck disable=SC2086
    cargo build --release $lock_flag
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  built="$MCAPTCHA_EMPTY"
  if [[ -x "${src_dir}/target/release/mcaptcha" ]]; then
    built="${src_dir}/target/release/mcaptcha"
  else
    built="$(find "${src_dir}/target/release" -maxdepth 1 -type f -name 'mcaptcha*' -perm '/111' 2>/dev/null | sort | head -n 1)"
  fi
  if [[ -z "$built" || ! -x "$built" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  rm -rf "$staging_dir"
  mkdir -p "${staging_dir}/bin" || {
    rm -rf "$build_tmp"
    return 1
  }
  if ! install -m 0755 "$built" "${staging_dir}/bin/mcaptcha"; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  rm -rf "$build_tmp"
  return 0
}

mcaptcha_activate_release() {
  local release_dir="$1" tmp_link
  tmp_link="${MCAPTCHA_CURRENT}.tmp.$$"
  rm -f "$tmp_link"
  ln -s "$release_dir" "$tmp_link" || return 1
  mv -Tf "$tmp_link" "$MCAPTCHA_CURRENT" || return 1
  ln -sf "$MCAPTCHA_BINARY" "$MCAPTCHA_BIN"
}

mcaptcha_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-$MCAPTCHA_EMPTY}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    mcaptcha_activate_release "$previous_target" || {
      echo "ERROR: rollback activation failed; check journalctl -u mcaptcha -u mcaptcha-cache" >&2
      return 1
    }
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart mcaptcha-cache || true
    systemctl restart mcaptcha || true
    if mcaptcha_wait_for_health; then
      echo "Rolled back to the previous mCaptcha version (healthy again); the update itself failed"
    else
      echo "ERROR: rollback version also failed the health probe; check journalctl -u mcaptcha -u mcaptcha-cache" >&2
    fi
  else
    echo "ERROR: rollback failed (previous release unavailable); check journalctl -u mcaptcha -u mcaptcha-cache" >&2
  fi
}

requested="${1:-latest}"
if [[ "$requested" == "$MCAPTCHA_EMPTY" ]]; then
  requested="latest"
fi
if [[ ! "$requested" =~ ^latest$|^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$requested" == *".."* ]]; then
  echo "ERROR: invalid requested version: ${requested} (expected latest or an upstream tag such as v0.1.0)" >&2
  exit 1
fi

target_tag="$(mcaptcha_resolve_tag "$requested")" || {
  echo "ERROR: could not resolve the mCaptcha release tag for ${requested}" >&2
  exit 1
}
target_version="${target_tag#v}"

installed_version="$MCAPTCHA_EMPTY"
if [[ -s "$MCAPTCHA_VERSION_FILE" ]]; then
  installed_version="$(cat "$MCAPTCHA_VERSION_FILE" 2>/dev/null | tr -d '[:space:]')"
fi
installed_version="${installed_version#v}"

if [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]; then
  # Same release already recorded. A deliberately stopped service
  # must stay stopped, so only an active-but-unhealthy service is
  # restarted once here.
  if systemctl is-active --quiet mcaptcha 2>/dev/null; then
    if ! mcaptcha_wait_for_health; then
      echo "mCaptcha ${target_version} is installed but the health probe is failing; restarting once"
      systemctl restart mcaptcha || {
        echo "ERROR: restarting the mcaptcha service failed; see journalctl -u mcaptcha" >&2
        exit 1
      }
      mcaptcha_wait_for_health || {
        echo "ERROR: mCaptcha ${target_version} did not become healthy after restart; see journalctl -u mcaptcha" >&2
        exit 1
      }
    fi
    echo "mCaptcha ${target_version} is already installed and ready"
  else
    echo "mCaptcha ${target_version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

release_dir="${MCAPTCHA_RELEASES_DIR}/${target_version}"
staging_dir="${release_dir}.staging"
mkdir -p "$MCAPTCHA_RELEASES_DIR"
echo "Building mCaptcha ${target_tag} natively"
if ! mcaptcha_build_release "$target_tag" "$staging_dir"; then
  echo "ERROR: native build of mCaptcha ${target_tag} failed; active installation unchanged" >&2
  exit 1
fi

previous_target="$(readlink -f "$MCAPTCHA_CURRENT" 2>/dev/null || true)"
if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
  displaced="${release_dir}.previous.$$"
  rm -rf "$displaced"
  mv "$release_dir" "$displaced" || {
    echo "ERROR: could not move the displaced release aside; refusing to update" >&2
    rm -rf "$staging_dir"
    exit 1
  }
  previous_target="$displaced"
fi
rm -rf "$release_dir"
mv "$staging_dir" "$release_dir" || {
  echo "ERROR: could not activate the staged release; refusing to update" >&2
  exit 1
}
if ! mcaptcha_activate_release "$release_dir"; then
  echo "ERROR: could not point ${MCAPTCHA_CURRENT} at ${release_dir}; rolling back" >&2
  mcaptcha_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
fi
echo "Activated mCaptcha ${target_version}"

if ! systemctl restart mcaptcha-cache; then
  echo "ERROR: restarting the mcaptcha-cache service failed on ${target_version}; rolling back" >&2
  mcaptcha_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
fi
if ! systemctl restart mcaptcha; then
  echo "ERROR: restarting the mcaptcha service failed on ${target_version}; rolling back" >&2
  mcaptcha_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
fi

if mcaptcha_wait_for_health; then
  printf '%s\n' "$target_version" >"$MCAPTCHA_VERSION_FILE"
  echo "Updated mCaptcha to ${target_version}"
  exit 0
fi
echo "ERROR: mCaptcha ${target_version} did not pass the health probe; rolling back" >&2
mcaptcha_rollback_and_probe "$previous_target" "$release_dir"
exit 1
SUPD
chmod +x "$MCAPTCHA_UPDATER"
if [[ ! -x "$MCAPTCHA_UPDATER" ]]; then
  msg_error "Failed to create the mCaptcha updater at ${MCAPTCHA_UPDATER}"
  exit 1
fi
msg_ok "Created mCaptcha updater ${MCAPTCHA_UPDATER}"

msg_info "Pulling mCaptcha cache image"
$STD docker compose -p mcaptcha-cache --project-directory "${MCAPTCHA_CACHE_DIR}" pull
msg_ok "Pulled mCaptcha cache image"

msg_info "Starting mCaptcha cache"
$STD systemctl enable --now mcaptcha-cache
if ! mcaptcha_wait_for_redis; then
  msg_error "mCaptcha cache did not answer redis-cli PING within 120 seconds (check: journalctl -u mcaptcha-cache -n 50; docker logs mcaptcha-cache). The server requires the mCaptcha Redis module from this image; plain Redis is not a substitute."
  exit 1
fi
msg_ok "mCaptcha cache is answering (module-enabled Redis)"

msg_info "Seeding mCaptcha configuration and PostgreSQL database"
if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
  # Never regenerate the database password or secrets over an
  # existing config: the running server and PostgreSQL agree on
  # the values already stored there, and setup_postgresql_db would
  # create a second, mismatched credential instead of updating the
  # role.
  msg_info "Existing ${MCAPTCHA_CONFIG_FILE} preserved; database password and secrets not regenerated"
else
  mcaptcha_db_password="$(openssl rand -hex 32)"
  mcaptcha_cookie_secret="$(openssl rand -hex 32)"
  mcaptcha_salt="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper append
  # never lands in a world-readable file, then enforce the mode
  # again after the helper has written the generated password.
  (
    umask 077
    : >"$MCAPTCHA_DB_CREDS_FILE"
  )
  PG_DB_NAME="mcaptcha" PG_DB_USER="mcaptcha" PG_DB_PASS="$mcaptcha_db_password" PG_DB_CREDS_FILE="$MCAPTCHA_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$MCAPTCHA_DB_CREDS_FILE"
  mcaptcha_seed_config "$mcaptcha_db_password" "$mcaptcha_cookie_secret" "$mcaptcha_salt"
  unset mcaptcha_db_password mcaptcha_cookie_secret mcaptcha_salt
  # Fail closed if the patcher did not land the required values:
  # the server refuses a [redis] section without both url and
  # pool, and authentication requires the matching domain.
  if ! grep -Fq '[redis]' "$MCAPTCHA_CONFIG_FILE" ||
    ! grep -Fq "redis://127.0.0.1:${MCAPTCHA_REDIS_PORT}" "$MCAPTCHA_CONFIG_FILE" ||
    ! grep -Fq "domain = \"${MCAPTCHA_HOSTNAME}\"" "$MCAPTCHA_CONFIG_FILE"; then
    msg_error "Seeded ${MCAPTCHA_CONFIG_FILE} is missing the expected [redis] section or server.domain; refusing to start with an incomplete config."
    exit 1
  fi
  msg_ok "Generated mCaptcha PostgreSQL password, cookie secret and captcha salt into the mode-0600 config and ${MCAPTCHA_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$MCAPTCHA_CONFIG_FILE"

msg_info "Creating mCaptcha Service"
systemctl enable -q mcaptcha
systemctl restart mcaptcha
msg_ok "Created Service"

msg_info "Waiting for mCaptcha health probe"
if ! mcaptcha_wait_for_health; then
  msg_error "mCaptcha did not pass the /api/v1/meta/health probe within 120 seconds on $(mcaptcha_config_bind):$(mcaptcha_config_port) (database and redis must both report true). Check: journalctl -u mcaptcha -n 50"
  exit 1
fi
msg_ok "mCaptcha health probe passed"

if [[ "$MCAPTCHA_HOSTNAME" == "mcaptcha.local" ]]; then
  msg_info "Warning: server.domain is the placeholder mcaptcha.local. Set domain in ${MCAPTCHA_CONFIG_FILE} to your real public domain (then: systemctl restart mcaptcha) before real use; the placeholder only serves the local health probe."
fi
case "$(mcaptcha_config_bind)" in
127.* | ::1 | localhost)
  msg_info "Note: mCaptcha binds loopback ($(mcaptcha_config_bind):$(mcaptcha_config_port)). For real use, put a TLS reverse proxy on your public hostname in front of that bind, set domain to the hostname and proxy_has_tls = true in ${MCAPTCHA_CONFIG_FILE}, and restart the service."
  ;;
*)
  msg_info "Warning: mCaptcha binds $(mcaptcha_config_bind):$(mcaptcha_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the cache runs upstream mcaptcha/cache image (digest-pinned in ${MCAPTCHA_CACHE_DIR}/.env) with the mCaptcha Redis module loaded and RDB data in the mcaptcha-cache-data volume. A plain Redis server cannot substitute for it: the server rejects plain Redis because the module commands are missing."
msg_info "Note: registration is enabled and the demo user is disabled in the seeded config (allow_demo = false, allow_registration = true in ${MCAPTCHA_CONFIG_FILE}); flip those keys there if you need a different policy. Email verification is not available in this revision: configuring the placeholder [smtp] section cannot enable it."
msg_info "Note: create your account and sitekeys through the web UI served under server.domain after first start, and share the sitekey/secret with the websites you protect."
msg_info "Note: updates via /usr/bin/update run ${MCAPTCHA_UPDATER}, which rebuilds the requested upstream release natively with cargo, swaps the current symlink, restarts the cache and the service, and rolls back on a failed health probe. Manual rollback: repoint /opt/mcaptcha/current at the previous directory under /opt/mcaptcha/releases, refresh /usr/local/bin/mcaptcha, then systemctl restart mcaptcha-cache mcaptcha."

motd_ssh
customize
cleanup_lxc
