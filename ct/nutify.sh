#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DartSteven/Nutify

APP="Nutify"
var_tags="${var_tags:-ups;monitoring;nut}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="nutify"
var_install="${NSAPP}-install"
color
catch_errors

NUTIFY_DEFAULT_HOST="127.0.0.1"
NUTIFY_DEFAULT_PORT="18039"
NUTIFY_DEFAULT_VERSION="0.3.0"
NUTIFY_ROOT="/opt/nutify"
NUTIFY_ENV_FILE="${NUTIFY_ROOT}/nutify.env"
NUTIFY_VAR_DIR="${NUTIFY_ROOT}/var/nutify"
NUTIFY_GITHUB_REPO="DartSteven/Nutify"

nutify_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

nutify_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$NUTIFY_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    lhs="${lhs#export }"
    lhs="${lhs#"${lhs%%[![:space:]]*}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" != \"*\" && "$val" != \'*\' ]]; then
      val="${val%%[[:space:]]#*}"
      val="${val%"${val##*[![:space:]]}"}"
    fi
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    found="$val"
  done < "$NUTIFY_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

nutify_settings_value() {
  local key="$1" var_dir setting_file val
  var_dir="$(nutify_env_value "NUTIFY_VAR" || true)"
  var_dir="${var_dir:-$NUTIFY_VAR_DIR}"
  setting_file="${var_dir}/app/config/settings.txt"
  [[ -r "$setting_file" ]] || return 1
  val="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$setting_file" | tail -n 1)"
  val="${val%%$'\r'}"
  val="${val%%#*}"
  val="${val%"${val##*[![:space:]]}"}"
  [[ -n "$val" ]] || return 1
  printf '%s\n' "$val"
}

nutify_config_host() {
  local val
  val="$(nutify_settings_value "SERVER_HOST" || true)"
  if [[ -z "$val" ]]; then
    val="$(nutify_env_value "NUTIFY_HOST" || true)"
  fi
  case "$val" in
  '' | *[!A-Za-z0-9.:-]*) val="$NUTIFY_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$val"
}

nutify_config_port() {
  local val
  val="$(nutify_settings_value "SERVER_PORT" || true)"
  if [[ -z "$val" ]]; then
    val="$(nutify_env_value "NUTIFY_PORT" || true)"
  fi
  if [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$NUTIFY_DEFAULT_PORT"
  fi
}

nutify_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost | "") printf '127.0.0.1\n' ;;
  ::) printf '127.0.0.1\n' ;;
  \[*\]) printf '%s\n' "$host" ;;
  *:*) printf '[%s]\n' "$host" ;;
  *) printf '%s\n' "$host" ;;
  esac
}

nutify_wait_for_health() {
  local host port probe_host deadline code probe_url
  local probe_scheme="${NUTIFY_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid NUTIFY_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  host="$(nutify_config_host)"
  port="$(nutify_config_port)"
  probe_host="$(nutify_probe_host "$host")"
  probe_url="${probe_scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
    if [[ "$code" =~ ^[23][0-9]{2}$ ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

nutify_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! nutify_version_valid "$requested"; then
      msg_error "Invalid NUTIFY_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${NUTIFY_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && nutify_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$NUTIFY_DEFAULT_VERSION"
  fi
}

nutify_stage_release() {
  local version="$1"
  local app_next="${NUTIFY_ROOT}/app.next"
  local venv_next="${NUTIFY_ROOT}/.venv.next"
  local tmp_tar tmp_extract req_tmp
  tmp_tar="$(mktemp /tmp/nutify.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/nutify-src.XXXXXX)"
  req_tmp="$(mktemp /tmp/nutify-req.XXXXXX.txt)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${NUTIFY_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${NUTIFY_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
      rm -rf "$tmp_tar" "$tmp_extract" "$req_tmp"
      return 1
    fi
  fi

  if ! tar -xzf "$tmp_tar" -C "$tmp_extract" --strip-components=1; then
    rm -rf "$tmp_tar" "$tmp_extract" "$req_tmp"
    return 1
  fi
  rm -f "$tmp_tar"

  rm -rf "$app_next" "$venv_next"
  mkdir -p "$app_next"
  cp -a "${tmp_extract}/." "${app_next}/"
  rm -rf "$tmp_extract"

  if [[ -d "${app_next}/nutify/frontend/app" ]]; then
    if ! (
      cd "${app_next}/nutify/frontend/app" || exit 1
      export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
      npm ci --no-audit --no-fund >/dev/null 2>&1 && npm run build >/dev/null 2>&1
    ); then
      rm -rf "$app_next" "$venv_next" "$req_tmp"
      return 1
    fi
  fi

  if [[ ! -f "${app_next}/nutify/requirements.txt" ]]; then
    rm -rf "$app_next" "$venv_next" "$req_tmp"
    return 1
  fi
  grep -vi '^kaleido==' "${app_next}/nutify/requirements.txt" >"$req_tmp"

  if ! uv venv --python 3.13 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next" "$req_tmp"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" -r "$req_tmp" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next" "$req_tmp"
    return 1
  fi
  rm -f "$req_tmp"
  return 0
}

nutify_rollback_and_probe() {
  local app_dir="${NUTIFY_ROOT}/app"
  local app_prev="${NUTIFY_ROOT}/app.previous"
  local venv_dir="${NUTIFY_ROOT}/.venv"
  local venv_prev="${NUTIFY_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup release directories missing; rollback failed; check journalctl -u nutify"
    return 1
  fi

  systemctl stop nutify 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl start nutify; then
    msg_error "Rollback service start failed; check journalctl -u nutify"
    return 1
  fi
  if ! nutify_wait_for_health; then
    msg_error "Rollback started service, but health probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified health probe"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/nutify ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  local launcher_target=""
  launcher_target="$(readlink -f /usr/local/bin/nutify 2>/dev/null || true)"
  if [[ "$launcher_target" == *"/current/"* || "$launcher_target" == *"/versions/"* || "$launcher_target" == *"/libexec/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="22" setup_nodejs
  fi
  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.13" setup_uv
  fi

  local version=""
  version="$(nutify_resolve_version "${NUTIFY_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${NUTIFY_ROOT}/version.txt" ]]; then
    current_version="$(cat "${NUTIFY_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${NUTIFY_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! nutify_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${NUTIFY_ROOT}/app"
  local app_next="${NUTIFY_ROOT}/app.next"
  local app_prev="${NUTIFY_ROOT}/app.previous"
  local venv_dir="${NUTIFY_ROOT}/.venv"
  local venv_next="${NUTIFY_ROOT}/.venv.next"
  local venv_prev="${NUTIFY_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop nutify 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$app_next" "$app_dir"
  mv "$venv_next" "$venv_dir"

  msg_info "Starting ${APP}"
  if ! systemctl start nutify; then
    msg_error "Service start failed after swap, rolling back"
    nutify_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} health"
  if ! nutify_wait_for_health; then
    msg_error "Health probe failed after swap, rolling back"
    nutify_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${NUTIFY_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  export var_nutify_host="${NUTIFY_HOST:-$NUTIFY_DEFAULT_HOST}"
  export var_nutify_port="${NUTIFY_PORT:-$NUTIFY_DEFAULT_PORT}"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${var_nutify_host}:${var_nutify_port}${CL}"
fi
