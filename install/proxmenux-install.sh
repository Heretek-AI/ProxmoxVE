#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MacRimi/ProxMenux

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ProxMenux settings. All values can be preset for unattended installs.
#   PROXMENUX_HOST   Monitor bind IP/host (default: 127.0.0.1)
#   PROXMENUX_PORT   Monitor bind port (default: 18111)
PROXMENUX_HOST="${PROXMENUX_HOST:-${var_proxmenux_host:-127.0.0.1}}"
PROXMENUX_PORT="${PROXMENUX_PORT:-${var_proxmenux_port:-18111}}"
PROXMENUX_USER="${PROXMENUX_USER:-proxmenux}"
readonly PROXMENUX_DIR="/opt/proxmenux"
readonly PROXMENUX_APP_DIR="/opt/proxmenux/proxmenux-app"
readonly PROXMENUX_MONITOR_DIR="/opt/proxmenux/monitor-app"
readonly PROXMENUX_VENV="/opt/proxmenux/venv"
readonly PROXMENUX_STATE_DIR="/opt/proxmenux/var/proxmenux"
readonly PROXMENUX_ENV_FILE="/opt/proxmenux/proxmenux.env"
readonly PROXMENUX_CREDS_FILE="/root/proxmenux-credentials.txt"
readonly PROXMENUX_BIN="/usr/local/bin/proxmenux"
readonly PROXMENUX_SERVICE="/etc/systemd/system/proxmenux.service"
readonly PROXMENUX_VERSION_FILE="/opt/proxmenux/VERSION"
readonly PROXMENUX_HEALTH_MARKER="<title>ProxMenux Monitor</title>"

proxmenux_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  [[ ! "$host" =~ [[:space:]\'\"\\] ]] || return 1
}

proxmenux_port_valid() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  ((port >= 1 && port <= 65535))
}

proxmenux_env_value() {
  local key="$1"
  local file="${2:-$PROXMENUX_ENV_FILE}"
  [[ -f "$file" ]] || return 1
  awk -F= -v k="$key" '
    $1 == k {
      val = substr($0, index($0, "=") + 1)
      gsub(/\r$/, "", val)
      print val
      found = 1
      exit
    }
    END { if (!found) exit 1 }
  ' "$file"
}

proxmenux_config_host() {
  local file="${1:-$PROXMENUX_ENV_FILE}"
  local val=""
  if val="$(proxmenux_env_value "PROXMENUX_MONITOR_HOST" "$file" 2>/dev/null)" && proxmenux_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '127.0.0.1\n'
  fi
}

proxmenux_config_port() {
  local file="${1:-$PROXMENUX_ENV_FILE}"
  local val=""
  if val="$(proxmenux_env_value "PROXMENUX_MONITOR_PORT" "$file" 2>/dev/null)" && proxmenux_port_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '18111\n'
  fi
}

proxmenux_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0 | :: | "[::]" | "")
      printf '127.0.0.1\n'
      ;;
    *:*)
      if [[ "$host" == \[*\] ]]; then
        printf '%s\n' "$host"
      else
        printf '[%s]\n' "$host"
      fi
      ;;
    *)
      printf '%s\n' "$host"
      ;;
  esac
}

proxmenux_health_once() {
  local host="${1:-127.0.0.1}"
  local port="${2:-18111}"
  local probe_host probe_url body=""
  probe_host="$(proxmenux_probe_host "$host")"
  case "$probe_host" in
    127.0.0.1)
      probe_url="http://127.0.0.1:${port}/"
      ;;
    *)
      probe_url="${probe_host}:${port}/"
      ;;
  esac
  body="$(curl -fsS --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null)" || return 1
  [[ "$body" == *"$PROXMENUX_HEALTH_MARKER"* ]]
}

