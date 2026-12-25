#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MacRimi/ProxMenux

APP="ProxMenux"
var_tags="${var_tags:-proxmox;monitoring;system;dashboard}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# Pin installer slug to the app's canonical slug and pass optional overrides.
NSAPP="proxmenux"
var_install="${NSAPP}-install"
export var_proxmenux_host="${var_proxmenux_host:-127.0.0.1}"
export var_proxmenux_port="${var_proxmenux_port:-18111}"

_pmx_service_identity() {
  local requested_root="$1" unit="/etc/systemd/system/proxmenux.service" user="" group=""
  if [[ -r "$unit" ]]; then
    user="$(sed -n 's/^User=//p' "$unit" | tail -n 1)"
    group="$(sed -n 's/^Group=//p' "$unit" | tail -n 1)"
  fi
  user="${user:-root}"
  group="${group:-$user}"
  if [[ "$user" == "root" ]]; then
    printf 'root:root\n'
    return 0
  fi
  if [[ ! "$user" =~ ^[a-z_][a-z0-9_-]*$ || ! "$group" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    return 1
  fi
  if ! id -u "$user" >/dev/null 2>&1; then
    if ! getent group "$group" >/dev/null 2>&1; then
      groupadd --system "$group" 2>/dev/null || return 1
    fi
    useradd --system --gid "$group" --home-dir "$requested_root" --shell /usr/sbin/nologin --no-create-home "$user" 2>/dev/null || return 1
  fi
  if ! getent group "$group" >/dev/null 2>&1; then
    group="$user"
  fi
  getent group "$group" >/dev/null 2>&1 || return 1
  printf '%s:%s\n' "$user" "$group"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local app_root="/opt/proxmenux"
  local env_file="/opt/proxmenux/proxmenux.env"
  local version_file="/opt/proxmenux/VERSION"
  local health_marker="<title>ProxMenux Monitor</title>"

  if [[ ! -d "$app_root" || -L /usr/local/bin/proxmenux || ! -f /usr/local/bin/proxmenux || ! -d "${app_root}/monitor-app" || ! -d "${app_root}/proxmenux-app" || ! -d "${app_root}/venv" ]]; then
    msg_error "No native ${APP} installation found; legacy tap containers require recreation"
    exit 1
  fi

  _pmx_env_value() {
    local key="$1"
    [[ -f "$env_file" ]] || return 1
    awk -F= -v k="$key" '
      $1 == k {
        val = substr($0, index($0, "=") + 1)
        gsub(/\r$/, "", val)
        print val
        found = 1
        exit
      }
      END { if (!found) exit 1 }
    ' "$env_file"
  }

  _pmx_wait_health() {
    local host="$1"
    local port="$2"
    local probe_host probe_url body attempt
    case "$host" in
      0.0.0.0 | :: | "[::]" | "")
        probe_host="127.0.0.1"
        ;;
      *:*)
        if [[ "$host" == \[*\] ]]; then
          probe_host="$host"
        else
          probe_host="[${host}]"
        fi
        ;;
      *)
        probe_host="$host"
        ;;
    esac
    case "$probe_host" in
      127.0.0.1)
        probe_url="http://127.0.0.1:${port}/"
        ;;
      *)
        probe_url="${probe_host}:${port}/"
        ;;
    esac
    for ((attempt = 1; attempt <= 45; attempt++)); do
      body="$(curl -fsS --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
      if [[ "$body" == *"$health_marker"* ]]; then
        return 0
      fi
      sleep 1
    done
    return 1
  }

  local monitor_host monitor_port current_ver latest_ver
  monitor_host="$(_pmx_env_value "PROXMENUX_MONITOR_HOST" || printf '127.0.0.1\n')"
  monitor_port="$(_pmx_env_value "PROXMENUX_MONITOR_PORT" || printf '18111\n')"
  current_ver=""
  if [[ -f "$version_file" ]]; then
    current_ver="$(tr -d '[:space:]' <"$version_file")"
  elif [[ -f ~/.proxmenux_version ]]; then
    current_ver="$(tr -d '[:space:]' <~/.proxmenux_version)"
  fi

  msg_info "Checking latest ${APP} release"
  latest_ver="$(
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 15 \
      "https://api.github.com/repos/MacRimi/ProxMenux/releases/latest" |
      jq -r '.tag_name // empty'
  )"
  if [[ -z "$latest_ver" ]]; then
    msg_error "Failed to query latest MacRimi/ProxMenux release"
    exit 1
  fi
  latest_ver="${latest_ver#v}"

  if [[ "$current_ver" == "$latest_ver" && -f "${app_root}/monitor-app/usr/bin/flask_server.py" ]]; then
    msg_ok "${APP} is already at version ${latest_ver}"
    exit 0
  fi

  NODE_VERSION="22" setup_nodejs
  PYTHON_VERSION="3.13" setup_uv

  local stage_root src_stage build_stage backup_dir service_identity dir_name
  stage_root="$(mktemp -d /tmp/proxmenux-update.XXXXXX)"
  src_stage="${stage_root}/src"
  build_stage="${stage_root}/build"
  mkdir -p "$src_stage" "$build_stage"
  # shellcheck disable=SC2064
  trap "rm -rf '$stage_root'" EXIT

  msg_info "Downloading ${APP} v${latest_ver}"
  local tarball_url="https://github.com/MacRimi/ProxMenux/archive/refs/tags/v${latest_ver}.tar.gz"
  curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
    "$tarball_url" -o "${stage_root}/proxmenux.tar.gz" || {
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
      "https://github.com/MacRimi/ProxMenux/archive/refs/tags/${latest_ver}.tar.gz" \
      -o "${stage_root}/proxmenux.tar.gz"
  }
  tar -xzf "${stage_root}/proxmenux.tar.gz" -C "$src_stage" --strip-components=1
  msg_ok "Downloaded ${APP} v${latest_ver}"

  msg_info "Staging ${APP} v${latest_ver} build"
  python3 - "${src_stage}" "$monitor_port" <<'PYEOF'
