#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/elie222/inbox-zero

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Inbox Zero (elie222/inbox-zero) is an open-source AI email assistant built
# natively from GitHub release source with pnpm + Node.js 24 (Next.js standalone)
# and local PostgreSQL 16.
INBOX_ZERO_VERSION="${INBOX_ZERO_VERSION:-latest}"
INBOX_ZERO_HOST="${INBOX_ZERO_HOST:-${var_inbox_zero_host:-127.0.0.1}}"
INBOX_ZERO_PORT="${INBOX_ZERO_PORT:-${var_inbox_zero_port:-18057}}"
INBOX_ZERO_BASE_URL="${INBOX_ZERO_BASE_URL:-${var_inbox_zero_base_url:-}}"

INBOX_ZERO_DIR="/opt/inbox-zero"
INBOX_ZERO_RELEASES_DIR="${INBOX_ZERO_DIR}/releases"
INBOX_ZERO_CURRENT_LINK="${INBOX_ZERO_DIR}/current"
INBOX_ZERO_ENV_FILE="${INBOX_ZERO_DIR}/inbox-zero.env"
INBOX_ZERO_CREDS_FILE="/root/inbox-zero-credentials.txt"
INBOX_ZERO_VERSION_FILE="${INBOX_ZERO_DIR}/.installed_version"
INBOX_ZERO_LAUNCHER="/usr/local/bin/inbox-zero"

