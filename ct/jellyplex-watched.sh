#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/luigi311/JellyPlex-Watched

APP="JellyPlex-Watched"
var_tags="${var_tags:-media;sync;plex;jellyfin;emby}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="jellyplex-watched"
var_install="${NSAPP}-install"
color
catch_errors

JELLYPLEX_WATCHED_DEFAULT_VERSION="9.1.0"
JELLYPLEX_WATCHED_ROOT="/opt/jellyplex-watched"
JELLYPLEX_WATCHED_STATE_DIR="${JELLYPLEX_WATCHED_ROOT}/var/jellyplex-watched"
JELLYPLEX_WATCHED_CONFIG_FILE="${JELLYPLEX_WATCHED_STATE_DIR}/config.yaml"
JELLYPLEX_WATCHED_GITHUB_REPO="luigi311/JellyPlex-Watched"

jellyplex_watched_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

jellyplex_watched_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! jellyplex_watched_version_valid "$requested"; then
      msg_error "Invalid JELLYPLEX_WATCHED_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${JELLYPLEX_WATCHED_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && jellyplex_watched_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$JELLYPLEX_WATCHED_DEFAULT_VERSION"
  fi
}

jellyplex_watched_wait_for_running() {
  local deadline pid
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if systemctl is-active --quiet jellyplex-watched; then
      pid="$(systemctl show -p MainPID --value jellyplex-watched 2>/dev/null || true)"
      if [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 0 )) && [[ -r "/proc/${pid}/cmdline" ]] \
        && tr '\0' ' ' <"/proc/${pid}/cmdline" | grep -aq "app/main.py" \
        && [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]]; then
        sleep 3
        if systemctl is-active --quiet jellyplex-watched; then
          return 0
        fi
      fi
    fi
    sleep 2
  done
  journalctl -u jellyplex-watched -n 40 --no-pager >&2 || true
  return 1
}

jellyplex_watched_stage_release() {
  local version="$1"
  local app_next="${JELLYPLEX_WATCHED_ROOT}/app.next"
  local venv_next="${JELLYPLEX_WATCHED_ROOT}/.venv.next"
  local tmp_tar tmp_extract
  tmp_tar="$(mktemp /tmp/jellyplex-watched.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/jellyplex-watched-src.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${JELLYPLEX_WATCHED_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${JELLYPLEX_WATCHED_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
      rm -rf "$tmp_tar" "$tmp_extract"
      return 1
    fi
  fi

  if ! tar -xzf "$tmp_tar" -C "$tmp_extract" --strip-components=1; then
    rm -rf "$tmp_tar" "$tmp_extract"
    return 1
  fi
  rm -f "$tmp_tar"

  rm -rf "$app_next" "$venv_next"
  mkdir -p "$app_next"
  cp -a "${tmp_extract}/." "${app_next}/"
  rm -rf "$tmp_extract"

  if [[ ! -f "${app_next}/main.py" && ! -f "${app_next}/app/main.py" ]]; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi

  if [[ -f "${app_next}/uv.lock" ]]; then
    if ! (cd "$app_next" && UV_PROJECT_ENVIRONMENT="$venv_next" uv sync --locked --no-dev --python 3.13 >/dev/null 2>&1); then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
  else
    if ! uv venv --python 3.13 "$venv_next" >/dev/null 2>&1; then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
    if ! uv pip install --python "${venv_next}/bin/python" "$app_next" >/dev/null 2>&1; then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
  fi
  return 0
}

jellyplex_watched_rollback_and_probe() {
  local app_dir="${JELLYPLEX_WATCHED_ROOT}/app"
  local app_prev="${JELLYPLEX_WATCHED_ROOT}/app.previous"
  local venv_dir="${JELLYPLEX_WATCHED_ROOT}/.venv"
  local venv_prev="${JELLYPLEX_WATCHED_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup release directories missing; rollback failed; check journalctl -u jellyplex-watched"
    return 1
  fi

  systemctl stop jellyplex-watched 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart jellyplex-watched; then
    msg_error "Rollback failed to restart jellyplex-watched"
    return 1
  fi
  if ! jellyplex_watched_wait_for_running; then
    msg_error "Rolled back ${APP}, but it did not pass the process probe"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back to the previous ${APP} version"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/jellyplex-watched ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.13" setup_uv
  fi

  local version=""
  version="$(jellyplex_watched_resolve_version "${JELLYPLEX_WATCHED_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${JELLYPLEX_WATCHED_ROOT}/version.txt" ]]; then
    current_version="$(cat "${JELLYPLEX_WATCHED_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${JELLYPLEX_WATCHED_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! jellyplex_watched_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${JELLYPLEX_WATCHED_ROOT}/app"
  local app_next="${JELLYPLEX_WATCHED_ROOT}/app.next"
  local app_prev="${JELLYPLEX_WATCHED_ROOT}/app.previous"
  local venv_dir="${JELLYPLEX_WATCHED_ROOT}/.venv"
  local venv_next="${JELLYPLEX_WATCHED_ROOT}/.venv.next"
  local venv_prev="${JELLYPLEX_WATCHED_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop jellyplex-watched 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$app_next" "$app_dir"
  mv "$venv_next" "$venv_dir"

  msg_info "Restarting ${APP}"
  if ! systemctl restart jellyplex-watched; then
    msg_error "Service restart failed after swap, rolling back"
    jellyplex_watched_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} process health"
  if ! jellyplex_watched_wait_for_running; then
    msg_error "Updated ${APP} did not pass the process probe; rolling back"
    jellyplex_watched_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${JELLYPLEX_WATCHED_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated successfully!"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} ${APP} binds no listening socket (check status with: systemctl status jellyplex-watched).${CL}"
  echo -e "${INFO}${YW} Configure media servers in /opt/jellyplex-watched/var/jellyplex-watched/config.yaml${CL}"
fi