import pathlib, sys
src = pathlib.Path(sys.argv[1])
port = sys.argv[2]

api_cfg = src / "AppImage" / "lib" / "api-config.ts"
if api_cfg.is_file():
    t = api_cfg.read_text(encoding="utf-8")
    old = 'export const API_PORT = process.env.NEXT_PUBLIC_API_PORT || "8008"'
    new = f'export const API_PORT = process.env.NEXT_PUBLIC_API_PORT || (typeof window !== "undefined" ? window.location.port || "{port}" : "{port}")'
    api_cfg.write_text(t.replace(old, new) if old in t else t.replace('"8008"', f'"{port}"'), encoding="utf-8")

sec = src / "AppImage" / "components" / "security.tsx"
if sec.is_file():
    t = sec.read_text(encoding="utf-8")
    sec.write_text(t.replace('const port = window.location.port || "8008"', f'const port = window.location.port || "{port}"'), encoding="utf-8")

flask_srv = src / "AppImage" / "scripts" / "flask_server.py"
if flask_srv.is_file():
    t = flask_srv.read_text(encoding="utf-8")
    t = t.replace(
        "('::', 8008)",
        f"(os.environ.get('PROXMENUX_MONITOR_HOST', '127.0.0.1'), int(os.environ.get('PROXMENUX_MONITOR_PORT', '{port}')))",
    )
    t = t.replace(
        "host='::', port=8008",
        f"host=os.environ.get('PROXMENUX_MONITOR_HOST', '127.0.0.1'), port=int(os.environ.get('PROXMENUX_MONITOR_PORT', '{port}'))",
    )
    flask_srv.write_text(t, encoding="utf-8")
PYEOF

  local new_app="${build_stage}/proxmenux-app"
  local new_mon="${build_stage}/monitor-app"
  local new_venv="${build_stage}/venv"
  mkdir -p "$new_app" "${new_mon}/usr/bin" "${new_mon}/config" "${new_mon}/web"

  local item
  for item in menu install_proxmenux.sh version.txt beta_version.txt scripts lang json oci; do
    if [[ -e "${src_stage}/${item}" ]]; then
      cp -a "${src_stage}/${item}" "${new_app}/"
    fi
  done

  python3 - "${new_app}" "${app_root}/proxmenux-app" <<'PYEOF'
