#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SunneV/OpenRegex

APP="OpenRegex"
var_tags="${var_tags:-regex;developer-tools;testing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_openregex_host="${var_openregex_host:-}"
export var_openregex_port="${var_openregex_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/openregex-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="openregex"
var_install="${NSAPP}-install"
color
catch_errors

OPENREGEX_DIR="/opt/openregex"
OPENREGEX_APP_DIR="/opt/openregex/app"
OPENREGEX_ENV_FILE="/opt/openregex/openregex.env"
OPENREGEX_VERSION_FILE="/opt/openregex/.version"
OPENREGEX_BRANCH="main"

openregex_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENREGEX_ENV_FILE" 2>/dev/null | tail -n 1
}

openregex_env_port() {
  local port=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    port="$(openregex_env_value OPENREGEX_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18021" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18021"
  fi
  printf '%s\n' "$port"
}

openregex_env_host() {
  local host=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    host="$(openregex_env_value OPENREGEX_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

openregex_probe_host() {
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

openregex_wait_for_health() {
  local host port probe_host deadline body engines
  host="$(openregex_env_host)"
  port="$(openregex_env_port)"
  probe_host="$(openregex_probe_host "$host")"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    body="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/health" 2>/dev/null || true)"
    case "$body" in
    *'"status": "healthy"'* | *'"status":"healthy"'*)
      engines="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/engines" 2>/dev/null || true)"
      case "$engines" in
      *python3.14_re*) return 0 ;;
      *) ;;
      esac
      ;;
    *) ;;
    esac
    sleep 3
  done
  return 1
}

openregex_rollback_and_probe() {
  local backup_dir="$1" rc=0
  if [[ -d "${backup_dir}/app" ]]; then
    rm -rf "$OPENREGEX_APP_DIR"
    cp -a "${backup_dir}/app" "$OPENREGEX_APP_DIR" || rc=1
  fi
  if [[ -f "${backup_dir}/version" ]]; then
    cp -a "${backup_dir}/version" "$OPENREGEX_VERSION_FILE" || rc=1
  fi
  if ((rc != 0)); then
    msg_error "Failed to restore ${APP} application from backup; backup retained at ${backup_dir}"
    return 1
  fi
  systemctl restart openregex || true
  if openregex_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the health probe; backup retained at ${backup_dir}"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d "$OPENREGEX_APP_DIR" || ! -x /usr/local/bin/openregex ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$OPENREGEX_ENV_FILE" ]]; then
    msg_error "OpenRegex env file ${OPENREGEX_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local python_minor=""
  if command -v python3.14 >/dev/null 2>&1; then
    python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  local current_ref target_ref stage_dir backup_dir fe_src fe_ver be_ver wp_ver doc
  current_ref="$(cat "$OPENREGEX_VERSION_FILE" 2>/dev/null || true)"
  msg_info "Checking for ${APP} updates on SunneV/OpenRegex (${OPENREGEX_BRANCH})"
  target_ref="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/SunneV/OpenRegex/commits/${OPENREGEX_BRANCH}" | jq -r '.sha // empty' || true)"
  if [[ -z "$target_ref" ]]; then
    msg_error "Failed to query latest commit for SunneV/OpenRegex (${OPENREGEX_BRANCH}); running installation untouched"
    exit 1
  fi
  if [[ -n "$current_ref" && "$current_ref" == "$target_ref" ]]; then
    msg_ok "${APP} is already up-to-date (${current_ref:0:12})"
    exit 0
  fi

  stage_dir="$(mktemp -d /opt/openregex/.stage.XXXXXX)"
  backup_dir="$(mktemp -d /opt/openregex/.backup.XXXXXX)"
  msg_info "Downloading and building OpenRegex (${target_ref:0:12})"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 120 \
    -o "${stage_dir}/openregex.tar.gz" "https://github.com/SunneV/OpenRegex/archive/${target_ref}.tar.gz"; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Download of SunneV/OpenRegex (${target_ref:0:12}) failed; running installation untouched"
    exit 1
  fi
  mkdir -p "${stage_dir}/src"
  if ! tar -xzf "${stage_dir}/openregex.tar.gz" --strip-components=1 -C "${stage_dir}/src"; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Failed to extract SunneV/OpenRegex archive; running installation untouched"
    exit 1
  fi
  fe_src="${stage_dir}/src/apps/openregex-frontend"
  if [[ ! -d "$fe_src" || ! -d "${stage_dir}/src/apps/openregex-backend/src" ]]; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Downloaded SunneV/OpenRegex archive is missing expected directories"
    exit 1
  fi
  for doc in TERMS.md NOTICE LICENSE THIRD-PARTY-LICENSES.md; do
    if [[ -f "${stage_dir}/src/${doc}" ]]; then
      mkdir -p "${fe_src}/public"
      cp -f "${stage_dir}/src/${doc}" "${fe_src}/public/${doc}"
    fi
  done
  fe_ver="$(jq -r '.version // "2.3.0"' "${fe_src}/package.json" 2>/dev/null || printf '2.3.0')"
  be_ver="$(sed -n 's/^version = "\(.*\)"/\1/p' "${stage_dir}/src/apps/openregex-backend/pyproject.toml" 2>/dev/null | head -n 1 || printf '2.3.1')"
  wp_ver="$(sed -n 's/^version = "\(.*\)"/\1/p' "${stage_dir}/src/workers/worker-python/pyproject.toml" 2>/dev/null | head -n 1 || printf '1.2.0')"

  if ! (
    cd "$fe_src" &&
      VITE_APP_VERSION="$fe_ver" VITE_APP_RELEASE_DATE="Unreleased" VITE_APP_TERMS="" ROBOTS_META="noindex, nofollow" \
      npm install --ignore-scripts --no-audit --no-fund >/dev/null 2>&1 &&
      VITE_APP_VERSION="$fe_ver" VITE_APP_RELEASE_DATE="Unreleased" VITE_APP_TERMS="" ROBOTS_META="noindex, nofollow" \
      npm run build >/dev/null 2>&1
  ) || [[ ! -f "${fe_src}/dist/index.html" ]]; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Failed to build OpenRegex frontend; running installation untouched"
    exit 1
  fi

  mkdir -p "${stage_dir}/app/frontend" "${stage_dir}/app/backend" "${stage_dir}/app/libs" "${stage_dir}/app/worker-python"
  cp -r "${fe_src}/dist/." "${stage_dir}/app/frontend/"
  cp -r "${stage_dir}/src/apps/openregex-backend/src/." "${stage_dir}/app/backend/"
  cp -r "${stage_dir}/src/libs/python-shared/src/." "${stage_dir}/app/libs/"
  cp -r "${stage_dir}/src/workers/worker-python/src/." "${stage_dir}/app/worker-python/"
  if ! $STD uv venv --python /usr/local/bin/python3.14 --clear "${stage_dir}/app/venv" ||
    ! $STD uv pip install --python "${stage_dir}/app/venv/bin/python" fastapi uvicorn redis "pydantic>=2.0.0" regex; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Failed to build OpenRegex Python runtime; running installation untouched"
    exit 1
  fi
  cat <<EOF >"${stage_dir}/app/versions.env"
