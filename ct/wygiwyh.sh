#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eitchtee/WYGIWYH

APP="WYGIWYH"
var_tags="${var_tags:-finance;budgeting;accounting}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="wygiwyh"
var_install="${NSAPP}-install"
color
catch_errors

WYGIWYH_DEFAULT_HOST="127.0.0.1"
WYGIWYH_DEFAULT_PORT="18116"
WYGIWYH_DEFAULT_VERSION="0.28.0"
WYGIWYH_ROOT="/opt/wygiwyh"
WYGIWYH_ENV_FILE="${WYGIWYH_ROOT}/wygiwyh.env"
WYGIWYH_VAR_DIR="${WYGIWYH_ROOT}/var/wygiwyh"
WYGIWYH_GITHUB_REPO="eitchtee/WYGIWYH"

wygiwyh_host_valid() {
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

wygiwyh_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

wygiwyh_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

wygiwyh_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WYGIWYH_ENV_FILE" ]] || return 1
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
  done < "$WYGIWYH_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

wygiwyh_config_host() {
  local val
  val="$(wygiwyh_env_value "WYGIWYH_HOST" || true)"
  if [[ -n "$val" ]] && wygiwyh_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$WYGIWYH_DEFAULT_HOST"
  fi
}

wygiwyh_config_port() {
  local val
  val="$(wygiwyh_env_value "WYGIWYH_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$WYGIWYH_DEFAULT_PORT"
  fi
}

wygiwyh_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

wygiwyh_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi "WYGIWYH" <<< "${body%$'\n'*}"
}

wygiwyh_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(wygiwyh_config_host)"
  port="$(wygiwyh_config_port)"
  probe_host="$(wygiwyh_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/login/"
  else
    probe_url="${probe_host}:${port}/login/"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if wygiwyh_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

wygiwyh_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! wygiwyh_version_valid "$requested"; then
      msg_error "Invalid WYGIWYH_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${WYGIWYH_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && wygiwyh_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$WYGIWYH_DEFAULT_VERSION"
  fi
}

wygiwyh_stage_release() {
  local version="$1"
  local app_next="${WYGIWYH_ROOT}/app.next"
  local venv_next="${WYGIWYH_ROOT}/.venv.next"
  local tmp_tar
  tmp_tar="$(mktemp /tmp/wygiwyh.XXXXXX.tar.gz)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${WYGIWYH_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${WYGIWYH_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
      rm -f "$tmp_tar"
      return 1
    fi
  fi

  rm -rf "$app_next" "$venv_next"
  mkdir -p "$app_next"
  if ! tar -xzf "$tmp_tar" -C "$app_next" --strip-components=1; then
    rm -rf "$tmp_tar" "$app_next"
    return 1
  fi
  rm -f "$tmp_tar"

  if [[ -d "${app_next}/frontend" ]]; then
    if ! (
      cd "${app_next}/frontend" || exit 1
      wygiwyh_toks=()
      wygiwyh_rest="${wygiwyh_operator_node_options} "
      while [[ -n "${wygiwyh_rest// /}" ]]; do
        wygiwyh_rest="${wygiwyh_rest#"${wygiwyh_rest%%[! ]*}"}"
        [[ -n "$wygiwyh_rest" ]] || break
        wygiwyh_tok=""
        wygiwyh_i=0
        wygiwyh_len=${#wygiwyh_rest}
        while (( wygiwyh_i < wygiwyh_len )); do
          wygiwyh_ch="${wygiwyh_rest:wygiwyh_i:1}"
          case "$wygiwyh_ch" in
          '"')
            wygiwyh_tok+='"'
            ((wygiwyh_i+=1))
            while (( wygiwyh_i < wygiwyh_len )); do
              wygiwyh_inner="${wygiwyh_rest:wygiwyh_i:1}"
              if [[ "$wygiwyh_inner" == '"' ]]; then
                wygiwyh_tok+='"'
                ((wygiwyh_i+=1))
                break
              elif [[ "$wygiwyh_inner" == '\' ]] && (( wygiwyh_i + 1 < wygiwyh_len )); then
                wygiwyh_tok+="$wygiwyh_inner${wygiwyh_rest:wygiwyh_i+1:1}"
                ((wygiwyh_i+=2))
              else
                wygiwyh_tok+="$wygiwyh_inner"
                ((wygiwyh_i+=1))
              fi
            done
            ;;
          ' ')
            break
            ;;
          *)
            wygiwyh_tok+="$wygiwyh_ch"
            ((wygiwyh_i+=1))
            ;;
          esac
        done
        wygiwyh_rest="${wygiwyh_rest:wygiwyh_i}"
        wygiwyh_toks+=("$wygiwyh_tok")
      done
      wygiwyh_build_opts=""
      wygiwyh_skip_heap_value=0
      for wygiwyh_tok in "${wygiwyh_toks[@]}"; do
        if [[ "$wygiwyh_skip_heap_value" == "1" ]]; then
          if [[ "$wygiwyh_tok" =~ ^[0-9]+$ ]]; then
            wygiwyh_skip_heap_value=0
            continue
          fi
          echo "ERROR: --max-old-space-size in NODE_OPTIONS requires a numeric value" >&2
          exit 1
        fi
        case "$wygiwyh_tok" in
        --max-old-space-size=*) ;;
        --max-old-space-size) wygiwyh_skip_heap_value=1 ;;
        *) wygiwyh_build_opts="${wygiwyh_build_opts:+${wygiwyh_build_opts} }${wygiwyh_tok}" ;;
        esac
      done
      export NODE_OPTIONS="${wygiwyh_build_opts:+${wygiwyh_build_opts} }--max-old-space-size=768"
      npm ci --no-audit --no-fund >/dev/null 2>&1 && npm run build >/dev/null 2>&1
    ); then
      rm -rf "$app_next"
      return 1
    fi
  fi

  if [[ -f "${app_next}/uv.lock" ]]; then
    if ! (cd "$app_next" && UV_PROJECT_ENVIRONMENT="$venv_next" uv sync --locked --no-dev --python 3.14 >/dev/null 2>&1); then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
  else
    if ! uv venv --python 3.14 "$venv_next" >/dev/null 2>&1; then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
    if ! uv pip install --python "${venv_next}/bin/python" -r "${app_next}/requirements.txt" >/dev/null 2>&1; then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
  fi

  if [[ -f "${app_next}/app/WYGIWYH/settings.py" ]]; then
    sed -i 's|ATTACHMENT_MEDIA_ROOT\s*=.*|ATTACHMENT_MEDIA_ROOT = os.environ.get("WYGIWYH_ATTACHMENT_MEDIA_ROOT", os.path.join(BASE_DIR, "attachments"))|' \
      "${app_next}/app/WYGIWYH/settings.py" || true
  fi
  if [[ -d "${app_next}/app" ]]; then
    (
      cd "${app_next}/app"
      "${venv_next}/bin/python" manage.py compilemessages >/dev/null 2>&1 || true
      SECRET_KEY="build-static-placeholder" "${venv_next}/bin/python" manage.py collectstatic --noinput >/dev/null 2>&1 || true
    )
  fi
  return 0
}