import pathlib, sys
stage_app = pathlib.Path(sys.argv[1])
target_app = sys.argv[2]
for path in stage_app.rglob("*"):
    if not path.is_file():
        continue
    try:
        data = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        continue
    if "/usr/local/share/proxmenux" in data:
        path.write_text(data.replace("/usr/local/share/proxmenux", target_app), encoding="utf-8")
PYEOF
  chmod +x "${new_app}/menu" "${new_app}/install_proxmenux.sh" 2>/dev/null || true

  if [[ -d "${src_stage}/AppImage/scripts" ]]; then
    cp -a "${src_stage}/AppImage/scripts/." "${new_mon}/usr/bin/"
    rm -rf "${new_mon}/usr/bin/tests" \
      "${new_mon}/usr/bin/AppRun" \
      "${new_mon}/usr/bin/build_appimage.sh" \
      "${new_mon}/usr/bin/appimage_arch.sh" \
      "${new_mon}/usr/bin/test_all_notifications.sh" \
      "${new_mon}/usr/bin/test_real_events.sh" \
      "${new_mon}/usr/bin/test_disk_observation.py"
  fi
  if [[ -d "${src_stage}/AppImage/config" ]]; then
    cp -a "${src_stage}/AppImage/config/." "${new_mon}/config/"
  fi
  if [[ -d "${src_stage}/AppImage/public" ]]; then
    cp -a "${src_stage}/AppImage/public/." "${new_mon}/web/"
  fi
  if [[ -f "${src_stage}/AppImage/package.json" ]]; then
    cp -a "${src_stage}/AppImage/package.json" "${new_mon}/web/"
  fi

  (
    cd "${src_stage}/AppImage"
    export NEXT_TELEMETRY_DISABLED=1
    export NEXT_PUBLIC_API_PORT="${monitor_port}"
    export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
    npm ci --no-audit --no-fund --legacy-peer-deps
    npm run export
  )
  cp -a "${src_stage}/AppImage/out/." "${new_mon}/web/"

  uv venv --python 3.13 "$new_venv"
  uv pip install --python "${new_venv}/bin/python" \
    apprise beautifulsoup4 cryptography defusedxml Flask flask-cors \
    flask-sock gevent gevent-websocket Markdown pillow psutil PyJWT \
    PyOTP PyYAML requests segno

  local site_dir
  site_dir="$(find "${new_venv}/lib" -maxdepth 3 -type d -name site-packages | head -n1)"
  cat >"${site_dir}/cgi.py" <<'PYEOF'
from html import escape


def parse_header(line):
    parts = [part.strip() for part in str(line).split(";")]
    key = parts[0].lower() if parts else ""
    params = {}
    for item in parts[1:]:
        if "=" in item:
            name, value = item.split("=", 1)
            params[name.strip().lower()] = value.strip().strip('"')
    return key, params
PYEOF
  cat >"${site_dir}/sitecustomize.py" <<PYEOF
import builtins
import os