proxmenux_wait_for_health() {
  local host="${1:-127.0.0.1}"
  local port="${2:-18111}"
  local attempts="${3:-45}"
  local i
  for ((i = 1; i <= attempts; i++)); do
    if proxmenux_health_once "$host" "$port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

proxmenux_write_env_file() {
  local env_file="$1"
  local host="$2"
  local port="$3"
  local setup_code="$4"
  local state_dir="$5"
  local home_dir="$6"
  local tmp_file
  tmp_file="$(mktemp "${env_file}.tmp.XXXXXX")"
  chmod 0600 "$tmp_file"
  cat >"$tmp_file" <<EOF
PROXMENUX_HOME=${home_dir}
PROXMENUX_VAR=${state_dir}
PROXMENUX_MONITOR_HOST=${host}
PROXMENUX_MONITOR_PORT=${port}
PROXMENUX_MONITOR_SETUP_CODE=${setup_code}
EOF
  chmod 0600 "$tmp_file"
  mv -f "$tmp_file" "$env_file"
}

proxmenux_patch_source() {
  local src_dir="$1"
  local monitor_port="$2"

  if [[ -f "${src_dir}/AppImage/lib/api-config.ts" ]]; then
    python3 - "${src_dir}/AppImage/lib/api-config.ts" "$monitor_port" <<'PYEOF'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
port = sys.argv[2]
text = path.read_text(encoding="utf-8")
old = 'export const API_PORT = process.env.NEXT_PUBLIC_API_PORT || "8008"'
new = f'export const API_PORT = process.env.NEXT_PUBLIC_API_PORT || (typeof window !== "undefined" ? window.location.port || "{port}" : "{port}")'
if old in text:
    text = text.replace(old, new)
else:
    text = text.replace('"8008"', f'"{port}"')
path.write_text(text, encoding="utf-8")
PYEOF
  fi

  if [[ -f "${src_dir}/AppImage/components/security.tsx" ]]; then
    python3 - "${src_dir}/AppImage/components/security.tsx" "$monitor_port" <<'PYEOF'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
port = sys.argv[2]
text = path.read_text(encoding="utf-8")
old = 'const port = window.location.port || "8008"'
new = f'const port = window.location.port || "{port}"'
text = text.replace(old, new)
path.write_text(text, encoding="utf-8")
PYEOF
  fi

  if [[ -f "${src_dir}/AppImage/scripts/flask_server.py" ]]; then
    python3 - "${src_dir}/AppImage/scripts/flask_server.py" "$monitor_port" <<'PYEOF'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
port = sys.argv[2]
text = path.read_text(encoding="utf-8")
text = text.replace(
    "('::', 8008)",
    f"(os.environ.get('PROXMENUX_MONITOR_HOST', '127.0.0.1'), int(os.environ.get('PROXMENUX_MONITOR_PORT', '{port}')))",
)
text = text.replace(
    "host='::', port=8008",
    f"host=os.environ.get('PROXMENUX_MONITOR_HOST', '127.0.0.1'), port=int(os.environ.get('PROXMENUX_MONITOR_PORT', '{port}'))",
)
path.write_text(text, encoding="utf-8")
PYEOF
  fi
}

proxmenux_stage_python_shims() {
  local venv_dir="$1"
  local app_dir="$2"
  local site_dir
  site_dir="$(find "${venv_dir}/lib" -maxdepth 3 -type d -name site-packages | head -n1)"
  [[ -n "$site_dir" ]] || {
    msg_error "Unable to locate site-packages inside ${venv_dir}"
    return 1
  }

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

builtins.PROXMENUX_BASE = os.environ.get("PROXMENUX_HOME", "${app_dir}")
PYEOF
}

proxmenux_build_and_stage() {
  local src_dir="$1"
  local app_dir="$2"
  local monitor_dir="$3"
  local venv_dir="$4"
  local monitor_port="$5"

  proxmenux_patch_source "$src_dir" "$monitor_port"

  rm -rf "$app_dir" "$monitor_dir"
  mkdir -p "$app_dir" "${monitor_dir}/usr/bin" "${monitor_dir}/config" "${monitor_dir}/web"

  local item
  for item in menu install_proxmenux.sh version.txt beta_version.txt scripts lang json oci; do
    if [[ -e "${src_dir}/${item}" ]]; then
      cp -a "${src_dir}/${item}" "${app_dir}/"
    fi
  done

  if [[ -d "${app_dir}" ]]; then
    python3 - "${app_dir}" <<'PYEOF'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
old = "/usr/local/share/proxmenux"
new = str(root)
for path in root.rglob("*"):
    if not path.is_file():
        continue
    try:
        data = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        continue
    if old in data:
        path.write_text(data.replace(old, new), encoding="utf-8")
PYEOF
  fi

  chmod +x "${app_dir}/menu" "${app_dir}/install_proxmenux.sh" 2>/dev/null || true

  if [[ -d "${src_dir}/AppImage/scripts" ]]; then
    cp -a "${src_dir}/AppImage/scripts/." "${monitor_dir}/usr/bin/"
    rm -rf "${monitor_dir}/usr/bin/tests" \
      "${monitor_dir}/usr/bin/AppRun" \
      "${monitor_dir}/usr/bin/build_appimage.sh" \
      "${monitor_dir}/usr/bin/appimage_arch.sh" \
      "${monitor_dir}/usr/bin/test_all_notifications.sh" \
      "${monitor_dir}/usr/bin/test_real_events.sh" \
      "${monitor_dir}/usr/bin/test_disk_observation.py"
  fi
  if [[ -d "${src_dir}/AppImage/config" ]]; then
    cp -a "${src_dir}/AppImage/config/." "${monitor_dir}/config/"
  fi
  if [[ -d "${src_dir}/AppImage/public" ]]; then
    cp -a "${src_dir}/AppImage/public/." "${monitor_dir}/web/"
  fi
  if [[ -f "${src_dir}/AppImage/package.json" ]]; then
    cp -a "${src_dir}/AppImage/package.json" "${monitor_dir}/web/"
  fi

  (
    cd "${src_dir}/AppImage"
    export NEXT_TELEMETRY_DISABLED=1
    export NEXT_PUBLIC_API_PORT="${monitor_port}"
    export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
    npm ci --ignore-scripts --no-audit --no-fund --legacy-peer-deps
    npm run export
  )
  if [[ -d "${src_dir}/AppImage/out" ]]; then
    cp -a "${src_dir}/AppImage/out/." "${monitor_dir}/web/"
  else
    msg_error "ProxMenux Next.js static export did not produce ${src_dir}/AppImage/out"
    return 1
  fi

  rm -rf "$venv_dir"
  uv venv --python 3.13 "$venv_dir"
  uv pip install --python "${venv_dir}/bin/python" \
    apprise \
    beautifulsoup4 \
    cryptography \
    defusedxml \
    Flask \
    flask-cors \
    flask-sock \
    gevent \
    gevent-websocket \
    Markdown \
    pillow \
    psutil \
    PyJWT \
    PyOTP \
    PyYAML \
    requests \
    segno

  proxmenux_stage_python_shims "$venv_dir" "$app_dir"
}

proxmenux_install_launcher() {
  cat >"$PROXMENUX_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

PROXMENUX_DIR="/opt/proxmenux"
PROXMENUX_ENV_FILE="/opt/proxmenux/proxmenux.env"
PROXMENUX_APP_DIR="/opt/proxmenux/proxmenux-app"
PROXMENUX_MONITOR_DIR="/opt/proxmenux/monitor-app"
PROXMENUX_VENV="/opt/proxmenux/venv"

if [[ -f "$PROXMENUX_ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$PROXMENUX_ENV_FILE"
  set +a
fi

export PROXMENUX_HOME="${PROXMENUX_HOME:-${PROXMENUX_APP_DIR}}"
export PROXMENUX_VAR="${PROXMENUX_VAR:-${PROXMENUX_DIR}/var/proxmenux}"
export PROXMENUX_MONITOR_HOST="${PROXMENUX_MONITOR_HOST:-127.0.0.1}"
export PROXMENUX_MONITOR_PORT="${PROXMENUX_MONITOR_PORT:-18111}"
export FLASK_ENV="production"
export FLASK_DEBUG="0"
export PYTHONUNBUFFERED="1"
export PATH="${PROXMENUX_VENV}/bin:${PATH}"

subcommand="${1:-menu}"
case "$subcommand" in
  monitor)
    shift || true
    mkdir -p "$PROXMENUX_VAR"
    cd "${PROXMENUX_MONITOR_DIR}/usr/bin"
    exec "${PROXMENUX_VENV}/bin/python" "${PROXMENUX_MONITOR_DIR}/usr/bin/flask_server.py" "$@"
    ;;
  menu)
    shift || true
    cd "${PROXMENUX_APP_DIR}"
    exec bash "${PROXMENUX_APP_DIR}/menu" "$@"
    ;;
  --version | -v | version)
    if [[ -f "${PROXMENUX_DIR}/VERSION" ]]; then
      cat "${PROXMENUX_DIR}/VERSION"
    elif [[ -f "${PROXMENUX_APP_DIR}/version.txt" ]]; then
      cat "${PROXMENUX_APP_DIR}/version.txt"
    else
      printf 'unknown\n'
    fi
    ;;
  *)
    cd "${PROXMENUX_APP_DIR}"
    exec bash "${PROXMENUX_APP_DIR}/menu" "$subcommand" "${@:2}"
    ;;
