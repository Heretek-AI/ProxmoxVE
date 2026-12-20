#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.tryton.org/

APP="Tryton"
var_tags="${var_tags:-erp;accounting;inventory;crm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="tryton"
var_install="${NSAPP}-install"
color
catch_errors

TRYTON_DEFAULT_HOST="127.0.0.1"
TRYTON_DEFAULT_PORT="18062"
TRYTON_DEFAULT_VERSION="8.2.5"
TRYTON_DEFAULT_SAO_VERSION="8.2.4"
TRYTON_ROOT="/opt/tryton"
TRYTON_ENV_FILE="${TRYTON_ROOT}/tryton.env"
TRYTON_CONFIG_FILE="${TRYTON_ROOT}/etc/trytond/trytond.conf"

tryton_bind_valid() {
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

tryton_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

tryton_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

tryton_config_listen() {
  [[ -r "$TRYTON_CONFIG_FILE" ]] || return 1
  awk '
    /^\[web\]/ { in_web=1; next }
    /^\[/ { in_web=0 }
    in_web && /^[[:space:]]*listen[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      gsub(/[[:space:]]+$/, "")
      print
      exit
    }
  ' "$TRYTON_CONFIG_FILE"
}

tryton_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

tryton_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" =~ ^[23][0-9]{2}$ ]]
}

tryton_wait_for_health() {
  local listen host port probe_host probe_url deadline
  listen="$(tryton_config_listen || true)"
  host="${listen%:*}"
  port="${listen##*:}"
  [[ -n "$host" ]] && tryton_bind_valid "$host" || host="$TRYTON_DEFAULT_HOST"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || port="$TRYTON_DEFAULT_PORT"
  probe_host="$(tryton_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if tryton_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

tryton_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! tryton_version_valid "$requested"; then
      msg_error "Invalid TRYTON_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "$requested"
    return 0
  fi

  local ver=""
  ver="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://pypi.org/pypi/trytond/json" 2>/dev/null |
    jq -r '.info.version // empty' 2>/dev/null || true)"
  if [[ -n "$ver" ]] && tryton_version_valid "$ver"; then
    printf '%s\n' "$ver"
  else
    printf '%s\n' "$TRYTON_DEFAULT_VERSION"
  fi
}

tryton_stage_release() {
  local version="$1"
  local series="${version%.*}"
  local venv_next="${TRYTON_ROOT}/.venv.next"
  local sao_next="${TRYTON_ROOT}/sao.next"
  local tmp_sao
  tmp_sao="$(mktemp /tmp/tryton-sao.XXXXXX.tgz)"

  local sao_ver="$TRYTON_DEFAULT_SAO_VERSION"
  local latest_sao=""
  latest_sao="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://downloads.tryton.org/${series}/" 2>/dev/null |
    grep -oE "tryton-sao-${series}\.[0-9]+\.tgz" | sort -V | tail -n1 || true)"
  if [[ -n "$latest_sao" ]]; then
    sao_ver="${latest_sao#tryton-sao-}"
    sao_ver="${sao_ver%.tgz}"
  fi

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://downloads.tryton.org/${series}/tryton-sao-${sao_ver}.tgz" -o "$tmp_sao" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://downloads.tryton.org/8.2/tryton-sao-${TRYTON_DEFAULT_SAO_VERSION}.tgz" -o "$tmp_sao" || {
      rm -f "$tmp_sao"
      return 1
    }
  fi

  rm -rf "$venv_next" "$sao_next"
  mkdir -p "$sao_next"
  if ! tar -xzf "$tmp_sao" -C "$sao_next" --strip-components=1; then
    rm -rf "$tmp_sao" "$sao_next"
    return 1
  fi
  rm -f "$tmp_sao"

  if [[ -f "${sao_next}/package.json" ]]; then
    (cd "$sao_next" && npm install --legacy-peer-deps --omit=dev --no-audit --no-fund >/dev/null 2>&1) || true
  fi

  if ! uv venv --python 3.13 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$venv_next" "$sao_next"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" \
    "trytond[postgresql]==${version}" \
    "trytond-company==${series}.*" \
    "trytond-country==${series}.*" \
    "trytond-currency==${series}.*" \
    "trytond-party==${series}.*" \
    "trytond-product==${series}.*" \
    "trytond-account==${series}.*" \
    "trytond-account-invoice==${series}.*" \
    "trytond-sale==${series}.*" \
    "trytond-purchase==${series}.*" \
    "trytond-stock==${series}.*" \
    "trytond-project==${series}.*" \
    "trytond-production==${series}.*" >/dev/null 2>&1; then
    rm -rf "$venv_next" "$sao_next"
    return 1
  fi
  return 0
}

