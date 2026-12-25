#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pluja/anysub

APP="Whishper"
var_tags="${var_tags:-ai;transcription;subtitles;whisper}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="whishper"
var_install="${NSAPP}-install"
color
catch_errors

WHISHPER_DEFAULT_HOST="127.0.0.1"
WHISHPER_DEFAULT_PORT="18016"
WHISHPER_DEFAULT_VERSION="4.4.0"
WHISHPER_ROOT="/opt/whishper"
WHISHPER_ENV_FILE="${WHISHPER_ROOT}/whishper.env"
WHISHPER_VAR_DIR="${WHISHPER_ROOT}/var/whishper"
WHISHPER_GITHUB_REPO="pluja/anysub"

whishper_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  case "$host" in
    localhost|0.0.0.0) return 0 ;;
    *) ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    local IFS='.'
    local -a octets
    read -ra octets <<< "$host"
    local o
    for o in "${octets[@]}"; do
      [[ "$o" =~ ^[0-9]+$ ]] && (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
  fi
  return 1
}

whishper_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

whishper_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

whishper_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WHISHPER_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    found="$val"
  done < "$WHISHPER_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

whishper_config_host() {
  local val
  val="$(whishper_env_value "WHISHPER_HOST" || true)"
  if [[ -n "$val" ]] && whishper_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$WHISHPER_DEFAULT_HOST"
  fi
}

whishper_config_port() {
  local val
  val="$(whishper_env_value "WHISHPER_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$WHISHPER_DEFAULT_PORT"
  fi
}

whishper_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

whishper_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi '"ok"' <<< "${body%$'\n'*}"
}

whishper_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(whishper_config_host)"
  port="$(whishper_config_port)"
  probe_host="$(whishper_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if whishper_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

whishper_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! whishper_version_valid "$requested"; then
      msg_error "Invalid WHISHPER_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${WHISHPER_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && whishper_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$WHISHPER_DEFAULT_VERSION"
  fi
}

whishper_stage_release() {
  local version="$1"
  local src_next="${WHISHPER_ROOT}/src.next"
  local web_next="${WHISHPER_ROOT}/web.next"
  local venv_next="${WHISHPER_VAR_DIR}/cpu/venv.next"
  local tmp_tar
  tmp_tar="$(mktemp /tmp/whishper.XXXXXX.tar.gz)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
    "https://github.com/${WHISHPER_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
      "https://github.com/${WHISHPER_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
      rm -f "$tmp_tar"
      return 1
    fi
  fi

  rm -rf "$src_next" "$web_next" "$venv_next"
  mkdir -p "$src_next" "$web_next" "$(dirname "$venv_next")"
  if ! tar -xzf "$tmp_tar" -C "$src_next" --strip-components=1; then
    rm -rf "$tmp_tar" "$src_next" "$web_next"
    return 1
  fi
  rm -f "$tmp_tar"

  if ! (
    cd "$src_next"
    pnpm install --frozen-lockfile >/dev/null 2>&1
    pnpm --filter @anysub/web build >/dev/null 2>&1
    pnpm --filter @anysub/web deploy --prod "$web_next" >/dev/null 2>&1
  ); then
    rm -rf "$src_next" "$web_next"
    return 1
  fi

  for sub in build migrations scripts; do
    [[ -d "${src_next}/apps/web/${sub}" ]] && cp -a "${src_next}/apps/web/${sub}" "${web_next}/"
  done

  if ! (
    cd "${src_next}/workers/inference"
    UV_PYTHON_INSTALL_DIR=/opt/uv-python UV_PROJECT_ENVIRONMENT="$venv_next" \
      uv sync --locked --no-dev --extra speech --extra cpu --python 3.12 >/dev/null 2>&1
  ); then
    rm -rf "$src_next" "$web_next" "$venv_next"
    return 1
  fi
  id whishper >/dev/null 2>&1 && chown -R whishper:whishper "$web_next" "$venv_next"
  return 0
}

