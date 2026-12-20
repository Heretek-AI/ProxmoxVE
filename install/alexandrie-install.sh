#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Smaug6739/Alexandrie

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Alexandrie settings. All values can be preset for unattended installs.
#   ALEXANDRIE_VERSION     Upstream tag or "latest" (default: latest)
#   ALEXANDRIE_HOST        Listen address written to the env file as HOST
#                          (default: var_alexandrie_host from the ct
#                          script, else 127.0.0.1).
#   ALEXANDRIE_PORT        Listen port (default: var_alexandrie_port from
#                          the ct script, else 18123). Must not equal the
#                          fixed internal backend port 18201.
#   ALEXANDRIE_PUBLIC_URL  Public origin used for FRONTEND_URL and
#                          NUXT_PUBLIC_BASE_URL (default: var_alexandrie_public_url
#                          or http://127.0.0.1:${PORT}).
ALEXANDRIE_VERSION="${ALEXANDRIE_VERSION:-latest}"
ALEXANDRIE_HOST="${ALEXANDRIE_HOST:-${var_alexandrie_host:-127.0.0.1}}"
ALEXANDRIE_PORT="${ALEXANDRIE_PORT:-${var_alexandrie_port:-18123}}"
ALEXANDRIE_PUBLIC_URL="${ALEXANDRIE_PUBLIC_URL:-${var_alexandrie_public_url:-}}"

ALEXANDRIE_BASE_DIR="/opt/alexandrie"
ALEXANDRIE_RELEASES_DIR="/opt/alexandrie/releases"
ALEXANDRIE_CURRENT_LINK="/opt/alexandrie/current"
ALEXANDRIE_VAR_DIR="/opt/alexandrie/var/alexandrie"
ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"
ALEXANDRIE_VERSION_FILE="/opt/alexandrie/.installed_version"
ALEXANDRIE_CREDS_FILE="/root/alexandrie-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else never reaches the env file.
alexandrie_host_valid() {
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

alexandrie_port_valid() {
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

# Bare http(s) origin with optional hostname/IPv4 and port, no path or
# trailing slash (used to construct reset links and CORS origin).
alexandrie_public_url_valid() {
  local url="$1"
  [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]
}

# Upstream ALLOW_UNSECURE=true permits plain-HTTP cookies (loopback
# default); an https:// public origin behind a TLS proxy should set
# ALLOW_UNSECURE=false so auth cookies carry Secure.
alexandrie_allow_unsecure_for_url() {
  case "$1" in
  https://*) printf 'false\n' ;;
  *) printf 'true\n' ;;
  esac
}

if ! alexandrie_port_valid ALEXANDRIE_PORT "$ALEXANDRIE_PORT"; then
  exit 1
fi
if [[ "$ALEXANDRIE_PORT" == "18201" ]]; then
  msg_error "ALEXANDRIE_PORT 18201 is reserved for the internal loopback backend; choose another port."
  exit 1
fi
if ! alexandrie_host_valid "$ALEXANDRIE_HOST"; then
  msg_error "Invalid ALEXANDRIE_HOST value: $ALEXANDRIE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ALEXANDRIE_VERSION" != "latest" && (! "$ALEXANDRIE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ALEXANDRIE_VERSION" == *".."*) ]]; then
  msg_error "Invalid ALEXANDRIE_VERSION value: $ALEXANDRIE_VERSION"
  exit 1
fi

if [[ -z "$ALEXANDRIE_PUBLIC_URL" ]]; then
  ALEXANDRIE_PUBLIC_URL="http://127.0.0.1:${ALEXANDRIE_PORT}"
fi
if ! alexandrie_public_url_valid "$ALEXANDRIE_PUBLIC_URL"; then
  msg_error "Invalid ALEXANDRIE_PUBLIC_URL value: $ALEXANDRIE_PUBLIC_URL (expected a bare http(s) origin such as https://notes.example.com, no path or trailing slash)"
  exit 1
fi

alexandrie_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ALEXANDRIE_ENV_FILE" 2>/dev/null | tail -n 1
}