tryton_rollback_and_probe() {
  local venv_dir="${TRYTON_ROOT}/.venv"
  local venv_prev="${TRYTON_ROOT}/.venv.previous"
  local sao_dir="${TRYTON_ROOT}/sao"
  local sao_prev="${TRYTON_ROOT}/sao.previous"

  if [[ ! -d "$venv_prev" || ! -d "$sao_prev" ]]; then
    msg_error "Backup Tryton directories missing; rollback failed"
    return 1
  fi

  systemctl stop tryton 2>/dev/null || true
  rm -rf "${venv_dir}.failed" "${sao_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  [[ -e "$sao_dir" ]] && mv "$sao_dir" "${sao_dir}.failed"
  mv "$venv_prev" "$venv_dir"
  mv "$sao_prev" "$sao_dir"

  if ! systemctl restart tryton; then
    msg_error "Rollback failed to restart tryton"
    return 1
  fi
  if ! tryton_wait_for_health; then
    msg_error "Rolled back Tryton, but GET / probe still failed"
    return 1
  fi
  rm -rf "${venv_dir}.failed" "${sao_dir}.failed"
  msg_ok "Rolled back ${APP} and verified GET /"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local launcher_target=""
  launcher_target="$(readlink -f /usr/local/bin/trytond 2>/dev/null || true)"
  if [[ ! -x /usr/local/bin/trytond || ! -d "${TRYTON_ROOT}/.venv" || ! -d "${TRYTON_ROOT}/sao" || "$launcher_target" == *"/current/"* || "$launcher_target" == *"/versions/"* || "$launcher_target" == *"/libexec/"* ]]; then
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
  version="$(tryton_resolve_version "${TRYTON_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${TRYTON_ROOT}/version.txt" ]]; then
    current_version="$(cat "${TRYTON_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${TRYTON_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! tryton_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local venv_dir="${TRYTON_ROOT}/.venv"
  local venv_next="${TRYTON_ROOT}/.venv.next"
  local venv_prev="${TRYTON_ROOT}/.venv.previous"
  local sao_dir="${TRYTON_ROOT}/sao"
  local sao_next="${TRYTON_ROOT}/sao.next"
  local sao_prev="${TRYTON_ROOT}/sao.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop tryton 2>/dev/null || true

  rm -rf "$venv_prev" "$sao_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  [[ -e "$sao_dir" ]] && mv "$sao_dir" "$sao_prev"
  mv "$venv_next" "$venv_dir"
  for _venv_script in "${venv_dir}/bin"/*; do
    [[ -f "$_venv_script" && ! -L "$_venv_script" ]] || continue
    if IFS= read -r _shebang_line < "$_venv_script" && [[ "$_shebang_line" == '#!'*python* ]]; then
      sed -i "1s|.*|#!${venv_dir}/bin/python|" "$_venv_script"
    fi
  done
  mv "$sao_next" "$sao_dir"

  for cmd in trytond trytond-admin trytond-cron trytond-worker; do
    [[ -x "${venv_dir}/bin/${cmd}" ]] && ln -sf "${venv_dir}/bin/${cmd}" "/usr/local/bin/${cmd}"
  done

  msg_info "Restarting ${APP}"
  if ! systemctl restart tryton; then
    msg_error "Service restart failed after swap, rolling back"
    tryton_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} web client"
  if ! tryton_wait_for_health; then
    msg_error "GET / probe failed after swap, rolling back"
    tryton_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${TRYTON_ROOT}/version.txt"
  rm -rf "$venv_prev" "$sao_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  TRYTON_HOST="${TRYTON_HOST:-$TRYTON_DEFAULT_HOST}"
  TRYTON_PORT="${TRYTON_PORT:-$TRYTON_DEFAULT_PORT}"

  if ! tryton_bind_valid "$TRYTON_HOST"; then
    msg_error "Invalid TRYTON_HOST '${TRYTON_HOST}'"
    exit 1
  fi
  tryton_port_valid "TRYTON_PORT" "$TRYTON_PORT" || exit 1

  export var_tryton_host="$TRYTON_HOST"
  export var_tryton_port="$TRYTON_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${TRYTON_HOST}:${TRYTON_PORT}${CL}"
fi
