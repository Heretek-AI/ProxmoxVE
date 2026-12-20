#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/yumata/lampa

APP="Lampa"
var_tags="${var_tags:-media;streaming;frontend}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_lampa_host="${var_lampa_host:-}"
export var_lampa_port="${var_lampa_port:-}"

header_info "$APP"
variables
NSAPP="lampa"
var_install="${NSAPP}-install"
color
catch_errors

readonly LAMPA_DEFAULT_HOST="127.0.0.1"
readonly LAMPA_DEFAULT_PORT="18064"
LAMPA_BASE_DIR="/opt/lampa"
LAMPA_RELEASES_DIR="${LAMPA_BASE_DIR}/releases"
LAMPA_CURRENT_LINK="${LAMPA_BASE_DIR}/current"
LAMPA_ENV_FILE="${LAMPA_BASE_DIR}/lampa.env"
LAMPA_VERSION_FILE="${LAMPA_BASE_DIR}/.installed_version"

lampa_env_value() {
  local key="$1" raw
  raw="$(sed -n "s/^${key}=//p" "$LAMPA_ENV_FILE" 2>/dev/null | tail -n 1)"
  case "$raw" in
  \"*\")
    raw="${raw#\"}"
    raw="${raw%\"}"
    ;;
  \'*\')
    raw="${raw#\'}"
    raw="${raw%\'}"
    ;;
  *) ;;
  esac
  printf '%s\n' "$raw"
}

lampa_config_host() {
  local host=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    host="$(lampa_env_value LAMPA_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$LAMPA_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

lampa_config_port() {
  local port="" digits=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    port="$(lampa_env_value LAMPA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="" ;;
  *) ;;
  esac
  digits="${port#"${port%%[!0]*}"}"
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    printf '%s\n' "$LAMPA_DEFAULT_PORT"
    return 0
  fi
  printf '%s\n' "$digits"
}

lampa_probe_host() {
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

lampa_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"Lampa"* ]]
}

lampa_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(lampa_probe_host "$(lampa_config_host)")"
  port="$(lampa_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if lampa_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

lampa_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$LAMPA_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart lampa; then
    msg_error "Lampa rollback failed to restart the previous release"
    return 1
  fi
  if ! lampa_wait_for_health; then
    msg_error "Lampa rollback restarted but failed the health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$LAMPA_BASE_DIR" || ! -e "$LAMPA_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${LAMPA_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${LAMPA_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$LAMPA_ENV_FILE" ]]; then
    msg_error "Required ${LAMPA_ENV_FILE} is missing or empty; refusing to update."
    exit 1
  fi

  local ref="${LAMPA_REF:-main}" target_version="" installed_version=""
  local commit_json="" previous_target="" release_dir="" build_tmp=""
  local bind_host bind_port
  bind_host="$(lampa_config_host)"
  bind_port="$(lampa_config_port)"
  if [[ -s "$LAMPA_VERSION_FILE" ]]; then
    installed_version="$(cat "$LAMPA_VERSION_FILE")"
  fi

  msg_info "Checking upstream Lampa commit (${ref})"
  if [[ -n "${LAMPA_VERSION:-}" && "${LAMPA_VERSION}" != "latest" ]]; then
    target_version="${LAMPA_VERSION}"
  else
    commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/yumata/lampa/commits/${ref}")" || {
      msg_error "Failed to query upstream Lampa commit on ${ref}"
      exit 1
    }
    target_version="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  fi
  if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target version: ${target_version}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${LAMPA_CURRENT_LINK}/site/index.html" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  msg_info "Downloading and staging ${APP} (${target_version})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/yumata/lampa/archive/${target_version}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} source archive (${target_version})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if [[ ! -f "${build_tmp}/src/index.html" ]] || [[ ! -f "${build_tmp}/src/app.min.js" ]]; then
    rm -rf "$build_tmp"
    msg_error "${APP} archive missing index.html or app.min.js; live service was not touched"
    exit 1
  fi

  release_dir="${LAMPA_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/site"
  for entry in "${build_tmp}/src"/* "${build_tmp}/src"/.[!.]*; do
    [[ -e "$entry" ]] || continue
    case "$(basename -- "$entry")" in
    Dockerfile | .dockerignore)
      continue
      ;;
    *)
      cp -a "$entry" "${release_dir}.staging/site/"
      ;;
    esac
  done
  if [[ -f "${release_dir}.staging/site/msx/start.json" ]]; then
    local lampa_scheme="${LAMPA_PUBLIC_SCHEME:-http}"
    case "$lampa_scheme" in
    http | https) ;;
    *)
      msg_error "Invalid LAMPA_PUBLIC_SCHEME: ${lampa_scheme} (expected http or https)"
      exit 1
      ;;
    esac
    sed -i "s|{domain}|${bind_host}:${bind_port}|g; s|{PREFIX}|${lampa_scheme}://|g" \
      "${release_dir}.staging/site/msx/start.json"
  fi
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$LAMPA_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$LAMPA_CURRENT_LINK"
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Restarting Service"
  if ! systemctl restart lampa; then
    msg_error "Service restart failed on updated release; rolling back"
    lampa_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if lampa_wait_for_health; then
    printf '%s\n' "$target_version" >"$LAMPA_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$LAMPA_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the health probe on the updated release; rolling back"
  lampa_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Lampa static web client (plain HTTP on the container address; nginx has no TLS listener configured):%s\n%s%s Service environment: /opt/lampa/lampa.env (mode 0600, preserved across updates); nginx logs under /opt/lampa/var/lampa/run/nginx/logs.%s\n%s%s No default credentials or server-side accounts: catalog data and playback happen in the browser against third-party sources.%s\n%s%s Loopback bind 127.0.0.1:18064 by default. For LAN or public use, edit /opt/lampa/lampa.env, place a TLS reverse proxy in front, and restart: systemctl restart lampa.%s\n%s%s Updates via /usr/bin/update stage the latest yumata/lampa main commit before restarting nginx, gate on the bounded GET / probe, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