inbox_zero_host_valid() {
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

inbox_zero_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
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

if ! inbox_zero_port_valid INBOX_ZERO_PORT "$INBOX_ZERO_PORT"; then
  exit 1
fi
if ! inbox_zero_host_valid "$INBOX_ZERO_HOST"; then
  msg_error "Invalid INBOX_ZERO_HOST value: $INBOX_ZERO_HOST"
  exit 1
fi
if [[ "$INBOX_ZERO_VERSION" != "latest" && (! "$INBOX_ZERO_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$INBOX_ZERO_VERSION" == *".."*) ]]; then
  msg_error "Invalid INBOX_ZERO_VERSION value: $INBOX_ZERO_VERSION"
  exit 1
fi
if [[ -z "$INBOX_ZERO_BASE_URL" ]]; then
  INBOX_ZERO_BASE_URL="http://127.0.0.1:${INBOX_ZERO_PORT}"
fi
if [[ ! "$INBOX_ZERO_BASE_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid INBOX_ZERO_BASE_URL value: $INBOX_ZERO_BASE_URL"
  exit 1
fi

inbox_zero_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$INBOX_ZERO_ENV_FILE" 2>/dev/null | tail -n 1
}

inbox_zero_env_host() {
  local host=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    host="$(inbox_zero_env_value HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$INBOX_ZERO_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

inbox_zero_env_port() {
  local port=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    port="$(inbox_zero_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$INBOX_ZERO_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$INBOX_ZERO_PORT"
  fi
  printf '%s\n' "$port"
}

inbox_zero_probe_host() {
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

inbox_zero_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

inbox_zero_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(inbox_zero_probe_host "$(inbox_zero_env_host)")"
  port="$(inbox_zero_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if inbox_zero_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

inbox_zero_run_migrate() {
  local prisma_cli="${INBOX_ZERO_CURRENT_LINK}/prisma-cli/node_modules/prisma/build/index.js"
  local prisma_modules="${INBOX_ZERO_CURRENT_LINK}/prisma-cli/node_modules"
  local prisma_config="${INBOX_ZERO_CURRENT_LINK}/share/inbox-zero/prisma.config.ts"
  [[ -s "$prisma_cli" && -s "$prisma_config" ]] || {
    msg_error "Prisma CLI or config missing under ${INBOX_ZERO_CURRENT_LINK}"
    return 1
  }
  (
    set -a
    # shellcheck source=/dev/null
    source "$INBOX_ZERO_ENV_FILE"
    set +a
    NODE_PATH="$prisma_modules" node "$prisma_cli" migrate deploy --config "$prisma_config"
  )
}

inbox_zero_resolve_tag() {
  if [[ "$INBOX_ZERO_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${INBOX_ZERO_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/elie222/inbox-zero/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Node.js 24 and pnpm"
NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Inbox Zero requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving Inbox Zero upstream release"
RELEASE_TAG="$(inbox_zero_resolve_tag)" || {
  msg_error "Failed to resolve latest elie222/inbox-zero release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved Inbox Zero (${RELEASE_TAG})"

msg_info "Building Inbox Zero (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/elie222/inbox-zero/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Inbox Zero archive"
  exit 1
}
mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/prisma-cli"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export CI=true
  export NODE_ENV=production
  export NODE_OPTIONS="--max_old_space_size=4096"
  export DOCKER_BUILD=true
  export NEXT_TELEMETRY_DISABLED=1
  export NEXT_PUBLIC_BASE_URL="http://NEXT_PUBLIC_BASE_URL_PLACEHOLDER"
  for suffix in BYPASS_PREMIUM_CHECKS EMAIL_SEND_ENABLED SELF_HOSTED_LOGIN_FOOTER_TEXT CLEANER_ENABLED AUTO_DRAFT_DISABLED MEETING_BRIEFS_ENABLED INTEGRATIONS_ENABLED DIGEST_ENABLED WEBHOOK_ACTION_ENABLED AI_MODEL_SETTINGS_DISABLED; do
    export "NEXT_PUBLIC_${suffix}=NEXT_PUBLIC_${suffix}_PLACEHOLDER"
  done
  export DATABASE_URL="postgresql://dummy:dummy@dummy:5432/dummy?schema=public"
  export DIRECT_URL="postgresql://dummy:dummy@dummy:5432/dummy?schema=public"
  export AUTH_SECRET="dummy_secret_for_build_only_32chars!"
  export BETTER_AUTH_SECRET="dummy_secret_for_build_only_32chars!"
  export GOOGLE_CLIENT_ID="dummy_id_for_build_only"
  export GOOGLE_CLIENT_SECRET="dummy_secret_for_build_only"
  export EMAIL_ENCRYPT_SECRET="dummy_encrypt_secret_for_build_only"
  export EMAIL_ENCRYPT_SALT="dummy_encrypt_salt_for_build_only"
  export GOOGLE_PUBSUB_TOPIC_NAME="dummy_topic_for_build_only"
  export GOOGLE_PUBSUB_VERIFICATION_TOKEN="dummy_pubsub_token_for_build"
  export DEFAULT_LLM_PROVIDER="anthropic"
  export INTERNAL_API_KEY="dummy_apikey_for_build_only"
  export API_KEY_SALT="dummy_salt_for_build_only"
  export UPSTASH_REDIS_URL="http://dummy-redis-for-build:6379"
  export UPSTASH_REDIS_TOKEN="dummy_redis_token_for_build"
  export REDIS_URL="redis://dummy:dummy@dummy:6379"
  export QSTASH_TOKEN="dummy_qstash_token_for_build"
  export QSTASH_CURRENT_SIGNING_KEY="dummy_qstash_curr_key_for_build"
  export QSTASH_NEXT_SIGNING_KEY="dummy_qstash_next_key_for_build"

  cd "${BUILD_TMP}/src"
  $STD pnpm install --frozen-lockfile --prefer-offline --shamefully-hoist --network-concurrency=1 --fetch-timeout=120000
  node node_modules/prisma/build/index.js generate --schema=apps/web/prisma/schema.prisma
  cd "${BUILD_TMP}/src/apps/web"
  $STD "${BUILD_TMP}/src/node_modules/.bin/next" build

  prisma_version="$(jq -r '.dependencies.prisma // empty' package.json)"
  cd "${BUILD_TMP}/prisma-cli"
  $STD npm install --no-audit --no-fund "prisma@${prisma_version:-latest}"
)

server_js="$(find "${BUILD_TMP}/src/apps/web/.next/standalone" -path '*/apps/web/server.js' -type f | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
if [[ -z "$server_js" || ! -f "$server_js" ]]; then
  msg_error "Inbox Zero build did not produce Next.js standalone apps/web/server.js"
  exit 1
fi
standalone_root="$(cd "$(dirname -- "$server_js")/../.." && pwd -P)"

RELEASE_DIR="${INBOX_ZERO_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/app" "${RELEASE_DIR}.staging/prisma-cli" "${RELEASE_DIR}.staging/share/inbox-zero"
cp -aL "${standalone_root}/." "${RELEASE_DIR}.staging/app/"
cp -aL "${BUILD_TMP}/src/apps/web/.next/static" "${RELEASE_DIR}.staging/app/apps/web/.next/static"
cp -aL "${BUILD_TMP}/src/apps/web/public" "${RELEASE_DIR}.staging/app/apps/web/public"
cp -aL "${BUILD_TMP}/src/apps/web/prisma" "${RELEASE_DIR}.staging/app/apps/web/prisma"
rm -rf "${RELEASE_DIR}.staging/app/apps/web/.next/cache"
cp -aL "${BUILD_TMP}/prisma-cli/node_modules" "${RELEASE_DIR}.staging/prisma-cli/"
cp -aL "${BUILD_TMP}/src/apps/web/prisma" "${RELEASE_DIR}.staging/share/inbox-zero/prisma"

cat <<'TS' >"${RELEASE_DIR}.staging/share/inbox-zero/prisma.config.ts"
import path from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "prisma/config";

const here = path.dirname(fileURLToPath(import.meta.url));
const migrationUrl =
  process.env.PREVIEW_DATABASE_URL_UNPOOLED ||
  process.env.DIRECT_URL ||
  process.env.DATABASE_URL;

export default defineConfig({
  schema: path.join(here, "prisma/schema.prisma"),
  datasource: { url: migrationUrl },
  migrations: { path: path.join(here, "prisma/migrations") },
});
TS

rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$INBOX_ZERO_CURRENT_LINK"
msg_ok "Built Inbox Zero (${RELEASE_TAG})"

msg_info "Installing native Inbox Zero launcher"
_launcher_tmp="$(mktemp "${INBOX_ZERO_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

INBOX_ZERO_DIR="/opt/inbox-zero"
INBOX_ZERO_CURRENT="${INBOX_ZERO_DIR}/current"
INBOX_ZERO_APP="${INBOX_ZERO_CURRENT}/app"
INBOX_ZERO_NODE="${INBOX_ZERO_NODE:-node}"

case "${1:-}" in
-h | --help)
  printf 'Usage: inbox-zero [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${INBOX_ZERO_DIR}/.installed_version" ]]; then
    printf 'inbox-zero %s\n' "$(cat "${INBOX_ZERO_DIR}/.installed_version")"
  else
    printf 'inbox-zero unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'inbox-zero: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

missing=0
for var in DATABASE_URL GOOGLE_CLIENT_ID GOOGLE_PUBSUB_TOPIC_NAME EMAIL_ENCRYPT_SECRET EMAIL_ENCRYPT_SALT DEFAULT_LLM_PROVIDER INTERNAL_API_KEY; do
  if [[ -z "${!var:-}" ]]; then
    printf 'inbox-zero: %s is not set\n' "$var" >&2
    missing=1
  fi
done
if [[ -z "${AUTH_SECRET:-}" && -z "${NEXTAUTH_SECRET:-}" ]]; then
  printf 'inbox-zero: AUTH_SECRET or NEXTAUTH_SECRET is not set\n' >&2
  missing=1
fi
if ((missing)); then
  exit 1
fi

export DIRECT_URL="${DIRECT_URL:-$DATABASE_URL}"
export NEXT_PUBLIC_BASE_URL="${NEXT_PUBLIC_BASE_URL:-http://127.0.0.1:18057}"
export HOSTNAME="${HOSTNAME:-127.0.0.1}"
export PORT="${PORT:-18057}"
export NODE_ENV="${NODE_ENV:-production}"
export NEXT_PUBLIC_BYPASS_PREMIUM_CHECKS="${NEXT_PUBLIC_BYPASS_PREMIUM_CHECKS:-true}"
export NEXT_PUBLIC_EMAIL_SEND_ENABLED="${NEXT_PUBLIC_EMAIL_SEND_ENABLED:-true}"
export INTERNAL_API_URL="${INTERNAL_API_URL:-http://127.0.0.1:$PORT}"
if [[ -z "${QUEUE_BACKEND:-}" && -z "${QSTASH_TOKEN:-}" ]]; then
  export QUEUE_BACKEND=internal
fi

pristine_dir="${INBOX_ZERO_APP}/.pristine"
marker_file="${INBOX_ZERO_APP}/.render_env"
if [[ ! -d "${pristine_dir}/apps/web/.next" || ! -d "${pristine_dir}/apps/web/public" ]]; then
  rm -rf "$pristine_dir"
  mkdir -p "${pristine_dir}/apps/web"
  cp -a "${INBOX_ZERO_APP}/apps/web/.next" "${pristine_dir}/apps/web/.next"
  cp -a "${INBOX_ZERO_APP}/apps/web/public" "${pristine_dir}/apps/web/public"
fi
marker_tmp="$(mktemp "${INBOX_ZERO_APP}/.render_env.XXXXXX")"
{
  printf 'NEXT_PUBLIC_BASE_URL=%s\n' "$NEXT_PUBLIC_BASE_URL"
  for next_public_suffix in BYPASS_PREMIUM_CHECKS EMAIL_SEND_ENABLED SELF_HOSTED_LOGIN_FOOTER_TEXT CLEANER_ENABLED AUTO_DRAFT_DISABLED MEETING_BRIEFS_ENABLED INTEGRATIONS_ENABLED DIGEST_ENABLED WEBHOOK_ACTION_ENABLED AI_MODEL_SETTINGS_DISABLED; do
    next_public_var="NEXT_PUBLIC_${next_public_suffix}"
    printf '%s=%s\n' "$next_public_var" "${!next_public_var:-}"
  done
} >"$marker_tmp"
if ! cmp -s "$marker_tmp" "$marker_file"; then
  rm -rf "${INBOX_ZERO_APP}/apps/web/.next" "${INBOX_ZERO_APP}/apps/web/public"
  cp -a "${pristine_dir}/apps/web/.next" "${INBOX_ZERO_APP}/apps/web/.next"
  cp -a "${pristine_dir}/apps/web/public" "${INBOX_ZERO_APP}/apps/web/public"
  placeholder_pattern='(https?://)?NEXT_PUBLIC_[A-Z0-9_]+_PLACEHOLDER'
  placeholders="$(
    grep -rhoE -- "$placeholder_pattern" \
      "${INBOX_ZERO_APP}/apps/web/.next" \
      "${INBOX_ZERO_APP}/apps/web/public" 2>/dev/null \
      | sort -u \
      | awk '{ print length($0), $0 }' | sort -rn \
      | cut -d' ' -f2- || true
  )"
  if [[ -n "$placeholders" ]]; then
    while IFS= read -r placeholder; do
      [[ -n "$placeholder" ]] || continue
      env_name="${placeholder#http://}"
      env_name="${env_name#https://}"
      env_name="${env_name%_PLACEHOLDER}"
      value="${!env_name:-}"
      sed_replacement="${value//\\/\\\\}"
      sed_replacement="${sed_replacement//&/\\&}"
      sed_replacement="${sed_replacement//|/\\|}"
      while IFS= read -r -d '' file; do
        sed -i -e "s|${placeholder}|${sed_replacement}|g" "$file"
      done < <(grep -rlZ -F -- "$placeholder" \
        "${INBOX_ZERO_APP}/apps/web/.next" \
        "${INBOX_ZERO_APP}/apps/web/public" 2>/dev/null || true)
    done <<<"$placeholders"
  fi
  mv -f "$marker_tmp" "$marker_file"
else
  rm -f "$marker_tmp"
fi

cd "${INBOX_ZERO_APP}/apps/web"
exec "$INBOX_ZERO_NODE" server.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$INBOX_ZERO_LAUNCHER"
msg_ok "Installed native Inbox Zero launcher"

msg_info "Seeding Inbox Zero service environment and PostgreSQL database"
if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
  msg_info "Existing ${INBOX_ZERO_ENV_FILE} preserved; secrets not regenerated"
else
  inbox_zero_db_password="$(openssl rand -hex 32)"
  inbox_zero_auth_secret="$(openssl rand -hex 32)"
  inbox_zero_encrypt_secret="$(openssl rand -hex 32)"
  inbox_zero_encrypt_salt="$(openssl rand -hex 16)"
  inbox_zero_internal_api_key="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$INBOX_ZERO_CREDS_FILE"
  )
  PG_DB_NAME="inboxzero" PG_DB_USER="inboxzero" PG_DB_PASS="$inbox_zero_db_password" PG_DB_CREDS_FILE="$INBOX_ZERO_CREDS_FILE" setup_postgresql_db
  chmod 600 "$INBOX_ZERO_CREDS_FILE"
  inbox_zero_database_url="postgresql://inboxzero:${inbox_zero_db_password}@127.0.0.1:5432/inboxzero?schema=public"
  (
    umask 077
    {
      printf '# Inbox Zero service environment (systemd EnvironmentFile, mode 0600).\n'
      printf 'DATABASE_URL=%s\n' "$inbox_zero_database_url"
      printf 'DIRECT_URL=%s\n' "$inbox_zero_database_url"
      printf 'AUTH_SECRET=%s\n' "$inbox_zero_auth_secret"
      printf 'EMAIL_ENCRYPT_SECRET=%s\n' "$inbox_zero_encrypt_secret"
      printf 'EMAIL_ENCRYPT_SALT=%s\n' "$inbox_zero_encrypt_salt"
      printf 'INTERNAL_API_KEY=%s\n' "$inbox_zero_internal_api_key"
      printf 'GOOGLE_CLIENT_ID=replace-with-google-oauth-client-id\n'
      printf 'GOOGLE_CLIENT_SECRET=replace-with-google-oauth-client-secret\n'
      printf 'GOOGLE_PUBSUB_TOPIC_NAME=projects/replace-with-google-project/topics/inbox-zero\n'
      printf 'DEFAULT_LLM_PROVIDER=anthropic\n'
      printf 'NEXT_PUBLIC_BASE_URL=%s\n' "$INBOX_ZERO_BASE_URL"
      printf 'HOSTNAME=%s\n' "$INBOX_ZERO_HOST"
      printf 'PORT=%s\n' "$INBOX_ZERO_PORT"
      printf 'NODE_ENV=production\n'
    } >"$INBOX_ZERO_ENV_FILE"
  )
  unset inbox_zero_db_password inbox_zero_auth_secret inbox_zero_encrypt_secret inbox_zero_encrypt_salt inbox_zero_internal_api_key inbox_zero_database_url
  msg_ok "Generated Inbox Zero secrets into ${INBOX_ZERO_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$INBOX_ZERO_ENV_FILE"

if [[ ! -s "$INBOX_ZERO_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$INBOX_ZERO_CREDS_FILE"
  )
fi
if ! grep -q '^AUTH_SECRET=' "$INBOX_ZERO_CREDS_FILE" 2>/dev/null; then
  ops_auth_secret="$(inbox_zero_env_value AUTH_SECRET)"
  ops_encrypt_secret="$(inbox_zero_env_value EMAIL_ENCRYPT_SECRET)"
  ops_encrypt_salt="$(inbox_zero_env_value EMAIL_ENCRYPT_SALT)"
  ops_internal_api_key="$(inbox_zero_env_value INTERNAL_API_KEY)"
  (
    umask 077
    {
      printf 'AUTH_SECRET=%s\n' "$ops_auth_secret"
      printf 'EMAIL_ENCRYPT_SECRET=%s\n' "$ops_encrypt_secret"
      printf 'EMAIL_ENCRYPT_SALT=%s\n' "$ops_encrypt_salt"
      printf 'INTERNAL_API_KEY=%s\n' "$ops_internal_api_key"
    } >>"$INBOX_ZERO_CREDS_FILE"
  )
  unset ops_auth_secret ops_encrypt_secret ops_encrypt_salt ops_internal_api_key
fi
chmod 600 "$INBOX_ZERO_CREDS_FILE"

msg_info "Running Inbox Zero Prisma migrations"
if ! inbox_zero_run_migrate; then
  msg_error "Inbox Zero prisma migrate deploy failed"
  exit 1
fi
msg_ok "Applied Inbox Zero Prisma migrations"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/inbox-zero.service
[Unit]
Description=Inbox Zero AI Email Assistant
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${INBOX_ZERO_ENV_FILE}
ExecStart=${INBOX_ZERO_LAUNCHER}
WorkingDirectory=${INBOX_ZERO_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${INBOX_ZERO_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q inbox-zero
systemctl restart inbox-zero
msg_ok "Created Service"

msg_info "Waiting for Inbox Zero health probe"
if ! inbox_zero_wait_for_health; then
  msg_error "Inbox Zero did not pass /api/health on $(inbox_zero_probe_host "$(inbox_zero_env_host)"):$(inbox_zero_env_port)"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$INBOX_ZERO_VERSION_FILE"
msg_ok "Inbox Zero health probe passed"

motd_ssh
customize
cleanup_lxc