wygiwyh_rollback_and_probe() {
  local app_dir="${WYGIWYH_ROOT}/app"
  local app_prev="${WYGIWYH_ROOT}/app.previous"
  local venv_dir="${WYGIWYH_ROOT}/.venv"
  local venv_prev="${WYGIWYH_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup WYGIWYH directories missing; rollback failed"
    return 1
  fi

  systemctl stop wygiwyh 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart wygiwyh; then
    msg_error "Rollback failed to restart wygiwyh"
    return 1
  fi
  if ! wygiwyh_wait_for_health; then
    msg_error "Rolled back WYGIWYH, but /login/ probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /login/"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/wygiwyh ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  local wygiwyh_operator_node_options="${NODE_OPTIONS:-}"
  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="22" setup_nodejs
  fi
  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.14" setup_uv
  fi

  local version=""
  version="$(wygiwyh_resolve_version "${WYGIWYH_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${WYGIWYH_ROOT}/version.txt" ]]; then
    current_version="$(cat "${WYGIWYH_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${WYGIWYH_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! wygiwyh_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${WYGIWYH_ROOT}/app"
  local app_next="${WYGIWYH_ROOT}/app.next"
  local app_prev="${WYGIWYH_ROOT}/app.previous"
  local venv_dir="${WYGIWYH_ROOT}/.venv"
  local venv_next="${WYGIWYH_ROOT}/.venv.next"
  local venv_prev="${WYGIWYH_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop wygiwyh 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$app_next" "$app_dir"
  mv "$venv_next" "$venv_dir"
  for _venv_script in "${venv_dir}/bin"/*; do
    [[ -f "$_venv_script" && ! -L "$_venv_script" ]] || continue
    if IFS= read -r _shebang_line < "$_venv_script" && [[ "$_shebang_line" == '#!'*python* ]]; then
      sed -i "1s|.*|#!${venv_dir}/bin/python|" "$_venv_script"
    fi
  done

  msg_info "Restarting ${APP}"
  if ! systemctl restart wygiwyh; then
    msg_error "Service restart failed after swap, rolling back"
    wygiwyh_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} /login/"
  if ! wygiwyh_wait_for_health; then
    msg_error "/login/ probe failed after swap, rolling back"
    wygiwyh_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${WYGIWYH_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WYGIWYH_HOST="${WYGIWYH_HOST:-$WYGIWYH_DEFAULT_HOST}"
  WYGIWYH_PORT="${WYGIWYH_PORT:-$WYGIWYH_DEFAULT_PORT}"

  if ! wygiwyh_host_valid "$WYGIWYH_HOST"; then
    msg_error "Invalid WYGIWYH_HOST '${WYGIWYH_HOST}'"
    exit 1
  fi
  wygiwyh_port_valid "WYGIWYH_PORT" "$WYGIWYH_PORT" || exit 1

  export var_wygiwyh_host="$WYGIWYH_HOST"
  export var_wygiwyh_port="$WYGIWYH_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${WYGIWYH_HOST}:${WYGIWYH_PORT}/login/${CL}"
fi
