#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/7ritn/VaulTLS

APP="VaulTLS"
var_tags="${var_tags:-pki;tls;certificates;security}"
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
NSAPP="vaultls"
var_install="${NSAPP}-install"
export var_vaultls_host="${var_vaultls_host:-127.0.0.1}"
export var_vaultls_port="${var_vaultls_port:-18063}"

_vtls_service_identity() {
  local unit="/etc/systemd/system/vaultls.service" user="" group=""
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
  id -u "$user" >/dev/null 2>&1 || return 1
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

  local app_root="/opt/vaultls"
  local env_file="/opt/vaultls/vaultls.env"
  local version_file="/opt/vaultls/VERSION"

  if [[ ! -d "$app_root" || ! -x "${app_root}/bin/vaultls-backend" ]]; then
    msg_error "No ${APP} installation found!"
    exit 1
  fi

  _vtls_env_value() {
    local key="$1"
    [[ -f "$env_file" ]] || return 1
    awk -F= -v k="$key" '
      $1 == k {
        val = substr($0, index($0, "=") + 1)
        gsub(/\r$/, "", val)
        found = 1
      }
      END {
        if (!found) exit 1
        print val
      }
    ' "$env_file"
  }

  _vtls_wait_health() {
    local host="$1"
    local port="$2"
    local probe_host probe_url body attempt
    case "$host" in
      0.0.0.0 | "")
        probe_host="127.0.0.1"
        ;;
      :: | "[::]")
        probe_host="[::1]"
        ;;
      \[*\])
        probe_host="$host"
        ;;
      *:*)
        probe_host="[${host}]"
        ;;
      *)
        probe_host="$host"
        ;;
    esac
    probe_url="http://${probe_host}:${port}/api/server/version"
    for ((attempt = 1; attempt <= 45; attempt++)); do
      body="$(curl -fsS --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
      if [[ -n "${body//[[:space:]]/}" ]]; then
        return 0
      fi
      sleep 1
    done
    return 1
  }

  local bind_host bind_port current_ver latest_ver
  bind_host="$(_vtls_env_value "VAULTLS_HOST" || true)"
  [[ -n "$bind_host" ]] || bind_host="127.0.0.1"
  bind_port="$(_vtls_env_value "VAULTLS_PORT" || true)"
  [[ -n "$bind_port" ]] || bind_port="18063"
  current_ver=""
  if [[ -f "$version_file" ]]; then
    current_ver="$(tr -d '[:space:]' <"$version_file")"
  elif [[ -f ~/.vaultls_version ]]; then
    current_ver="$(tr -d '[:space:]' <~/.vaultls_version)"
  fi

  msg_info "Checking latest ${APP} release"
  latest_ver="$(
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 15 \
      "https://api.github.com/repos/7ritn/VaulTLS/releases/latest" |
      jq -r '.tag_name // empty'
  )"
  if [[ -z "$latest_ver" ]]; then
    msg_error "Failed to query latest 7ritn/VaulTLS release"
    exit 1
  fi
  latest_ver="${latest_ver#v}"

  if [[ "$current_ver" == "$latest_ver" ]]; then
    msg_ok "${APP} is already at version ${latest_ver}"
    exit 0
  fi

  NODE_VERSION="24" setup_nodejs
  RUST_PROFILE="minimal" RUST_TOOLCHAIN="stable" setup_rust

  local stage_root src_stage build_stage backup_dir service_identity
  stage_root="$(mktemp -d /tmp/vaultls-update.XXXXXX)"
  src_stage="${stage_root}/src"
  build_stage="${stage_root}/build"
  mkdir -p "$src_stage" "${build_stage}/frontend"
  # shellcheck disable=SC2064
  trap "rm -rf '$stage_root'" EXIT

  msg_info "Downloading ${APP} v${latest_ver}"
  curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
    "https://github.com/7ritn/VaulTLS/archive/refs/tags/v${latest_ver}.tar.gz" \
    -o "${stage_root}/vaultls.tar.gz" || {
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
      "https://github.com/7ritn/VaulTLS/archive/refs/tags/${latest_ver}.tar.gz" \
      -o "${stage_root}/vaultls.tar.gz"
  }
  tar -xzf "${stage_root}/vaultls.tar.gz" -C "$src_stage" --strip-components=1
  msg_ok "Downloaded ${APP} v${latest_ver}"

  msg_info "Building ${APP} v${latest_ver} frontend and Rust backend"
  if [[ -f "${src_stage}/assets/logo.png" ]]; then
    mkdir -p "${src_stage}/frontend/public"
    cp -f "${src_stage}/assets/logo.png" "${src_stage}/frontend/public/logo.png"
  fi
  if [[ -f "${src_stage}/frontend/src/views/LoginView.vue" ]]; then
    python3 - "${src_stage}/frontend/src/views/LoginView.vue" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("/app/assets/logo.png", "/logo.png"), encoding="utf-8")
