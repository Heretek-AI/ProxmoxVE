#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/calcom/cal.com

APP="Cal.com"
var_tags="${var_tags:-scheduling;booking;calendar}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_cal_com_hostname="${var_cal_com_hostname:-}"

header_info "$APP"
variables
NSAPP="cal-com"
var_install="${NSAPP}-install"
color
catch_errors

CAL_COM_BASE_DIR="/opt/cal-com"
CAL_COM_RELEASES_DIR="${CAL_COM_BASE_DIR}/releases"
CAL_COM_CURRENT_LINK="${CAL_COM_BASE_DIR}/current"
CAL_COM_ENV_FILE="${CAL_COM_BASE_DIR}/cal-com.env"
CAL_COM_VERSION_FILE="${CAL_COM_BASE_DIR}/.installed_version"

cal_com_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CAL_COM_ENV_FILE" 2>/dev/null | tail -n 1
}

cal_com_env_port() {
  local port=""
  if [[ -s "$CAL_COM_ENV_FILE" ]]; then
    port="$(cal_com_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18020" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18020"
  fi
  printf '%s\n' "$port"
}

cal_com_wait_for_login() {
  local port deadline code
  port="$(cal_com_env_port)"
  deadline=$((SECONDS + 240))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/auth/login" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

cal_com_run_migrate() {
  local prisma_cli="${CAL_COM_CURRENT_LINK}/app/node_modules/prisma/build/index.js"
  local schema="${CAL_COM_CURRENT_LINK}/share/cal-com/prisma/schema.prisma"
  [[ -s "$prisma_cli" && -s "$schema" ]] || return 1
  (
    set -a
    # shellcheck source=/dev/null
    source "$CAL_COM_ENV_FILE"
    set +a
    node "$prisma_cli" migrate deploy --schema "$schema"
  )
}

cal_com_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$CAL_COM_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart cal-com; then
    msg_error "Cal.com rollback failed to restart the previous release"
    return 1
  fi
  if ! cal_com_wait_for_login; then
    msg_error "Cal.com rollback restarted but failed the /auth/login probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$CAL_COM_BASE_DIR" || ! -e "$CAL_COM_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${CAL_COM_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${CAL_COM_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$CAL_COM_ENV_FILE" ]]; then
    msg_error "Required ${CAL_COM_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp="" server_js="" standalone_root=""
  if [[ -s "$CAL_COM_VERSION_FILE" ]]; then
    installed_version="$(cat "$CAL_COM_VERSION_FILE")"
  fi

  msg_info "Checking upstream Cal.com release"
  if [[ -n "${CAL_COM_VERSION:-}" && "${CAL_COM_VERSION}" != "latest" ]]; then
    release_tag="v${CAL_COM_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/calcom/cal.com/releases/latest")" || {
      msg_error "Failed to query upstream calcom/cal.com release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${CAL_COM_CURRENT_LINK}/app/apps/web/server.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/calcom/cal.com/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    cd "${build_tmp}/src"
    yarn_release="$(find .yarn/releases -maxdepth 1 -name 'yarn-*.cjs' -type f | head -n 1)"
    [[ -n "$yarn_release" ]] || exit 1
    rm -rf example-apps apps/api/v1 apps/api/package.json apps/api/index.js
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    export NEXT_PUBLIC_WEBAPP_URL="https://NEXT_PUBLIC_WEBAPP_URL_PLACEHOLDER"
    export DATABASE_URL="postgresql://postgres:postgres@localhost:5432/calendso"
    export DATABASE_DIRECT_URL="postgresql://postgres:postgres@localhost:5432/calendso"
    export NEXTAUTH_SECRET="secret"
    export CALENDSO_ENCRYPTION_KEY="secret"
    export BUILD_STANDALONE="true"
    export NODE_OPTIONS="--max-old-space-size=6144"
    export CALCOM_TELEMETRY_DISABLED="1"
    export NEXT_TELEMETRY_DISABLED="1"
    export TURBO_TELEMETRY_DISABLED="1"
    $STD node "$yarn_release" config set httpTimeout 1200000
    $STD node "$yarn_release" install --no-immutable
    if [[ -f packages/embeds/embed-core/package.json ]]; then
      sed -i 's|npx rimraf dist|rm -rf dist|g; s|npx shx cp -r ../../../apps/web/public/embed ./dist/|cp -r ../../../apps/web/public/embed ./dist/|g' \
        packages/embeds/embed-core/package.json
    fi
    $STD node "$yarn_release" workspace @calcom/trpc run build
    $STD node "$yarn_release" --cwd packages/embeds/embed-core workspace @calcom/embed-core run build
    $STD node "$yarn_release" --cwd apps/web workspace @calcom/web run copy-app-store-static
    if [[ -f apps/web/next.config.ts ]]; then
      node -e 'const fs=require("fs");const p="apps/web/next.config.ts";const b=process.cwd();let s=fs.readFileSync(p,"utf8");s=s.replace("turbopack: {},",`turbopack: { root: ${JSON.stringify(b)} },`);fs.writeFileSync(p,s,"utf8");'
    fi
    $STD node "$yarn_release" --cwd apps/web workspace @calcom/web run build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  server_js="$(find "${build_tmp}/src/apps/web/.next/standalone" -path '*/apps/web/server.js' -type f | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
  if [[ -z "$server_js" || ! -f "$server_js" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build missing Next.js standalone server.js; live service was not touched"
    exit 1
  fi
  standalone_root="$(cd "$(dirname -- "$server_js")/../.." && pwd -P)"

  release_dir="${CAL_COM_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/app" "${release_dir}.staging/share/cal-com/prisma"
  cp -aL "${standalone_root}/." "${release_dir}.staging/app/"
  cp -aL "${build_tmp}/src/apps/web/.next/static" "${release_dir}.staging/app/apps/web/.next/static"
  cp -aL "${build_tmp}/src/apps/web/public" "${release_dir}.staging/app/apps/web/public"
  rm -rf "${release_dir}.staging/app/apps/web/.next/cache"
  if [[ -d "${build_tmp}/src/node_modules/prisma" ]]; then
    cp -aL "${build_tmp}/src/node_modules/prisma" "${release_dir}.staging/app/node_modules/prisma"
  fi
  mkdir -p "${release_dir}.staging/app/node_modules/@prisma"
  for entry in "${build_tmp}/src/node_modules/@prisma"/*; do
    [[ -e "$entry" ]] || continue
    case "$(basename -- "$entry")" in
    client | adapter-pg | extension-accelerate) continue ;;
    *) cp -aL "$entry" "${release_dir}.staging/app/node_modules/@prisma/" ;;
    esac
  done
  cp -f "${build_tmp}/src/packages/prisma/schema.prisma" "${release_dir}.staging/share/cal-com/prisma/schema.prisma"
  cp -aL "${build_tmp}/src/packages/prisma/migrations" "${release_dir}.staging/share/cal-com/prisma/migrations"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$CAL_COM_CURRENT_LINK" 2>/dev/null || true)"
  systemctl stop cal-com 2>/dev/null || true
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$CAL_COM_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Running Prisma migrations"
  if ! cal_com_run_migrate; then
    msg_error "Prisma migrate deploy failed on updated release; rolling back"
    cal_com_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Applied Prisma migrations"

  msg_info "Starting Service"
  if ! systemctl start cal-com; then
    msg_error "Service start failed on updated release; rolling back"
    cal_com_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Started Service"

  if cal_com_wait_for_login; then
    printf '%s\n' "$target_version" >"$CAL_COM_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$CAL_COM_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /auth/login probe on the updated release; rolling back"
  cal_com_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Cal.com scheduling server (port %s):%s\n%s%s Service env and secrets: /opt/cal-com/cal-com.env (mode 0600, preserved across updates; operator copy at /root/cal-com-credentials.txt).%s\n%s%s Loopback bind 127.0.0.1:%s by default; front with your TLS reverse proxy.%s\n%s%s Updates via /usr/bin/update build the latest calcom/cal.com release, apply Prisma migrations, gate on /auth/login, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(cal_com_env_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(cal_com_env_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
