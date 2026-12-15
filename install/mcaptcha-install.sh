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
#   MCAPTCHA_VERSION      Tap package version (default:
#                         0.1.0.20251007083441-gitb215a41, the version
#                         pinned by the homebrew-tap formula;
#                         "latest" resolves from the tap manifest)
#   MCAPTCHA_HOSTNAME     Public domain written to server.domain in
#                         the seeded config (default:
#                         var_mcaptcha_hostname from the ct script,
#                         else the placeholder mcaptcha.local).
#                         Authentication only works when it matches
#                         the hostname the service is served under.
#   MCAPTCHA_BIND         Listen address written to server.ip
#                         (default: 127.0.0.1, the tap formula service
#                         bind. Set 0.0.0.0 or a LAN address only
#                         behind a TLS reverse proxy / trusted
#                         network: the server speaks plain HTTP.)
#   MCAPTCHA_PORT         Listen port (default: 18018, the tap
#                         registry port; upstream's default is 7000)
#   MCAPTCHA_REDIS_PORT   Loopback host port the cache container
#                         publishes Redis on (default: 6379). The
#                         container itself only ever listens inside
#                         the compose network / on this loopback map.
#   MCAPTCHA_REDIS_POOL   [redis] pool size in the seeded config
#                         (default: 4, the formula/upstream sample)
#   MCAPTCHA_CACHE_TAG    mcaptcha/cache image tag (default: latest)
#   MCAPTCHA_CACHE_DIGEST Digest pin for the cache image (default:
#                         the digest re-verified live below). The
#                         image must be upstream's mcaptcha/cache
#                         deployment: it is a Redis server with the
#                         mCaptcha Redis module loaded
# (--loadmodule /usr/lib/redis/modules/libcache.so). A plain Redis
#                         server is rejected by mCaptcha at startup,
#                         so this installer never deploys plain Redis.
#   TAP_ARCH              Tap package arch (default: linux-x86_64,
#                         the only arch the standalone pipeline
#                         publishes for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package mcaptcha-latest rolling
#                         release, or mcaptcha-<version> when a
#                         version is pinned)
# PostgreSQL 16 runs natively in this container (core setup_postgresql /
# setup_postgresql_db), as with the Lemmy installer; the binary's
# embedded sqlx migrations run against it at first start. Only the
# cache sidecar runs in Docker: Docker-in-LXC with nesting and keyctl
# (set by ct/mcaptcha.sh) serves the digest-pinned mcaptcha/cache
# image from the compose stack in /opt/mcaptcha/cache, published on
# loopback only, with its RDB data in the mcaptcha-cache-data volume.
# The standalone tap package runs no post_install step, so it never
# creates the formula's etc/mcaptcha/config.toml and the binary does
# not search share/mcaptcha/config.toml: this installer copies the
# packaged share sample to the stable writable config below, patches
# it (domain/bind/port, generated cookie secret and captcha salt,
# database URL, and a complete [redis] section it appends because the
# sample deliberately ships the embedded cache), and points
# MCAPTCHA_CONFIG at the copy exactly like the formula service does.
# The database password, cookie secret and salt are generated once
# (openssl rand -hex 32) into the mode-0600 config and are never
# regenerated over an existing config.
MCAPTCHA_VERSION="${MCAPTCHA_VERSION:-0.1.0.20251007083441-gitb215a41}"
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
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable editable config outside the versioned tap keg. It mirrors the
# formula etc/mcaptcha/config.toml path but, unlike the keg copy,
# survives 'current' swaps. It holds the PostgreSQL password and the
# generated secrets, so it is mode 0600.
MCAPTCHA_CONFIG_FILE="/opt/mcaptcha/etc/mcaptcha/config.toml"
MCAPTCHA_VAR_DIR="/opt/mcaptcha/var/mcaptcha"
MCAPTCHA_CACHE_DIR="/opt/mcaptcha/cache"
MCAPTCHA_DB_CREDS_FILE="/root/mcaptcha-db-credentials.txt"
MCAPTCHA_SAMPLE_CONFIGS=("/opt/mcaptcha/current/share/mcaptcha/config.toml" "/opt/mcaptcha/current/etc/mcaptcha/config.toml")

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