PYEOF
  fi

  (
    cd "${src_stage}/frontend"
    export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
    npm ci --no-audit --no-fund
    npm run build
  )
  cp -a "${src_stage}/frontend/dist/." "${build_stage}/frontend/"

  (
    cd "${src_stage}/backend"
    export PATH="/root/.cargo/bin:${PATH}"
    cargo build --release --locked
  )
  install -m 0755 "${src_stage}/backend/target/release/backend" "${build_stage}/vaultls-backend"
  msg_ok "Built ${APP} v${latest_ver}"

  if ! service_identity="$(_vtls_service_identity)"; then
    msg_error "Unable to resolve ${APP} service user/group; refusing update"
    exit 1
  fi
  backup_dir="$(mktemp -d /opt/vaultls/.backup.XXXXXX)" || {
    msg_error "Failed to create ${APP} backup directory"
    exit 1
  }

  _vtls_rollback_update() {
    local rollback_rc=0
    systemctl stop vaultls || true
    if [[ -f "${backup_dir}/vaultls-backend" ]]; then
      install -m 0755 "${backup_dir}/vaultls-backend" "${app_root}/bin/vaultls-backend" || rollback_rc=1
    fi
    if [[ -d "${backup_dir}/frontend" ]]; then
      rm -rf "${app_root:?}/frontend" || rollback_rc=1
      cp -a "${backup_dir}/frontend" "${app_root}/frontend" || rollback_rc=1
    fi
    if [[ -f "${backup_dir}/VERSION" ]]; then
      cp -a "${backup_dir}/VERSION" "$version_file" || rollback_rc=1
    fi
    if ((rollback_rc == 0)); then
      chown -R "$service_identity" "${app_root}/bin" "${app_root}/frontend" || rollback_rc=1
    fi
    if ((rollback_rc != 0)); then
      msg_error "Failed to restore the previous ${APP} build; backup retained at ${backup_dir}"
      return 1
    fi
    systemctl restart vaultls || {
      msg_error "Rollback restart failed; backup retained at ${backup_dir}"
      return 1
    }
    _vtls_wait_health "$bind_host" "$bind_port" || {
      msg_error "Rollback build failed health check; backup retained at ${backup_dir}"
      return 1
    }
    return 0
  }

  msg_info "Stopping ${APP} service and backing up previous build"
  if ! systemctl stop vaultls; then
    rm -rf "$backup_dir"
    msg_error "Failed to stop ${APP} service; running installation untouched"
    exit 1
  fi

  local backup_failed=0
  if [[ -f "$version_file" ]]; then
    cp -a "$version_file" "${backup_dir}/VERSION" || backup_failed=1
  fi
  if ((backup_failed == 0)); then
    cp -a "${app_root}/bin/vaultls-backend" "${backup_dir}/vaultls-backend" || backup_failed=1
  fi
  if ((backup_failed == 0)); then
    cp -a "${app_root}/frontend" "${backup_dir}/frontend" || backup_failed=1
  fi
  if ((backup_failed != 0)); then
    rm -rf "$backup_dir"
    systemctl restart vaultls || true
    msg_error "Failed to back up the previous ${APP} build; running installation untouched"
    exit 1
  fi

  local activation_failed=0
  install -m 0755 "${build_stage}/vaultls-backend" "${app_root}/bin/vaultls-backend" || activation_failed=1
  if ((activation_failed == 0)); then
    rm -rf "${app_root:?}/frontend" || activation_failed=1
  fi
  if ((activation_failed == 0)); then
    mv "${build_stage}/frontend" "${app_root}/frontend" || activation_failed=1
  fi
  if ((activation_failed == 0)); then
    chown -R "$service_identity" "${app_root}/bin" "${app_root}/frontend" || activation_failed=1
  fi

  if ((activation_failed == 0)); then
    msg_ok "Swapped ${APP} build"
    msg_info "Restarting ${APP} service"
    if ! systemctl restart vaultls; then
      msg_error "Failed to restart ${APP}; rolling back"
      activation_failed=1
    elif ! _vtls_wait_health "$bind_host" "$bind_port"; then
      msg_error "${APP} v${latest_ver} failed health check; rolling back"
      activation_failed=1
    fi
  else
    msg_error "Activating ${APP} v${latest_ver} failed; rolling back"
  fi

  if ((activation_failed != 0)); then
    if ! _vtls_rollback_update; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi

  printf '%s\n' "$latest_ver" >"$version_file"
  printf '%s\n' "$latest_ver" >~/.vaultls_version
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
echo -e "${INFO}${YW} Service bind address: ${BL}${var_vaultls_host}:${var_vaultls_port}${CL}"
echo -e "${INFO}${YW} Credentials saved to /root/vaultls-credentials.txt inside the container.${CL}"