OPENREGEX_BACKEND_VERSION=${be_ver}
OPENREGEX_FRONTEND_VERSION=${fe_ver}
OPENREGEX_WORKER_PYTHON_VERSION=${wp_ver}
EOF

  msg_info "Creating Backup"
  [[ -d "$OPENREGEX_APP_DIR" ]] && cp -a "$OPENREGEX_APP_DIR" "${backup_dir}/app"
  [[ -f "$OPENREGEX_VERSION_FILE" ]] && cp -a "$OPENREGEX_VERSION_FILE" "${backup_dir}/version"
  msg_ok "Backup Created"

  rm -rf "$OPENREGEX_APP_DIR"
  mv "${stage_dir}/app" "$OPENREGEX_APP_DIR"
  rm -rf "$stage_dir"
  msg_ok "Updated ${APP} application (${target_ref:0:12})"

  msg_info "Restarting Service"
  if ! systemctl restart openregex; then
    msg_error "Failed to restart ${APP}; rolling back"
    if ! openregex_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if openregex_wait_for_health; then
    printf '%s\n' "$target_ref" >"$OPENREGEX_VERSION_FILE"
    rm -rf "$backup_dir"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health + /api/engines probe after update; rolling back"
  if ! openregex_rollback_and_probe "$backup_dir"; then
    msg_error "Backup retained at ${backup_dir} for recovery"
    exit 1
  fi
  rm -rf "$backup_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenRegex frontend (nginx, plain HTTP; proxies /api to the backend):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18021/api/health${CL}"
echo -e "${INFO}${YW} The frontend binds loopback 127.0.0.1:18021 by default. For LAN use, set OPENREGEX_HOST/OPENREGEX_PORT in /opt/openregex/openregex.env (mode 0600), put your own TLS reverse proxy in front (the frontend has no TLS listener), and restart: systemctl restart openregex. The backend is loopback-only on 18022 and only nginx reaches it.${CL}"
echo -e "${INFO}${YW} Redis runs in this container on loopback 127.0.0.1:6379 only (generated requirepass). The password lives in /opt/openregex/openregex.env (REDIS_URL, mode 0600) and /etc/redis/redis.conf (owner redis, mode 0600); values are never printed. Without a reachable Redis the combined service exits and /api/health reports degraded.${CL}"
echo -e "${INFO}${YW} Scope: this installer bundles the frontend, the backend, and the Python worker only (python3.14_re and python3.14_regex engines). The other twelve upstream regex workers, the PostgreSQL/MySQL-backed workers, and the optional AI worker are not bundled: they are separate upstream container images that self-register on the same REDIS_URL when run where they can reach this Redis.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update build SunneV/OpenRegex natively from main with backup-and-restore rollback gated on /api/health + /api/engines.${CL}"
