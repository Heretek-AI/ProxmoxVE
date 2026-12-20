#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/elie222/inbox-zero

APP="Inbox Zero"
var_tags="${var_tags:-email;ai;productivity}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_inbox_zero_base_url="${var_inbox_zero_base_url:-}"
export var_inbox_zero_host="${var_inbox_zero_host:-}"
export var_inbox_zero_port="${var_inbox_zero_port:-}"

header_info "$APP"
variables
NSAPP="inbox-zero"
var_install="${NSAPP}-install"
color
catch_errors

INBOX_ZERO_DIR="/opt/inbox-zero"
INBOX_ZERO_RELEASES_DIR="${INBOX_ZERO_DIR}/releases"
INBOX_ZERO_CURRENT_LINK="${INBOX_ZERO_DIR}/current"
INBOX_ZERO_ENV_FILE="${INBOX_ZERO_DIR}/inbox-zero.env"
INBOX_ZERO_VERSION_FILE="${INBOX_ZERO_DIR}/.installed_version"

inbox_zero_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$INBOX_ZERO_ENV_FILE" 2>/dev/null | tail -n 1
}

inbox_zero_config_host() {
  local host=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    host="$(inbox_zero_env_value HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

inbox_zero_config_port() {
  local port=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    port="$(inbox_zero_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18057" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18057"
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
  probe_host="$(inbox_zero_probe_host "$(inbox_zero_config_host)")"
  port="$(inbox_zero_config_port)"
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
  [[ -s "$prisma_cli" && -s "$prisma_config" ]] || return 1
  (
    set -a
    # shellcheck source=/dev/null
    source "$INBOX_ZERO_ENV_FILE"
    set +a
    NODE_PATH="$prisma_modules" node "$prisma_cli" migrate deploy --config "$prisma_config"
  )
}

inbox_zero_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$INBOX_ZERO_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart inbox-zero; then
    msg_error "Inbox Zero rollback failed to restart the previous release"
    return 1
  fi
  if ! inbox_zero_wait_for_health; then
    msg_error "Inbox Zero rollback restarted but failed the /api/health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$INBOX_ZERO_DIR" || ! -e "$INBOX_ZERO_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${INBOX_ZERO_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${INBOX_ZERO_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$INBOX_ZERO_ENV_FILE" ]]; then
    msg_error "Required ${INBOX_ZERO_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp="" server_js="" standalone_root=""
  if [[ -s "$INBOX_ZERO_VERSION_FILE" ]]; then
    installed_version="$(cat "$INBOX_ZERO_VERSION_FILE")"
  fi

  msg_info "Checking upstream Inbox Zero release"
  if [[ -n "${INBOX_ZERO_VERSION:-}" && "${INBOX_ZERO_VERSION}" != "latest" ]]; then
    release_tag="v${INBOX_ZERO_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/elie222/inbox-zero/releases/latest")" || {
      msg_error "Failed to query upstream elie222/inbox-zero release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${INBOX_ZERO_CURRENT_LINK}/app/apps/web/server.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v pnpm >/dev/null 2>&1; then
    NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/elie222/inbox-zero/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag})"
    exit 1
  }
  mkdir -p "${build_tmp}/src" "${build_tmp}/prisma-cli"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    export CI=true
    export NODE_ENV=production
    export NODE_OPTIONS="--max_old_space_size=4096"
    export DOCKER_BUILD=true
    export NEXT_TELEMETRY_DISABLED=1
    inbox_zero_build_scheme="${INBOX_ZERO_BUILD_SCHEME:-http}"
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
    export UPSTASH_REDIS_URL="${inbox_zero_build_scheme}://dummy-redis-for-build:6379"
    export UPSTASH_REDIS_TOKEN="dummy_redis_token_for_build"
    export REDIS_URL="redis://dummy:dummy@dummy:6379"
    export QSTASH_TOKEN="dummy_qstash_token_for_build"
    export QSTASH_CURRENT_SIGNING_KEY="dummy_qstash_curr_key_for_build"
    export QSTASH_NEXT_SIGNING_KEY="dummy_qstash_next_key_for_build"

    cd "${build_tmp}/src"
    $STD pnpm install --frozen-lockfile --prefer-offline --shamefully-hoist --network-concurrency=1 --fetch-timeout=120000
    node node_modules/prisma/build/index.js generate --schema=apps/web/prisma/schema.prisma
    cd "${build_tmp}/src/apps/web"
    $STD "${build_tmp}/src/node_modules/.bin/next" build
    prisma_version="$(jq -r '.dependencies.prisma // empty' package.json)"
    cd "${build_tmp}/prisma-cli"
    $STD npm install --no-audit --no-fund "prisma@${prisma_version:-latest}"
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  server_js="$(find "${build_tmp}/src/apps/web/.next/standalone" -path '*/apps/web/server.js' -type f | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
  if [[ -z "$server_js" || ! -f "$server_js" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build missing server.js; live service was not touched"
    exit 1
  fi
  standalone_root="$(cd "$(dirname -- "$server_js")/../.." && pwd -P)"

  release_dir="${INBOX_ZERO_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/app" "${release_dir}.staging/prisma-cli" "${release_dir}.staging/share/inbox-zero"
  cp -aL "${standalone_root}/." "${release_dir}.staging/app/"
  cp -aL "${build_tmp}/src/apps/web/.next/static" "${release_dir}.staging/app/apps/web/.next/static"
  cp -aL "${build_tmp}/src/apps/web/public" "${release_dir}.staging/app/apps/web/public"
  cp -aL "${build_tmp}/src/apps/web/prisma" "${release_dir}.staging/app/apps/web/prisma"
  rm -rf "${release_dir}.staging/app/apps/web/.next/cache"
  cp -aL "${build_tmp}/prisma-cli/node_modules" "${release_dir}.staging/prisma-cli/"
  cp -aL "${build_tmp}/src/apps/web/prisma" "${release_dir}.staging/share/inbox-zero/prisma"
  cat <<'TS' >"${release_dir}.staging/share/inbox-zero/prisma.config.ts"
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
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$INBOX_ZERO_CURRENT_LINK" 2>/dev/null || true)"
  systemctl stop inbox-zero 2>/dev/null || true
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$INBOX_ZERO_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Running Prisma migrations"
  if ! inbox_zero_run_migrate; then
    msg_error "Prisma migrate deploy failed on updated release; rolling back"
    inbox_zero_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Applied Prisma migrations"

  msg_info "Starting Service"
  if ! systemctl start inbox-zero; then
    msg_error "Service start failed on updated release; rolling back"
    inbox_zero_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Started Service"

  if inbox_zero_wait_for_health; then
    printf '%s\n' "$target_version" >"$INBOX_ZERO_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$INBOX_ZERO_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /api/health probe on the updated release; rolling back"
  inbox_zero_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Inbox Zero AI email assistant (plain HTTP on loopback/configured bind):%s\n%s%s Service env and secrets: /opt/inbox-zero/inbox-zero.env (mode 0600, preserved across updates; operator copy at /root/inbox-zero-credentials.txt).%s\n%s%s Replace Google OAuth/PubSub placeholders and set your LLM API key before connecting Gmail, and front port %s with a TLS reverse proxy.%s\n%s%s Updates via /usr/bin/update build the latest elie222/inbox-zero release, run Prisma migrations, gate on /api/health, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(inbox_zero_config_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