case "$MCAPTCHA_PORT" in
*[!0-9]* | '')
  msg_error "Invalid MCAPTCHA_PORT value: $MCAPTCHA_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((MCAPTCHA_PORT < 1 || MCAPTCHA_PORT > 65535)); then
  msg_error "MCAPTCHA_PORT out of range (1-65535): $MCAPTCHA_PORT"
  exit 1
fi
case "$MCAPTCHA_REDIS_PORT" in
*[!0-9]* | '')
  msg_error "Invalid MCAPTCHA_REDIS_PORT value: $MCAPTCHA_REDIS_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((MCAPTCHA_REDIS_PORT < 1 || MCAPTCHA_REDIS_PORT > 65535)); then
  msg_error "MCAPTCHA_REDIS_PORT out of range (1-65535): $MCAPTCHA_REDIS_PORT"
  exit 1
fi
case "$MCAPTCHA_REDIS_POOL" in
*[!0-9]* | '')
  msg_error "Invalid MCAPTCHA_REDIS_POOL value: $MCAPTCHA_REDIS_POOL"
  exit 1
  ;;
*)
  # All-digit pool passes through; the range check below applies.
  ;;
esac
if ((MCAPTCHA_REDIS_POOL < 1 || MCAPTCHA_REDIS_POOL > 1024)); then
  msg_error "MCAPTCHA_REDIS_POOL out of range (1-1024): $MCAPTCHA_REDIS_POOL"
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
  local bind=""
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    bind="$(mcaptcha_config_server_value ip)"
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