builtins.PROXMENUX_BASE = os.environ.get("PROXMENUX_HOME", "${app_root}/proxmenux-app")
PYEOF
  msg_ok "Staged ${APP} v${latest_ver} build"

  if ! service_identity="$(_pmx_service_identity "$app_root")"; then
    msg_error "Unable to resolve ${APP} service user/group; refusing update"
    exit 1
  fi
  backup_dir="$(mktemp -d /opt/proxmenux/.backup.XXXXXX)" || {
    msg_error "Failed to create ${APP} backup directory"
    exit 1
  }
  if [[ -f "$version_file" ]]; then
    if ! cp -a "$version_file" "${backup_dir}/VERSION"; then
      rm -rf "$backup_dir"
      msg_error "Failed to back up ${APP} version marker; running installation untouched"
      exit 1
    fi
  else
    : >"${backup_dir}/VERSION.absent"
  fi
  if [[ -f "${HOME:-/root}/.proxmenux_version" ]]; then
    if ! cp -a "${HOME:-/root}/.proxmenux_version" "${backup_dir}/proxy_version"; then
      rm -rf "$backup_dir"
      msg_error "Failed to back up ${APP} proxy version marker; running installation untouched"
      exit 1
    fi
  else
    : >"${backup_dir}/proxy_version.absent"
  fi

  declare -A pmx_dir_state=()
  for dir_name in proxmenux-app monitor-app venv; do
    pmx_dir_state[$dir_name]="none"
  done

  _pmx_rollback_update() {
    local rollback_rc=0
    systemctl stop proxmenux || true
    for dir_name in proxmenux-app monitor-app venv; do
      case "${pmx_dir_state[$dir_name]:-none}" in
      old_backed)
        rm -rf "${app_root:?}/${dir_name:?}" || rollback_rc=1
        mv "${backup_dir}/${dir_name}" "${app_root}/${dir_name}" || rollback_rc=1
        ;;
      new_placed)
        rm -rf "${app_root:?}/${dir_name:?}" || rollback_rc=1
        if [[ -e "${backup_dir}/${dir_name}" ]]; then
          mv "${backup_dir}/${dir_name}" "${app_root}/${dir_name}" || rollback_rc=1
        fi
        ;;
      *) ;;
      esac
    done
    if [[ -f "${backup_dir}/VERSION" ]]; then
      cp -a "${backup_dir}/VERSION" "$version_file" || rollback_rc=1
    elif [[ -f "${backup_dir}/VERSION.absent" ]]; then
      rm -f "$version_file" || rollback_rc=1
    fi
    if [[ -f "${backup_dir}/proxy_version" ]]; then
      cp -a "${backup_dir}/proxy_version" "${HOME:-/root}/.proxmenux_version" || rollback_rc=1
    elif [[ -f "${backup_dir}/proxy_version.absent" ]]; then
      rm -f "${HOME:-/root}/.proxmenux_version" || rollback_rc=1
    fi
    if ((rollback_rc == 0)); then
      chown -R "$service_identity" "$app_root" || rollback_rc=1
    fi
    if ((rollback_rc != 0)); then
      msg_error "Failed to restore the previous ${APP} installation; backup retained at ${backup_dir}"
      return 1
    fi
    systemctl restart proxmenux || true
    _pmx_wait_health "$monitor_host" "$monitor_port" || true
    return 0
  }

  msg_info "Stopping ${APP} service and backing up previous installation"
  if ! systemctl stop proxmenux; then
    rm -rf "$backup_dir"
    msg_error "Failed to stop ${APP} service; running installation untouched"
    exit 1
  fi

  local pmx_swap_failed=0
  for dir_name in proxmenux-app monitor-app venv; do
    if [[ -e "${app_root}/${dir_name}" ]]; then
      if ! mv "${app_root}/${dir_name}" "${backup_dir}/${dir_name}"; then
        pmx_swap_failed=1
        break
      fi
      pmx_dir_state[$dir_name]="old_backed"
    fi
    if ! mv "${build_stage}/${dir_name}" "${app_root}/${dir_name}"; then
      pmx_swap_failed=1
      break
    fi
    pmx_dir_state[$dir_name]="new_placed"
  done
  if ((pmx_swap_failed == 0)); then
    if ! chown -R "$service_identity" "${app_root}/proxmenux-app" "${app_root}/monitor-app" "${app_root}/venv"; then
      pmx_swap_failed=1
    fi
  fi

  local pmx_activation_failed=$pmx_swap_failed
  if ((pmx_activation_failed == 0)); then
    msg_ok "Swapped ${APP} installation"
    msg_info "Restarting ${APP} service"
    if ! systemctl restart proxmenux; then
      msg_error "Failed to restart ${APP}; rolling back"
      pmx_activation_failed=1
    elif ! _pmx_wait_health "$monitor_host" "$monitor_port"; then
      msg_error "${APP} v${latest_ver} failed health check; rolling back"
      pmx_activation_failed=1
    fi
  else
    msg_error "Swapping ${APP} files or ownership failed; rolling back"
  fi

  if ((pmx_activation_failed != 0)); then
    if ! _pmx_rollback_update; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi

  printf '%s\n' "$latest_ver" >"$version_file"
  printf '%s\n' "$latest_ver" >~/.proxmenux_version
  chmod 0644 "$version_file"
  rm -rf "$backup_dir"
  msg_ok "Updated ${APP} to v${latest_ver}"
  exit 0
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Monitor bind address: ${BL}${var_proxmenux_host}:${var_proxmenux_port}${CL}"
echo -e "${INFO}${YW} Credentials saved to /root/proxmenux-credentials.txt inside the container.${CL}"