esac
EOF
  chmod 0755 "$PROXMENUX_BIN"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  if ! proxmenux_host_valid "$PROXMENUX_HOST"; then
    msg_error "Invalid PROXMENUX_HOST: '${PROXMENUX_HOST}'."
    exit 1
  fi
  if ! proxmenux_port_valid "$PROXMENUX_PORT"; then
    msg_error "Invalid PROXMENUX_PORT: '${PROXMENUX_PORT}' (expected 1..65535)."
    exit 1
  fi

  msg_info "Installing ProxMenux system dependencies"
  $STD apt-get install -y --no-install-recommends \
    borgbackup \
    ca-certificates \
    curl \
    dialog \
    git \
    ipmitool \
    jq \
    lm-sensors \
    nut-client \
    openssl \
    python3 \
    zlib1g
  msg_ok "Installed ProxMenux system dependencies"

  NODE_VERSION="22" setup_nodejs
  PYTHON_VERSION="3.13" setup_uv

  msg_info "Creating ProxMenux service user and directories"
  if ! id "$PROXMENUX_USER" >/dev/null 2>&1; then
    useradd -r -s /usr/sbin/nologin -d "$PROXMENUX_DIR" -M "$PROXMENUX_USER"
  fi
  mkdir -p "$PROXMENUX_DIR" "$PROXMENUX_STATE_DIR"
  chmod 0750 "$PROXMENUX_DIR"
  chmod 0700 "$PROXMENUX_STATE_DIR"
  msg_ok "Created ProxMenux directories"

  PROXMENUX_SRC_STAGE="$(mktemp -d /tmp/proxmenux-src.XXXXXX)"
  _proxmenux_cleanup() {
    rm -rf "${PROXMENUX_SRC_STAGE:-}"
  }
  trap _proxmenux_cleanup EXIT

  fetch_and_deploy_gh_release "proxmenux" "MacRimi/ProxMenux" "tarball" "latest" "$PROXMENUX_SRC_STAGE"

  msg_info "Building ProxMenux Monitor dashboard and Python runtime"
  proxmenux_build_and_stage "$PROXMENUX_SRC_STAGE" "$PROXMENUX_APP_DIR" "$PROXMENUX_MONITOR_DIR" "$PROXMENUX_VENV" "$PROXMENUX_PORT"
  proxmenux_install_launcher
  msg_ok "Built ProxMenux Monitor dashboard and Python runtime"

  existing_setup_code=""
  if [[ -f "$PROXMENUX_ENV_FILE" ]]; then
    existing_setup_code="$(proxmenux_env_value "PROXMENUX_MONITOR_SETUP_CODE" "$PROXMENUX_ENV_FILE" || true)"
  fi
  setup_code="${PROXMENUX_MONITOR_SETUP_CODE:-${existing_setup_code:-$(openssl rand -hex 6)}}"
  proxmenux_write_env_file "$PROXMENUX_ENV_FILE" "$PROXMENUX_HOST" "$PROXMENUX_PORT" "$setup_code" "$PROXMENUX_STATE_DIR" "$PROXMENUX_APP_DIR"

  chown -R "${PROXMENUX_USER}:${PROXMENUX_USER}" "$PROXMENUX_DIR"
  chmod 0750 "$PROXMENUX_DIR"
  chmod 0700 "$PROXMENUX_STATE_DIR"
  chmod 0600 "$PROXMENUX_ENV_FILE"

  cat >"$PROXMENUX_SERVICE" <<EOF