alexandrie_env_host() {
  local host=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    host="$(alexandrie_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$ALEXANDRIE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

alexandrie_env_port() {
  local port=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    port="$(alexandrie_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ALEXANDRIE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ALEXANDRIE_PORT"
  fi
  printf '%s\n' "$port"
}

alexandrie_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

alexandrie_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$body" == *'"status"'* ]] || return 1
  case "$code" in
  200 | 404) return 0 ;;
  *) return 1 ;;
  esac
}

alexandrie_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(alexandrie_probe_host "$(alexandrie_env_host)")"
  port="$(alexandrie_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/auth/oidc/providers"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/auth/oidc/providers"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if alexandrie_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

alexandrie_resolve_version() {
  if [[ "$ALEXANDRIE_VERSION" != "latest" ]]; then
    printf '%s\n' "${ALEXANDRIE_VERSION#v}"
    return 0
  fi
  local tag=""
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/Smaug6739/Alexandrie/releases/latest" | jq -r '.tag_name // empty')" || return 1
  tag="${tag#v}"
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

alexandrie_write_launcher() {
  local launcher_path="$1" app_version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

ALEXANDRIE_VERSION="__VERSION__"
ALEXANDRIE_NODE="node"
ALEXANDRIE_NODE_MAJOR="26"
ALEXANDRIE_VAR_DEFAULT="/opt/alexandrie/var/alexandrie"
ALEXANDRIE_BACKEND_PORT="18201"

alexandrie_usage() {
  cat <<'USAGE'
Usage: alexandrie [command]

  (no command)  run the Go API backend and Nuxt frontend together
  backend       run only the backend (internal 127.0.0.1:18201)
  frontend      run only the Nuxt server (HOST/PORT; default
                127.0.0.1:18123, proxying /api/** to the backend)
  --help        show this help
  --version     print the installed version
USAGE
}

case "${1:-}" in
-h | --help)
  alexandrie_usage
  exit 0
  ;;
--version)
  printf 'alexandrie %s (upstream Smaug6739/Alexandrie %s)\n' \
    "$ALEXANDRIE_VERSION" "$ALEXANDRIE_VERSION"
  exit 0
  ;;
"") MODE="all" ;;
backend | frontend) MODE="$1" ;;
*)
  printf 'alexandrie: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac

ALEXANDRIE_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
ALEXANDRIE_RELEASE_DIR="$(dirname -- "$ALEXANDRIE_BIN_DIR")"
ALEXANDRIE_APP="${ALEXANDRIE_RELEASE_DIR}/libexec/alexandrie-app"
ALEXANDRIE_VAR="${ALEXANDRIE_VAR:-$ALEXANDRIE_VAR_DEFAULT}"
ALEXANDRIE_LISTEN_HOST="${HOST:-127.0.0.1}"
ALEXANDRIE_LISTEN_PORT="${PORT:-18123}"

case "$ALEXANDRIE_LISTEN_HOST" in
'' | *[!A-Za-z0-9._:-]*)
  printf 'alexandrie: error: invalid HOST: %s\n' "$ALEXANDRIE_LISTEN_HOST" >&2
  exit 1
  ;;
*)
  ;;
esac
case "$ALEXANDRIE_LISTEN_PORT" in
'' | *[!0-9]*)
  printf 'alexandrie: error: invalid PORT: %s\n' "$ALEXANDRIE_LISTEN_PORT" >&2
  exit 1
  ;;
*)
  ;;
esac
if ((ALEXANDRIE_LISTEN_PORT < 1 || ALEXANDRIE_LISTEN_PORT > 65535)); then
  printf 'alexandrie: error: PORT out of range (1-65535): %s\n' "$ALEXANDRIE_LISTEN_PORT" >&2
  exit 1
fi
if [[ "$ALEXANDRIE_LISTEN_PORT" == "$ALEXANDRIE_BACKEND_PORT" ]]; then
  printf 'alexandrie: error: PORT %s is reserved for the internal backend (127.0.0.1:%s)\n' \
    "$ALEXANDRIE_LISTEN_PORT" "$ALEXANDRIE_BACKEND_PORT" >&2
  exit 1
fi

alexandrie_require_node() {
  local node_version
  node_version="$("$ALEXANDRIE_NODE" --version 2>/dev/null || true)"
  if [[ "$node_version" != v"$ALEXANDRIE_NODE_MAJOR".* ]]; then
    printf 'alexandrie: error: requires Node %s.x; found %s (%s).\n' \
      "$ALEXANDRIE_NODE_MAJOR" "${node_version:-none}" "$ALEXANDRIE_NODE" >&2
    exit 1
  fi
}

alexandrie_require_env() {
  local missing=0 var
  for var in "$@"; do
    if [[ -z "${!var:-}" ]]; then
      printf 'alexandrie: %s is not set\n' "$var" >&2
      missing=1
    fi
  done
  if ((missing)); then
    exit 1
  fi
}

alexandrie_apply_defaults() {
  export BACKEND_PORT="$ALEXANDRIE_BACKEND_PORT"
  export DATABASE_HOST="${DATABASE_HOST:-127.0.0.1}"
  export DATABASE_PORT="${DATABASE_PORT:-3306}"
  export DATABASE_NAME="${DATABASE_NAME:-alexandrie}"
  export GIN_MODE="${GIN_MODE:-release}"
  export NODE_ENV="${NODE_ENV:-production}"
  export HOST="$ALEXANDRIE_LISTEN_HOST"
  export NITRO_HOST="$ALEXANDRIE_LISTEN_HOST"
  export PORT="$ALEXANDRIE_LISTEN_PORT"
  export NITRO_PORT="$ALEXANDRIE_LISTEN_PORT"
  : "${FRONTEND_URL:=http://127.0.0.1:${ALEXANDRIE_LISTEN_PORT}}"
  export FRONTEND_URL
  export NUXT_PUBLIC_BASE_URL="${NUXT_PUBLIC_BASE_URL:-$FRONTEND_URL}"
  export NUXT_PUBLIC_I18N_BASE_URL="${NUXT_PUBLIC_I18N_BASE_URL:-$NUXT_PUBLIC_BASE_URL}"
  export NUXT_PUBLIC_BASE_API=""
  export ALLOW_UNSECURE="${ALLOW_UNSECURE:-true}"
}

alexandrie_start_backend() {
  cd "$ALEXANDRIE_APP"
  exec ./alexandrie-backend
}

alexandrie_start_frontend() {
  alexandrie_require_node
  cd "$ALEXANDRIE_APP"
  exec "$ALEXANDRIE_NODE" ./frontend/.output/server/index.mjs
}

case "$MODE" in
backend)
  alexandrie_apply_defaults
  alexandrie_require_env DATABASE_USER DATABASE_PASSWORD JWT_SECRET
  alexandrie_start_backend
  ;;
frontend)
  alexandrie_apply_defaults
  alexandrie_start_frontend
  ;;
all)
  alexandrie_apply_defaults
  alexandrie_require_env DATABASE_USER DATABASE_PASSWORD JWT_SECRET
  mkdir -p "$ALEXANDRIE_VAR"
  backend_pid=""
  frontend_pid=""
  alexandrie_cleanup() {
    trap - EXIT INT TERM
    local pid
    for pid in "$backend_pid" "$frontend_pid"; do
      if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
      fi
    done
    for pid in "$backend_pid" "$frontend_pid"; do
      if [[ -n "$pid" ]]; then
        wait "$pid" 2>/dev/null || true
      fi
    done
  }
  trap alexandrie_cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  alexandrie_start_backend &
  backend_pid=$!
  alexandrie_start_frontend &
  frontend_pid=$!
  while kill -0 "$backend_pid" 2>/dev/null && kill -0 "$frontend_pid" 2>/dev/null; do
    sleep 1
  done
  set +e
  if ! kill -0 "$backend_pid" 2>/dev/null; then
    wait "$backend_pid"
    rc=$?
  else
    wait "$frontend_pid"
    rc=$?
  fi
  set -e
  alexandrie_cleanup
  trap - EXIT INT TERM
  exit "$rc"
  ;;
*)
  exit 2
  ;;
esac
EOS
  sed -i "s|__VERSION__|${app_version}|g" "$launcher_path"
  chmod 0755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3 \
  unzip \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 26"
NODE_VERSION="26" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "26" ]]; then
  msg_error "Alexandrie requires Node 26.x (found: ${node_major:-none}); refusing to enable a service the build targets."
  exit 1
fi
msg_ok "Installed Node.js 26 ($(node -v))"

msg_info "Installing Go toolchain"
setup_go
msg_ok "Installed Go ($(go version | awk '{print $3}'))"

msg_info "Installing Bun runtime for build"
export BUN_INSTALL="/root/.bun"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
ln -sf /root/.bun/bin/bun /usr/local/bin/bun
ln -sf /root/.bun/bin/bunx /usr/local/bin/bunx
msg_ok "Installed Bun ($(bun --version))"

msg_info "Installing MySQL"
MYSQL_VERSION="${MYSQL_VERSION:-8.0}" setup_mysql
if ! systemctl is-active --quiet mysql 2>/dev/null && ! systemctl is-active --quiet mariadb 2>/dev/null; then
  systemctl start mysql 2>/dev/null || systemctl start mariadb 2>/dev/null || true
fi
msg_ok "Installed MySQL/MariaDB"

msg_info "Resolving Alexandrie release version"
TARGET_VERSION="$(alexandrie_resolve_version)" || {
  msg_error "Failed to resolve Alexandrie release version"
  exit 1
}
msg_ok "Resolved Alexandrie v${TARGET_VERSION}"

msg_info "Building Alexandrie v${TARGET_VERSION} natively"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/Smaug6739/Alexandrie/archive/refs/tags/v${TARGET_VERSION}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Alexandrie source from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/home"
: >"${BUILD_TMP}/home/.npmrc"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

python3 - "${BUILD_TMP}/src" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])

main_go = root / "backend" / "main.go"
main_text = main_go.read_text(encoding="utf-8")
old_listen = 'server.Run(":" + port)'
new_listen = 'server.Run("127.0.0.1:" + port)'
if old_listen not in main_text and new_listen not in main_text:
    sys.stderr.write("backend/main.go missing expected server.Run call\n")
    quit(1)
if old_listen in main_text:
    main_go.write_text(main_text.replace(old_listen, new_listen, 1), encoding="utf-8")

nuxt_cfg = root / "frontend" / "nuxt.config.ts"
nuxt_text = nuxt_cfg.read_text(encoding="utf-8")
proxy_rule = "'/api/**': { proxy: 'http://127.0.0.1:18201/api/**' },"
if proxy_rule not in nuxt_text:
    marker = "  routeRules: {"
    if marker not in nuxt_text:
        sys.stderr.write("frontend/nuxt.config.ts missing routeRules block\n")
        quit(1)
    nuxt_cfg.write_text(
        nuxt_text.replace(marker, f"{marker}\n    {proxy_rule}", 1),
        encoding="utf-8",
    )
PY

rm -f "${BUILD_TMP}/src/frontend/.env"
RELEASE_DIR="${ALEXANDRIE_RELEASES_DIR}/${TARGET_VERSION}"
STAGING_DIR="${RELEASE_DIR}.staging"
APP_DIR="${STAGING_DIR}/libexec/alexandrie-app"
rm -rf "$STAGING_DIR"
mkdir -p "${STAGING_DIR}/bin" "${APP_DIR}/frontend"

(
  export HOME="${BUILD_TMP}/home"
  export CGO_ENABLED=0
  cd "${BUILD_TMP}/src/backend"
  $STD go build -o "${APP_DIR}/alexandrie-backend" .
)
cp -a "${BUILD_TMP}/src/backend/emails" "${APP_DIR}/emails"

(
  export HOME="${BUILD_TMP}/home"
  export CI=true
  export NODE_ENV=production
  export NUXT_TELEMETRY_DISABLED=1
  cd "${BUILD_TMP}/src/frontend"
  $STD bun install --frozen-lockfile
  $STD bun run build
)

if [[ ! -f "${BUILD_TMP}/src/frontend/.output/server/index.mjs" ]]; then
  msg_error "Alexandrie frontend build produced no .output/server/index.mjs"
  exit 1
fi
cp -a "${BUILD_TMP}/src/frontend/.output" "${APP_DIR}/frontend/.output"
chmod 0644 "${APP_DIR}/frontend/.output/server/index.mjs"
alexandrie_write_launcher "${STAGING_DIR}/bin/alexandrie" "$TARGET_VERSION"

rm -rf "$RELEASE_DIR"
mv "$STAGING_DIR" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$ALEXANDRIE_CURRENT_LINK"
ln -sf "${ALEXANDRIE_CURRENT_LINK}/bin/alexandrie" /usr/local/bin/alexandrie
mkdir -p "$ALEXANDRIE_VAR_DIR"
msg_ok "Installed Alexandrie v${TARGET_VERSION} ($(alexandrie --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Alexandrie service environment and MySQL database"
if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
  msg_info "Existing ${ALEXANDRIE_ENV_FILE} preserved; secrets not regenerated"
else
  alexandrie_db_password="$(openssl rand -hex 32)"
  alexandrie_jwt_secret="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$ALEXANDRIE_CREDS_FILE"
  )
  MYSQL_DB_NAME="alexandrie" MYSQL_DB_USER="alexandrie" MYSQL_DB_PASS="$alexandrie_db_password" MYSQL_DB_CREDS_FILE="$ALEXANDRIE_CREDS_FILE" setup_mysql_db
  chmod 600 "$ALEXANDRIE_CREDS_FILE"
  alexandrie_allow_unsecure="$(alexandrie_allow_unsecure_for_url "$ALEXANDRIE_PUBLIC_URL")"
  (
    umask 077
    {
      printf '# Alexandrie service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart alexandrie\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# JWT_SECRET signs every user out, and a new database password would\n'
      printf '# not match the existing MySQL role.\n'
      printf 'DATABASE_HOST=127.0.0.1\n'
      printf 'DATABASE_PORT=3306\n'
      printf 'DATABASE_NAME=alexandrie\n'
      printf 'DATABASE_USER=alexandrie\n'
      printf 'DATABASE_PASSWORD=%s\n' "$alexandrie_db_password"
      printf 'JWT_SECRET=%s\n' "$alexandrie_jwt_secret"
      printf 'FRONTEND_URL=%s\n' "$ALEXANDRIE_PUBLIC_URL"
      printf 'NUXT_PUBLIC_BASE_URL=%s\n' "$ALEXANDRIE_PUBLIC_URL"
      printf '# Empty COOKIE_DOMAIN = host-only cookie, correct for this single-port\n'
      printf '# same-origin deployment (the Nuxt server proxies /api/** to the backend).\n'
      printf 'COOKIE_DOMAIN=\n'
      printf 'ALLOW_UNSECURE=%s\n' "$alexandrie_allow_unsecure"
      printf 'HOST=%s\n' "$ALEXANDRIE_HOST"
      printf 'PORT=%s\n' "$ALEXANDRIE_PORT"
      printf 'NODE_ENV=production\n'
      printf 'GIN_MODE=release\n'
      printf '# Feature flags (set true to disable the matching surface).\n'
      printf 'CONFIG_DISABLE_SIGNUP=false\n'
      printf 'CONFIG_DISABLE_NATIVE_LOGIN=false\n'
      printf 'NUXT_PUBLIC_CONFIG_DISABLE_SIGNUP_PAGE=false\n'
      printf 'NUXT_PUBLIC_CONFIG_DISABLE_LANDING_PAGE=false\n'
      printf '# Optional: comma-separated user IDs granted app admin at startup\n'
      printf '# (SELECT id, username FROM users; after registering on /signup).\n'
      printf '#ADMIN_ACCOUNTS=\n'
      printf '# Optional external SMTP for password-reset mail (empty disables).\n'
      printf '#SMTP_HOST=\n'
      printf '#SMTP_MAIL=\n'
      printf '#SMTP_MAIL_FROM=\n'
      printf '#SMTP_PASSWORD=\n'
      printf '# Optional OIDC providers 1..10: OIDC_<n>_CONFIG_URL, CLIENT_ID,\n'
      printf '# CLIENT_SECRET, PROVIDER_NAME.\n'
      printf '# Optional S3-compatible object storage (not bundled; empty disables\n'
      printf '# uploads, avatars and ZIP import/export/backup). Point at an external\n'
      printf '# RustFS/MinIO/Garage/AWS endpoint and set NUXT_PUBLIC_BASE_CDN (and\n'
      printf '# CDN_ENDPOINT matching the bucket, default /alexandrie/) to enable:\n'
      printf '#MINIO_ENDPOINT=\n'
      printf '#MINIO_PUBLIC_URL=\n'
      printf '#MINIO_ACCESSKEY=\n'
      printf '#MINIO_SECRETKEY=\n'
      printf '#MINIO_BUCKET=alexandrie\n'
      printf '#MINIO_SECURE=true\n'
      printf '#MINIO_CA_PATH=\n'
      printf '#MINIO_INSECURE_TLS=false\n'
      printf '#NUXT_PUBLIC_BASE_CDN=\n'
      printf '#NUXT_PUBLIC_CDN_ENDPOINT=/alexandrie/\n'
    } >"$ALEXANDRIE_ENV_FILE"
  )
  unset alexandrie_db_password alexandrie_jwt_secret alexandrie_allow_unsecure
  msg_ok "Generated Alexandrie secrets into ${ALEXANDRIE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ALEXANDRIE_ENV_FILE"

if [[ ! -s "$ALEXANDRIE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$ALEXANDRIE_CREDS_FILE"
  )
fi
if ! grep -q '^JWT_SECRET=' "$ALEXANDRIE_CREDS_FILE" 2>/dev/null; then
  ops_database_password="$(alexandrie_env_value DATABASE_PASSWORD)"
  ops_jwt_secret="$(alexandrie_env_value JWT_SECRET)"
  (
    umask 077
    {
      printf '# Alexandrie operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$ALEXANDRIE_ENV_FILE"
      printf 'DATABASE_NAME=alexandrie\n'
      printf 'DATABASE_USER=alexandrie\n'
      printf 'DATABASE_PASSWORD=%s\n' "$ops_database_password"
      printf 'JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf '# Never rotate JWT_SECRET casually: a new secret signs all users out.\n'
    } >>"$ALEXANDRIE_CREDS_FILE"
  )
  unset ops_database_password ops_jwt_secret
  msg_ok "Wrote operator credentials to ${ALEXANDRIE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ALEXANDRIE_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/alexandrie.service
[Unit]
Description=Alexandrie notes and knowledge base (Go API backend + Nuxt frontend)
After=network-online.target mysql.service mariadb.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ALEXANDRIE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/alexandrie
WorkingDirectory=/opt/alexandrie
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q alexandrie
systemctl restart alexandrie
msg_ok "Created Service"

msg_info "Waiting for Alexandrie health probe"
if ! alexandrie_wait_for_health; then
  msg_error "Alexandrie did not pass the /api/auth/oidc/providers probe within 180 seconds on $(alexandrie_env_host):$(alexandrie_env_port). Check: journalctl -u alexandrie -u mysql"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$ALEXANDRIE_VERSION_FILE"
msg_ok "Alexandrie health probe passed"

case "$(alexandrie_env_host)" in
127.* | localhost)
  msg_info "Note: Alexandrie binds loopback ($(alexandrie_env_host):$(alexandrie_env_port)) in plain HTTP. For LAN or public use set HOST/PORT in ${ALEXANDRIE_ENV_FILE}, set FRONTEND_URL and NUXT_PUBLIC_BASE_URL to your public origin, set ALLOW_UNSECURE=false, put a TLS reverse proxy in front, and restart: systemctl restart alexandrie."
  ;;
*)
  msg_info "Warning: Alexandrie binds $(alexandrie_env_host):$(alexandrie_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no default account is seeded. Register the first user at /signup on the loopback frontend, then optionally put its user ID (query SELECT id, username FROM users; as MySQL root) in ADMIN_ACCOUNTS in ${ALEXANDRIE_ENV_FILE} and restart the service to grant the application admin role."
msg_info "Note: optional S3-compatible object storage (upstream RustFS) is not bundled. File/avatar uploads and ZIP import/export/backup stay disabled while MINIO_* is empty; point MINIO_* (and NUXT_PUBLIC_BASE_CDN) at an external S3 service and restart to enable them."

motd_ssh
customize
cleanup_lxc
