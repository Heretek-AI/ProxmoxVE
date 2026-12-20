#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/7ritn/VaulTLS

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# VaulTLS settings. All values can be preset for unattended installs.
#   VAULTLS_HOST   Frontend/nginx bind IP/host (default: 127.0.0.1)
#   VAULTLS_PORT   Frontend/nginx bind port (default: 18063)
VAULTLS_HOST="${VAULTLS_HOST:-${var_vaultls_host:-127.0.0.1}}"
VAULTLS_PORT="${VAULTLS_PORT:-${var_vaultls_port:-18063}}"
VAULTLS_USER="${VAULTLS_USER:-vaultls}"
readonly VAULTLS_DIR="/opt/vaultls"
readonly VAULTLS_BIN_DIR="/opt/vaultls/bin"
readonly VAULTLS_FRONTEND_DIR="/opt/vaultls/frontend"
readonly VAULTLS_STATE_DIR="/opt/vaultls/var/vaultls"
readonly VAULTLS_ENV_FILE="/opt/vaultls/vaultls.env"
readonly VAULTLS_CREDS_FILE="/root/vaultls-credentials.txt"
readonly VAULTLS_MIME_FILE="/opt/vaultls/nginx-mime.types"
readonly VAULTLS_BIN="/usr/local/bin/vaultls"
readonly VAULTLS_SERVICE="/etc/systemd/system/vaultls.service"
readonly VAULTLS_VERSION_FILE="/opt/vaultls/VERSION"