[Unit]
Description=ProxMenux Monitor Web Dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${PROXMENUX_USER}
Group=${PROXMENUX_USER}
EnvironmentFile=${PROXMENUX_ENV_FILE}
WorkingDirectory=${PROXMENUX_MONITOR_DIR}/usr/bin
ExecStart=${PROXMENUX_BIN} monitor
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable -q --now proxmenux

  active_host="$(proxmenux_config_host "$PROXMENUX_ENV_FILE")"
  active_port="$(proxmenux_config_port "$PROXMENUX_ENV_FILE")"
  msg_info "Verifying ProxMenux Monitor on $(proxmenux_probe_host "$active_host"):${active_port}"
  if ! proxmenux_wait_for_health "$active_host" "$active_port" 45; then
    systemctl status proxmenux --no-pager >&2 || true
    journalctl -u proxmenux -n 40 --no-pager >&2 || true
    msg_error "ProxMenux Monitor failed health check on $(proxmenux_probe_host "$active_host"):${active_port}."
    exit 1
  fi

  if [[ -f ~/.proxmenux_version ]]; then
    cp -f ~/.proxmenux_version "$PROXMENUX_VERSION_FILE"
    chmod 0644 "$PROXMENUX_VERSION_FILE"
  fi
  msg_ok "ProxMenux Monitor is healthy"

  install -m 0600 /dev/null "$PROXMENUX_CREDS_FILE"
  cat >"$PROXMENUX_CREDS_FILE" <<EOF
PROXMENUX_MONITOR_HOST=${active_host}
PROXMENUX_MONITOR_PORT=${active_port}
PROXMENUX_MONITOR_SETUP_CODE=${setup_code}
EOF
  chmod 0600 "$PROXMENUX_CREDS_FILE"

  motd_ssh
  customize
  cleanup_lxc
fi