mcaptcha_config_port() {
  local port=""
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    port="$(mcaptcha_config_server_value port)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18018"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18018"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mcaptcha_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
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

# Bounded health probe: mCaptcha answers GET /api/v1/meta/health with
# HTTP 200 once it is serving, reporting the database and redis
# component states in the JSON body ({"db":true,"redis":true} when
# healthy). The endpoint returns 200 even when a component is down,
# so both fields must be true for the probe to pass.
mcaptcha_wait_for_health() {
  local bind port host deadline body probe_url
  bind="$(mcaptcha_config_bind)"
  port="$(mcaptcha_config_port)"
  host="$(mcaptcha_probe_host "$bind")"
  probe_url="http://${host}:${port}/api/v1/meta/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    body="$(curl -fsS --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$body" == *'"db":true'* && "$body" == *'"redis":true'* ]]; then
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

# Patch a seeded copy of the packaged sample (or the builtin fallback
# below) with the validated install-time values, section-aware so the
# [smtp] port and other same-named keys are never touched. Every
# value reaching awk here is validated above or generated as hex, so
# none of them can contain a double quote or a newline.
# proxy_has_tls is forced false on seed: this container terminates no
# TLS, and the operator flips it to true together with putting a TLS
# reverse proxy in front of the real hostname (see the end notes).
# When the sample has no [redis] section (its shipped default uses
# the embedded cache), a complete one with url and pool is appended;
# the [redis] settings are required as a pair by the server.
mcaptcha_patch_config() {
  local db_password="$1" cookie_secret="$2" salt="$3"
  local redis_url="redis://127.0.0.1:${MCAPTCHA_REDIS_PORT}"
  local db_url="postgres://mcaptcha:${db_password}@127.0.0.1:5432/mcaptcha"
  local tmp_file=""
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

# Seed the editable config once (the standalone config-copy step).
# Prefer the packaged sample from the tap keg
# (share/mcaptcha/config.toml is the pristine pkgshare sample the
# formula ships; etc/mcaptcha/config.toml would only exist if a
# post_install step had run, which the standalone package does not);
# fall back to a builtin template matching the formula sample when
# neither ships.
mcaptcha_seed_config() {
  local db_password="$1" cookie_secret="$2" salt="$3" sample="" candidate
  mkdir -p "$(dirname "$MCAPTCHA_CONFIG_FILE")" "$MCAPTCHA_VAR_DIR"
  chmod 700 "$(dirname "$MCAPTCHA_CONFIG_FILE")" "$MCAPTCHA_VAR_DIR"
  for candidate in "${MCAPTCHA_SAMPLE_CONFIGS[@]}"; do
    if [[ -s "$candidate" ]]; then
      sample="$candidate"
      break
    fi
  done
  (
    umask 077
    if [[ -n "$sample" ]]; then
      cp "$sample" "$MCAPTCHA_CONFIG_FILE"
    else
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
    fi
  )
  mcaptcha_patch_config "$db_password" "$cookie_secret" "$salt"
  chmod 600 "$MCAPTCHA_CONFIG_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker. Docker is used
# for the cache sidecar only: the module-enabled mcaptcha/cache image.
setup_docker
msg_ok "Installed Docker"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (mcaptcha-latest / mcaptcha-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$MCAPTCHA_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mcaptcha-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mcaptcha-${MCAPTCHA_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing mCaptcha from the homebrew-tap standalone release"
if ! tap_pkg_install mcaptcha "$MCAPTCHA_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of mcaptcha failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=mcaptcha); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/mcaptcha/current/bin/mcaptcha ]]; then
  msg_error "Tap package activated but /opt/mcaptcha/current/bin/mcaptcha is missing or not executable."
  exit 1
fi
ln -sf /opt/mcaptcha/current/bin/mcaptcha /usr/local/bin/mcaptcha
msg_ok "Installed mCaptcha from the tap"

msg_info "Creating mCaptcha state directory"
mkdir -p "$MCAPTCHA_VAR_DIR"
chmod 700 "$MCAPTCHA_VAR_DIR"
msg_ok "Created state directory"

msg_info "Creating mCaptcha cache stack (mcaptcha/cache)"
install -d -m 0755 "$MCAPTCHA_CACHE_DIR"
# Version pin consumed by compose interpolation. It holds no secrets:
# only the cache image tag/digest pin and the loopback redis port.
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
  # Never regenerate the database password or secrets over an existing
  # config: the running server and PostgreSQL agree on the values
  # already stored there, and setup_postgresql_db would create a
  # second, mismatched credential instead of updating the role.
  msg_info "Existing ${MCAPTCHA_CONFIG_FILE} preserved; database password and secrets not regenerated"
else
  mcaptcha_db_password="$(openssl rand -hex 32)"
  mcaptcha_cookie_secret="$(openssl rand -hex 32)"
  mcaptcha_salt="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$MCAPTCHA_DB_CREDS_FILE"
  )
  PG_DB_NAME="mcaptcha" PG_DB_USER="mcaptcha" PG_DB_PASS="$mcaptcha_db_password" PG_DB_CREDS_FILE="$MCAPTCHA_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$MCAPTCHA_DB_CREDS_FILE"
  mcaptcha_seed_config "$mcaptcha_db_password" "$mcaptcha_cookie_secret" "$mcaptcha_salt"
  unset mcaptcha_db_password mcaptcha_cookie_secret mcaptcha_salt
  # Fail closed if the patcher did not land the required values: the
  # server refuses a [redis] section without both url and pool, and
  # authentication requires the matching domain.
  if ! grep -Fq '[redis]' "$MCAPTCHA_CONFIG_FILE" ||
    ! grep -Fq "redis://127.0.0.1:${MCAPTCHA_REDIS_PORT}" "$MCAPTCHA_CONFIG_FILE" ||
    ! grep -Fq "domain = \"${MCAPTCHA_HOSTNAME}\"" "$MCAPTCHA_CONFIG_FILE"; then
    msg_error "Seeded ${MCAPTCHA_CONFIG_FILE} is missing the expected [redis] section or server.domain; refusing to start with a mis-seeded config."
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
  msg_info "Note: mCaptcha binds loopback ($(mcaptcha_config_bind):$(mcaptcha_config_port), the tap formula bind on the 18018 registry port). For real use, put a TLS reverse proxy on your public hostname in front of that bind, set domain to the hostname and proxy_has_tls = true in ${MCAPTCHA_CONFIG_FILE}, and restart the service."
  ;;
*)
  msg_info "Warning: mCaptcha binds $(mcaptcha_config_bind):$(mcaptcha_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the cache runs upstream's mcaptcha/cache image (digest-pinned in ${MCAPTCHA_CACHE_DIR}/.env) with the mCaptcha Redis module loaded and RDB data in the mcaptcha-cache-data volume. A plain Redis server cannot substitute for it: the server rejects plain Redis because the module commands are missing."
msg_info "Note: registration is enabled and the demo user is disabled in the seeded config (allow_demo = false, allow_registration = true in ${MCAPTCHA_CONFIG_FILE}); flip those keys there if you need a different policy. Email verification is not available in this revision: configuring the placeholder [smtp] section cannot enable it."
msg_info "Note: create your account and sitekeys through the web UI served under server.domain after first start, and share the sitekey/secret with the websites you protect."

motd_ssh
customize
cleanup_lxc