vaultls_host_valid() {
  local host="$1" label octets o
  [[ -n "$host" && ${#host} -le 253 ]] || return 1
  if [[ "$host" == \[*\] ]]; then
    host="${host#\[}"
    host="${host%\]}"
    [[ "$host" == *:* ]] || return 1
    [[ "$host" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$host" =~ ^[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{0,4}){2,7}$ ]] || return 1
    return 0
  fi
  if [[ "$host" == *:* ]]; then
    [[ "$host" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$host" =~ ^[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{0,4}){2,7}$ ]] || return 1
    return 0
  fi
  if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    IFS=. read -r -a octets <<<"$host"
    for o in "${octets[@]}"; do
      ((10#$o <= 255)) || return 1
    done
    return 0
  fi
  if [[ "$host" =~ ^[0-9.]+$ ]]; then
    return 1
  fi
  label='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$'
  [[ "$host" =~ $label ]]
}

vaultls_port_valid() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  ((port >= 1 && port <= 65535))
}

vaultls_env_value() {
  local key="$1"
  local file="${2:-$VAULTLS_ENV_FILE}"
  [[ -f "$file" ]] || return 1
  awk -F= -v k="$key" '
    $1 == k {
      val = substr($0, index($0, "=") + 1)
      gsub(/\r$/, "", val)
      found = 1
    }
    END {
      if (!found) exit 1
      if (val ~ /^".*"$/) {
        val = substr(val, 2, length(val) - 2)
        gsub(/\\"/, "\"", val)
        gsub(/\\\\/, "\\", val)
      } else if (val ~ /^\047.*\047$/) {
        val = substr(val, 2, length(val) - 2)
      }
      print val
    }
  ' "$file"
}

vaultls_config_host() {
  local file="${1:-$VAULTLS_ENV_FILE}"
  local val=""
  if val="$(vaultls_env_value "VAULTLS_HOST" "$file" 2>/dev/null)" && vaultls_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '127.0.0.1\n'
  fi
}

vaultls_config_port() {
  local file="${1:-$VAULTLS_ENV_FILE}"
  local val=""
  if val="$(vaultls_env_value "VAULTLS_PORT" "$file" 2>/dev/null)" && vaultls_port_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '18063\n'
  fi
}

vaultls_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0 | "")
      printf '127.0.0.1\n'
      ;;
    :: | "[::]")
      printf '[::1]\n'
      ;;
    \[*\])
      printf '%s\n' "$host"
      ;;
    *:*)
      printf '[%s]\n' "$host"
      ;;
    *)
      printf '%s\n' "$host"
      ;;
  esac
}

vaultls_health_once() {
  local host="${1:-127.0.0.1}"
  local port="${2:-18063}"
  local probe_host probe_url body=""
  probe_host="$(vaultls_probe_host "$host")"
  probe_url="http://${probe_host}:${port}/api/server/version"
  body="$(curl -fsS --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null)" || return 1
  [[ -n "${body//[[:space:]]/}" ]]
}

vaultls_wait_for_health() {
  local host="${1:-127.0.0.1}"
  local port="${2:-18063}"
  local attempts="${3:-45}"
  local i
  for ((i = 1; i <= attempts; i++)); do
    if vaultls_health_once "$host" "$port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

vaultls_quote_env_value() {
  local value="$1" escaped
  case "$value" in
  *$'\n'* | *$'\r'*) return 1 ;;
  *) ;;
  esac
  escaped="$(printf '%s' "$value" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
  printf '"%s"' "$escaped"
}

vaultls_write_env_file() {
  local env_file="$1"
  local host="$2"
  local port="$3"
  local api_secret="$4"
  local state_dir="$5"
  local tmp_file quoted_secret
  if ! quoted_secret="$(vaultls_quote_env_value "$api_secret")"; then
    printf 'vaultls: VAULTLS_API_SECRET must be a single-line value\n' >&2
    return 1
  fi
  tmp_file="$(mktemp "${env_file}.tmp.XXXXXX")"
  chmod 0600 "$tmp_file"
  {
    printf 'VAULTLS_HOST=%s\n' "$host"
    printf 'VAULTLS_PORT=%s\n' "$port"
    printf 'VAULTLS_VAR=%s\n' "$state_dir"
    printf 'VAULTLS_INSECURE=true\n'
    printf 'VAULTLS_API_SECRET=%s\n' "$quoted_secret"
    printf 'ROCKET_ADDRESS=127.0.0.1\n'
    printf 'ROCKET_PORT=3737\n'
  } >"$tmp_file"
  chmod 0600 "$tmp_file"
  mv -f "$tmp_file" "$env_file"
}

vaultls_prepare_mime_types() {
  local dest="$1"
  if [[ -f /etc/nginx/mime.types ]]; then
    cp -f /etc/nginx/mime.types "$dest"
  else
    cat >"$dest" <<'EOF'
types {
    text/html                             html htm shtml;
    text/css                              css;
    text/javascript                       js mjs;
    application/json                      json;
    image/png                             png;
    image/svg+xml                         svg svgz;
    application/pkix-crl                  crl;
    application/octet-stream              bin exe dll;
}
EOF
  fi
  if ! grep -q 'application/pkix-crl' "$dest"; then
    python3 - "$dest" <<'PYEOF'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
idx = text.rfind("}")
if idx != -1:
    text = text[:idx] + "    application/pkix-crl                  crl;\n" + text[idx:]
    path.write_text(text, encoding="utf-8")
PYEOF
  fi
  chmod 0644 "$dest"
}

vaultls_build_and_stage() {
  local src_dir="$1"
  local bin_dir="$2"
  local frontend_dir="$3"

  if [[ -f "${src_dir}/assets/logo.png" ]]; then
    mkdir -p "${src_dir}/frontend/public"
    cp -f "${src_dir}/assets/logo.png" "${src_dir}/frontend/public/logo.png"
  fi
  if [[ -f "${src_dir}/frontend/src/views/LoginView.vue" ]]; then
    python3 - "${src_dir}/frontend/src/views/LoginView.vue" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
p.write_text(text.replace("/app/assets/logo.png", "/logo.png"), encoding="utf-8")
PYEOF
  fi

  (
    cd "${src_dir}/frontend"
    export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
    npm ci --ignore-scripts --no-audit --no-fund
    npm run build
  )

  (
    cd "${src_dir}/backend"
    export PATH="/root/.cargo/bin:${PATH}"
    cargo build --release --locked
  )

  mkdir -p "$bin_dir" "$frontend_dir"
  rm -rf "${frontend_dir:?}/"*
  cp -a "${src_dir}/frontend/dist/." "${frontend_dir}/"
  install -m 0755 "${src_dir}/backend/target/release/backend" "${bin_dir}/vaultls-backend"
}

vaultls_install_launcher() {
  cat >"$VAULTLS_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

VAULTLS_DIR="/opt/vaultls"
VAULTLS_BIN_DIR="/opt/vaultls/bin"
VAULTLS_FRONTEND_DIR="/opt/vaultls/frontend"
VAULTLS_ENV_FILE="/opt/vaultls/vaultls.env"
VAULTLS_MIME_FILE="/opt/vaultls/nginx-mime.types"

if [[ -f "$VAULTLS_ENV_FILE" ]]; then
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    [[ "$env_line" == *=* ]] || continue
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    [[ "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ ${#env_val} -ge 2 && "${env_val:0:1}" == '"' && "${env_val: -1}" == '"' ]]; then
      env_val="${env_val:1:${#env_val}-2}"
      env_val="${env_val//\\\"/\"}"
      env_val="${env_val//\\\\/\\}"
    elif [[ ${#env_val} -ge 2 && "${env_val:0:1}" == "'" && "${env_val: -1}" == "'" ]]; then
      env_val="${env_val:1:${#env_val}-2}"
    fi
    export "$env_key=$env_val"
  done <"$VAULTLS_ENV_FILE"
fi

export VAULTLS_HOST="${VAULTLS_HOST:-127.0.0.1}"
export VAULTLS_PORT="${VAULTLS_PORT:-18063}"
export VAULTLS_VAR="${VAULTLS_VAR:-${VAULTLS_DIR}/var/vaultls}"
export VAULTLS_INSECURE="${VAULTLS_INSECURE:-true}"
export ROCKET_ADDRESS="${ROCKET_ADDRESS:-127.0.0.1}"
export ROCKET_PORT="${ROCKET_PORT:-3737}"

if [[ "${1:-}" == "--version" || "${1:-}" == "-v" || "${1:-}" == "version" ]]; then
  if [[ -f "${VAULTLS_DIR}/VERSION" ]]; then
    cat "${VAULTLS_DIR}/VERSION"
  else
    printf 'unknown\n'
  fi
  exit 0
fi

if [[ -z "${VAULTLS_API_SECRET:-}" ]]; then
  echo "VAULTLS_API_SECRET is not set in ${VAULTLS_ENV_FILE}" >&2
  exit 1
fi

mkdir -p \
  "${VAULTLS_VAR}" \
  "${VAULTLS_VAR}/ca" \
  "${VAULTLS_VAR}/certs" \
  "${VAULTLS_VAR}/crl" \
  "${VAULTLS_VAR}/nginx-tmp/body" \
  "${VAULTLS_VAR}/nginx-tmp/proxy" \
  "${VAULTLS_VAR}/nginx-tmp/fastcgi" \
  "${VAULTLS_VAR}/nginx-tmp/uwsgi" \
  "${VAULTLS_VAR}/nginx-tmp/scgi"

listen_addr="${VAULTLS_HOST}:${VAULTLS_PORT}"
case "$VAULTLS_HOST" in
  *:*)
    if [[ "$VAULTLS_HOST" != \[*\] ]]; then
      listen_addr="[${VAULTLS_HOST}]:${VAULTLS_PORT}"
    fi
    ;;
  *)
    ;;
esac

nginx_conf="${VAULTLS_VAR}/nginx.conf"
cat >"$nginx_conf" <<NGINX
worker_processes auto;
pid ${VAULTLS_VAR}/nginx.pid;
error_log stderr warn;

events {
    worker_connections 1024;
}

http {
    include ${VAULTLS_MIME_FILE};
    default_type application/octet-stream;
    access_log off;
    sendfile on;
    client_body_temp_path ${VAULTLS_VAR}/nginx-tmp/body;
    proxy_temp_path ${VAULTLS_VAR}/nginx-tmp/proxy;
    fastcgi_temp_path ${VAULTLS_VAR}/nginx-tmp/fastcgi;
    uwsgi_temp_path ${VAULTLS_VAR}/nginx-tmp/uwsgi;
    scgi_temp_path ${VAULTLS_VAR}/nginx-tmp/scgi;

    server {
        listen ${listen_addr};
        server_name _;

        root ${VAULTLS_FRONTEND_DIR};
        index index.html;

        location / {
            try_files \$uri \$uri/ /index.html;
        }

        location /api/ {
            proxy_pass http://${ROCKET_ADDRESS}:${ROCKET_PORT};
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
        }

        location /crl/ {
            alias ${VAULTLS_VAR}/crl/;
            autoindex off;
            add_header Content-Type application/pkix-crl;
        }
    }
}
NGINX

backend_pid=""
nginx_pid=""
cleanup_children() {
  local pid
  for pid in "${nginx_pid:-}" "${backend_pid:-}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  wait 2>/dev/null || true
}
trap cleanup_children TERM INT EXIT

(
  cd "$VAULTLS_VAR"
  exec "${VAULTLS_BIN_DIR}/vaultls-backend"
) &
backend_pid=$!

nginx -c "$nginx_conf" -g "daemon off;" &
nginx_pid=$!

while kill -0 "$backend_pid" 2>/dev/null && kill -0 "$nginx_pid" 2>/dev/null; do
  sleep 2
done
exit 1
EOF
  chmod 0755 "$VAULTLS_BIN"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  if ! vaultls_host_valid "$VAULTLS_HOST"; then
    msg_error "Invalid VAULTLS_HOST: '${VAULTLS_HOST}'."
    exit 1
  fi
  if ! vaultls_port_valid "$VAULTLS_PORT"; then
    msg_error "Invalid VAULTLS_PORT: '${VAULTLS_PORT}' (expected 1..65535)."
    exit 1
  fi

  msg_info "Installing VaulTLS build and runtime dependencies"
  $STD apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    jq \
    libssl-dev \
    nginx \
    openssl \
    pkgconf \
    python3
  systemctl disable --now nginx >/dev/null 2>&1 || true
  msg_ok "Installed VaulTLS system dependencies"

  NODE_VERSION="24" setup_nodejs
  RUST_PROFILE="minimal" RUST_TOOLCHAIN="stable" setup_rust

  msg_info "Creating VaulTLS service user and directories"
  if ! id "$VAULTLS_USER" >/dev/null 2>&1; then
    useradd -r -s /usr/sbin/nologin -d "$VAULTLS_DIR" -M "$VAULTLS_USER"
  fi
  mkdir -p "$VAULTLS_DIR" "$VAULTLS_BIN_DIR" "$VAULTLS_FRONTEND_DIR" "$VAULTLS_STATE_DIR"
  chmod 0750 "$VAULTLS_DIR"
  chmod 0700 "$VAULTLS_STATE_DIR"
  msg_ok "Created VaulTLS directories"

  VAULTLS_SRC_STAGE="$(mktemp -d /tmp/vaultls-src.XXXXXX)"
  _vaultls_cleanup() {
    rm -rf "${VAULTLS_SRC_STAGE:-}"
  }
  trap _vaultls_cleanup EXIT

  rm -f "${HOME:-/root}/.vaultls"
  fetch_and_deploy_gh_release "vaultls" "7ritn/VaulTLS" "tarball" "latest" "$VAULTLS_SRC_STAGE"

  msg_info "Building VaulTLS frontend and Rust backend (this may take a few minutes)"
  vaultls_build_and_stage "$VAULTLS_SRC_STAGE" "$VAULTLS_BIN_DIR" "$VAULTLS_FRONTEND_DIR"
  vaultls_prepare_mime_types "$VAULTLS_MIME_FILE"
  vaultls_install_launcher
  msg_ok "Built VaulTLS frontend and backend"

  existing_secret=""
  if [[ -f "$VAULTLS_ENV_FILE" ]]; then
    existing_secret="$(vaultls_env_value "VAULTLS_API_SECRET" "$VAULTLS_ENV_FILE" || true)"
  fi
  api_secret="${VAULTLS_API_SECRET:-${existing_secret:-$(openssl rand -base64 32)}}"
  vaultls_write_env_file "$VAULTLS_ENV_FILE" "$VAULTLS_HOST" "$VAULTLS_PORT" "$api_secret" "$VAULTLS_STATE_DIR"

  chown -R "${VAULTLS_USER}:${VAULTLS_USER}" "$VAULTLS_DIR"
  chmod 0750 "$VAULTLS_DIR"
  chmod 0700 "$VAULTLS_STATE_DIR"
  chmod 0600 "$VAULTLS_ENV_FILE"

  cat >"$VAULTLS_SERVICE" <<EOF
[Unit]
Description=VaulTLS PKI Management Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${VAULTLS_USER}
Group=${VAULTLS_USER}
EnvironmentFile=${VAULTLS_ENV_FILE}
WorkingDirectory=${VAULTLS_STATE_DIR}
ExecStart=${VAULTLS_BIN}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable -q --now vaultls

  active_host="$(vaultls_config_host "$VAULTLS_ENV_FILE")"
  active_port="$(vaultls_config_port "$VAULTLS_ENV_FILE")"
  msg_info "Verifying VaulTLS API on $(vaultls_probe_host "$active_host"):${active_port}"
  if ! vaultls_wait_for_health "$active_host" "$active_port" 45; then
    systemctl status vaultls --no-pager >&2 || true
    journalctl -u vaultls -n 40 --no-pager >&2 || true
    msg_error "VaulTLS failed health check on $(vaultls_probe_host "$active_host"):${active_port}."
    exit 1
  fi

  if [[ -f "${HOME:-/root}/.vaultls" ]]; then
    install -m 0644 "${HOME:-/root}/.vaultls" "$VAULTLS_VERSION_FILE"
  elif [[ -f ~/.vaultls_version ]]; then
    install -m 0644 ~/.vaultls_version "$VAULTLS_VERSION_FILE"
  fi
  msg_ok "VaulTLS is healthy"

  install -m 0600 /dev/null "$VAULTLS_CREDS_FILE"
  cat >"$VAULTLS_CREDS_FILE" <<EOF
VAULTLS_HOST=${active_host}
VAULTLS_PORT=${active_port}
VAULTLS_API_SECRET=${api_secret}
EOF
  chmod 0600 "$VAULTLS_CREDS_FILE"

  motd_ssh
  customize
  cleanup_lxc
fi
