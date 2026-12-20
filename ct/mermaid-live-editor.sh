#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mermaid-js/mermaid-live-editor

APP="Mermaid Live Editor"
var_tags="${var_tags:-diagram;editor;static-pwa}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_mermaid_live_editor_host="${var_mermaid_live_editor_host:-}"
export var_mermaid_live_editor_port="${var_mermaid_live_editor_port:-}"

header_info "$APP"
variables
NSAPP="mermaid-live-editor"
var_install="${NSAPP}-install"
color
catch_errors

readonly MERMAID_LIVE_EDITOR_DEFAULT_HOST="127.0.0.1"
readonly MERMAID_LIVE_EDITOR_DEFAULT_PORT="18029"
MERMAID_LIVE_EDITOR_BASE_DIR="/opt/mermaid-live-editor"
MERMAID_LIVE_EDITOR_RELEASES_DIR="${MERMAID_LIVE_EDITOR_BASE_DIR}/releases"
MERMAID_LIVE_EDITOR_CURRENT_LINK="${MERMAID_LIVE_EDITOR_BASE_DIR}/current"
MERMAID_LIVE_EDITOR_ENV_FILE="${MERMAID_LIVE_EDITOR_BASE_DIR}/mermaid-live-editor.env"
MERMAID_LIVE_EDITOR_VERSION_FILE="${MERMAID_LIVE_EDITOR_BASE_DIR}/.installed_version"

mermaid_live_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MERMAID_LIVE_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

mermaid_live_editor_config_host() {
  local host=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    host="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MERMAID_LIVE_EDITOR_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

mermaid_live_editor_config_port() {
  local port=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    port="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MERMAID_LIVE_EDITOR_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MERMAID_LIVE_EDITOR_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

mermaid_live_editor_probe_host() {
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

mermaid_live_editor_wait_for_site() {
  local probe_host port deadline code probe_url
  local probe_scheme="${MERMAID_LIVE_EDITOR_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid MERMAID_LIVE_EDITOR_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(mermaid_live_editor_probe_host "$(mermaid_live_editor_config_host)")"
  port="$(mermaid_live_editor_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 3
  done
  return 1
}

mermaid_live_editor_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$MERMAID_LIVE_EDITOR_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart mermaid-live-editor; then
    msg_error "Mermaid Live Editor rollback failed to restart the previous release"
    return 1
  fi
  if ! mermaid_live_editor_wait_for_site; then
    msg_error "Mermaid Live Editor rollback restarted but failed the HTTP health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$MERMAID_LIVE_EDITOR_BASE_DIR" || ! -e "$MERMAID_LIVE_EDITOR_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${MERMAID_LIVE_EDITOR_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${MERMAID_LIVE_EDITOR_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    msg_error "Required ${MERMAID_LIVE_EDITOR_ENV_FILE} is missing or empty; refusing to update."
    exit 1
  fi

  local ref="${MERMAID_LIVE_EDITOR_REF:-master}" target_version="" installed_version=""
  local commit_json="" previous_target="" release_dir="" build_tmp=""
  if [[ -s "$MERMAID_LIVE_EDITOR_VERSION_FILE" ]]; then
    installed_version="$(cat "$MERMAID_LIVE_EDITOR_VERSION_FILE")"
  fi

  msg_info "Checking upstream Mermaid Live Editor commit (${ref})"
  if [[ -n "${MERMAID_LIVE_EDITOR_VERSION:-}" && "${MERMAID_LIVE_EDITOR_VERSION}" != "latest" ]]; then
    target_version="${MERMAID_LIVE_EDITOR_VERSION}"
  else
    commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/mermaid-js/mermaid-live-editor/commits/${ref}")" || {
      msg_error "Failed to query upstream Mermaid Live Editor commit on ${ref}"
      exit 1
    }
    target_version="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  fi
  if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target version: ${target_version}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${MERMAID_LIVE_EDITOR_CURRENT_LINK}/site/index.html" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v pnpm >/dev/null 2>&1; then
    NODE_VERSION="26" NODE_MODULE="pnpm" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${target_version})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/mermaid-js/mermaid-live-editor/archive/${target_version}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} source archive (${target_version})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    unset MERMAID_DOMAIN MERMAID_DOCS_URL MERMAID_ANALYTICS_URL MERMAID_RENDERER_URL \
      MERMAID_KROKI_RENDERER_URL MERMAID_IS_ENABLED_MERMAID_CHART_LINKS \
      MERMAID_PRIVACY_POLICY_URL MERMAID_HIDE_PRIVACY_POLICY
    export MERMAID_BASE_PATH=""
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    cd "${build_tmp}/src"
    $STD pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
    $STD pnpm build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${target_version}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/docs/index.html" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build output missing docs/index.html; live service was not touched"
    exit 1
  fi

  release_dir="${MERMAID_LIVE_EDITOR_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/site"
  cp -a "${build_tmp}/src/docs/." "${release_dir}.staging/site/"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$MERMAID_LIVE_EDITOR_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$MERMAID_LIVE_EDITOR_CURRENT_LINK"
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Restarting Service"
  if ! systemctl restart mermaid-live-editor; then
    msg_error "Service restart failed on updated release; rolling back"
    mermaid_live_editor_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if mermaid_live_editor_wait_for_site; then
    printf '%s\n' "$target_version" >"$MERMAID_LIVE_EDITOR_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$MERMAID_LIVE_EDITOR_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the HTTP probe on the updated release; rolling back"
  mermaid_live_editor_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL (plain HTTP):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:$(mermaid_live_editor_config_port)${CL}"