whishper_rollback_and_probe() {
  local src_dir="${WHISHPER_ROOT}/src"
  local src_prev="${WHISHPER_ROOT}/src.previous"
  local web_dir="${WHISHPER_ROOT}/web"
  local web_prev="${WHISHPER_ROOT}/web.previous"
  local venv_dir="${WHISHPER_VAR_DIR}/cpu/venv"
  local venv_prev="${WHISHPER_VAR_DIR}/cpu/venv.previous"

  if [[ ! -d "$web_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup Whishper directories missing; rollback failed"
    return 1
  fi

  systemctl stop whishper 2>/dev/null || true
  rm -rf "${src_dir}.failed" "${web_dir}.failed" "${venv_dir}.failed"
  [[ -e "$src_dir" ]] && mv "$src_dir" "${src_dir}.failed"
  [[ -e "$web_dir" ]] && mv "$web_dir" "${web_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  [[ -d "$src_prev" ]] && mv "$src_prev" "$src_dir"
  mv "$web_prev" "$web_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart whishper; then
    msg_error "Rollback failed to restart whishper"
    return 1
  fi
  if ! whishper_wait_for_health; then
    msg_error "Rolled back Whishper, but /api/health probe still failed"
    return 1
  fi
  rm -rf "${src_dir}.failed" "${web_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /api/health"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local launcher_target=""
  launcher_target="$(readlink -f /usr/local/bin/whishper 2>/dev/null || true)"
  if [[ ! -x /usr/local/bin/whishper || ! -d "${WHISHPER_ROOT}/src" || ! -d "${WHISHPER_ROOT}/web" || ! -d "${WHISHPER_VAR_DIR}/cpu/venv" || "$launcher_target" == *"/current/"* || "$launcher_target" == *"/versions/"* || "$launcher_target" == *"/libexec/"* ]]; then
    msg_error "${APP} uses a legacy tap layout or incomplete native installation; recreate the container with the native installer."
    exit 1
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi
  if ! command -v pnpm >/dev/null 2>&1; then
    npm install -g pnpm >/dev/null 2>&1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.12" setup_uv
  fi

  local version=""
  version="$(whishper_resolve_version "${WHISHPER_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${WHISHPER_ROOT}/version.txt" ]]; then
    current_version="$(cat "${WHISHPER_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${WHISHPER_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! whishper_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local src_dir="${WHISHPER_ROOT}/src"
  local src_next="${WHISHPER_ROOT}/src.next"
  local src_prev="${WHISHPER_ROOT}/src.previous"
  local web_dir="${WHISHPER_ROOT}/web"
  local web_next="${WHISHPER_ROOT}/web.next"
  local web_prev="${WHISHPER_ROOT}/web.previous"
  local venv_dir="${WHISHPER_VAR_DIR}/cpu/venv"
  local venv_next="${WHISHPER_VAR_DIR}/cpu/venv.next"
  local venv_prev="${WHISHPER_VAR_DIR}/cpu/venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop whishper 2>/dev/null || true

  rm -rf "$src_prev" "$web_prev" "$venv_prev"
  [[ -e "$src_dir" ]] && mv "$src_dir" "$src_prev"
  [[ -e "$web_dir" ]] && mv "$web_dir" "$web_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$src_next" "$src_dir"
  mv "$web_next" "$web_dir"
  mv "$venv_next" "$venv_dir"
  for _venv_script in "${venv_dir}/bin"/*; do
    [[ -f "$_venv_script" && ! -L "$_venv_script" ]] || continue
    if IFS= read -r _shebang_line < "$_venv_script" && [[ "$_shebang_line" == '#!'*python* ]]; then
      sed -i "1s|.*|#!${venv_dir}/bin/python|" "$_venv_script"
    fi
  done

  msg_info "Restarting ${APP}"
  if ! systemctl restart whishper; then
    msg_error "Service restart failed after swap, rolling back"
    whishper_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} /api/health"
  if ! whishper_wait_for_health; then
    msg_error "/api/health probe failed after swap, rolling back"
    whishper_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${WHISHPER_ROOT}/version.txt"
  rm -rf "$src_prev" "$web_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WHISHPER_HOST="${WHISHPER_HOST:-$WHISHPER_DEFAULT_HOST}"
  WHISHPER_PORT="${WHISHPER_PORT:-$WHISHPER_DEFAULT_PORT}"

  if ! whishper_host_valid "$WHISHPER_HOST"; then
    msg_error "Invalid WHISHPER_HOST '${WHISHPER_HOST}'"
    exit 1
  fi
  whishper_port_valid "WHISHPER_PORT" "$WHISHPER_PORT" || exit 1

  export var_whishper_host="$WHISHPER_HOST"
  export var_whishper_port="$WHISHPER_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${WHISHPER_HOST}:${WHISHPER_PORT}${CL}"
fi
