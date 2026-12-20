#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ahmetoner/whisper-asr-webservice

APP="Whisper ASR Webservice"
var_tags="${var_tags:-ai;speech-to-text;whisper;transcription}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="whisper-asr-webservice"
var_install="${NSAPP}-install"
color
catch_errors

WHISPER_ASR_DEFAULT_HOST="127.0.0.1"
WHISPER_ASR_DEFAULT_PORT="18046"
WHISPER_ASR_DEFAULT_VERSION="2.0.1"
WHISPER_ASR_ROOT="/opt/whisper-asr-webservice"
WHISPER_ASR_ENV_FILE="${WHISPER_ASR_ROOT}/whisper-asr-webservice.env"
WHISPER_ASR_GITHUB_REPO="ahmetoner/whisper-asr-webservice"

whisper_asr_host_valid() {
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

whisper_asr_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

whisper_asr_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

whisper_asr_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WHISPER_ASR_ENV_FILE" ]] || return 1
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
  done < "$WHISPER_ASR_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

whisper_asr_config_host() {
  local val
  val="$(whisper_asr_env_value "WHISPER_ASR_HOST" || true)"
  if [[ -n "$val" ]] && whisper_asr_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$WHISPER_ASR_DEFAULT_HOST"
  fi
}

whisper_asr_config_port() {
  local val
  val="$(whisper_asr_env_value "WHISPER_ASR_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$WHISPER_ASR_DEFAULT_PORT"
  fi
}

whisper_asr_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

whisper_asr_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi '"ok"' <<< "${body%$'\n'*}"
}

whisper_asr_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(whisper_asr_config_host)"
  port="$(whisper_asr_config_port)"
  probe_host="$(whisper_asr_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/health"
  else
    probe_url="${probe_host}:${port}/health"
  fi
  deadline=$((SECONDS + 240))
  while (( SECONDS < deadline )); do
    if whisper_asr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

whisper_asr_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! whisper_asr_version_valid "$requested"; then
      msg_error "Invalid WHISPER_ASR_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${WHISPER_ASR_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && whisper_asr_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$WHISPER_ASR_DEFAULT_VERSION"
  fi
}

whisper_asr_stage_release() {
  local version="$1"
  local app_next="${WHISPER_ASR_ROOT}/app.next"
  local venv_next="${WHISPER_ASR_ROOT}/.venv.next"
  local tmp_tar
  tmp_tar="$(mktemp /tmp/whisper-asr.XXXXXX.tar.gz)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${WHISPER_ASR_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${WHISPER_ASR_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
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

  if ! (
    cd "$app_next"
    UV_PROJECT_ENVIRONMENT="$venv_next" \
      $STD uv sync --locked --no-install-project --no-default-groups --group cpu --python 3.12 >/dev/null 2>&1
    UV_PROJECT_ENVIRONMENT="$venv_next" \
      $STD uv sync --locked --no-build --no-default-groups --group cpu --python 3.12 >/dev/null 2>&1
  ); then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

whisper_asr_rollback_and_probe() {
  local app_dir="${WHISPER_ASR_ROOT}/app"
  local app_prev="${WHISPER_ASR_ROOT}/app.previous"
  local venv_dir="${WHISPER_ASR_ROOT}/.venv"
  local venv_prev="${WHISPER_ASR_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup Whisper ASR directories missing; rollback failed"
    return 1
  fi

  systemctl stop whisper-asr-webservice 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart whisper-asr-webservice; then
    msg_error "Rollback failed to restart whisper-asr-webservice"
    return 1
  fi
  if ! whisper_asr_wait_for_health; then
    msg_error "Rolled back Whisper ASR Webservice, but /health probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /health"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/whisper-asr-webservice ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.12" setup_uv
  fi

  local version=""
  version="$(whisper_asr_resolve_version "${WHISPER_ASR_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${WHISPER_ASR_ROOT}/version.txt" ]]; then
    current_version="$(cat "${WHISPER_ASR_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${WHISPER_ASR_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! whisper_asr_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${WHISPER_ASR_ROOT}/app"
  local app_next="${WHISPER_ASR_ROOT}/app.next"
  local app_prev="${WHISPER_ASR_ROOT}/app.previous"
  local venv_dir="${WHISPER_ASR_ROOT}/.venv"
  local venv_next="${WHISPER_ASR_ROOT}/.venv.next"
  local venv_prev="${WHISPER_ASR_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop whisper-asr-webservice 2>/dev/null || true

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
  if ! systemctl restart whisper-asr-webservice; then
    msg_error "Service restart failed after swap, rolling back"
    whisper_asr_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} /health"
  if ! whisper_asr_wait_for_health; then
    msg_error "/health probe failed after swap, rolling back"
    whisper_asr_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${WHISPER_ASR_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WHISPER_ASR_HOST="${WHISPER_ASR_HOST:-$WHISPER_ASR_DEFAULT_HOST}"
  WHISPER_ASR_PORT="${WHISPER_ASR_PORT:-$WHISPER_ASR_DEFAULT_PORT}"

  if ! whisper_asr_host_valid "$WHISPER_ASR_HOST"; then
    msg_error "Invalid WHISPER_ASR_HOST '${WHISPER_ASR_HOST}'"
    exit 1
  fi
  whisper_asr_port_valid "WHISPER_ASR_PORT" "$WHISPER_ASR_PORT" || exit 1

  export var_whisper_asr_webservice_host="$WHISPER_ASR_HOST"
  export var_whisper_asr_webservice_port="$WHISPER_ASR_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container (plain HTTP) or via an authenticated TLS reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}${WHISPER_ASR_HOST}:${WHISPER_ASR_PORT}${CL}"
fi
