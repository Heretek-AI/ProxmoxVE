#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MODSetter/SurfSense

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

SURFSENSE_DEFAULT_HOST="127.0.0.1"
SURFSENSE_DEFAULT_PORT="18142"
SURFSENSE_DEFAULT_VERSION="2.4.0"
SURFSENSE_ROOT="/opt/surfsense"
SURFSENSE_ENV_FILE="${SURFSENSE_ROOT}/surfsense.env"
SURFSENSE_VAR_DIR="${SURFSENSE_ROOT}/var/surfsense"
SURFSENSE_GITHUB_REPO="MODSetter/SurfSense"

surfsense_host_valid() {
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

surfsense_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

surfsense_allowed_hosts_valid() {
  local val="$1"
  [[ -z "$val" ]] && return 0
  [[ ! "$val" =~ [[:space:]\;\/\$] && "$val" != *",,"* ]] || return 1
  local IFS=','
  local -a items
  read -ra items <<< "$val"
  local item host port
  for item in "${items[@]}"; do
    [[ -n "$item" ]] || return 1
    if [[ "$item" == *:* ]]; then
      host="${item%:*}"
      port="${item##*:}"
      [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
    else
      host="$item"
    fi
    [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  done
  return 0
}

surfsense_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

surfsense_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$SURFSENSE_ENV_FILE" ]] || return 1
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
  done < "$SURFSENSE_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

surfsense_env_host() {
  local val
  val="$(surfsense_env_value "SURFSENSE_HOST" || true)"
  if [[ -n "$val" ]] && surfsense_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${SURFSENSE_HOST:-$SURFSENSE_DEFAULT_HOST}"
  fi
}

surfsense_env_port() {
  local val
  val="$(surfsense_env_value "SURFSENSE_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${SURFSENSE_PORT:-$SURFSENSE_DEFAULT_PORT}"
  fi
}

surfsense_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

surfsense_health_once() {
  local probe_url="$1"
  local response code body
  response="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${response##*$'\n'}"
  body="${response%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

surfsense_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(surfsense_env_host)"
  port="$(surfsense_env_port)"
  probe_host="$(surfsense_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if surfsense_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  SURFSENSE_HOST="${SURFSENSE_HOST:-${var_surfsense_host:-$SURFSENSE_DEFAULT_HOST}}"
  SURFSENSE_PORT="${SURFSENSE_PORT:-${var_surfsense_port:-$SURFSENSE_DEFAULT_PORT}}"
  SURFSENSE_ALLOWED_HOSTS="${SURFSENSE_ALLOWED_HOSTS:-${var_surfsense_allowed_hosts:-}}"
  SURFSENSE_VERSION="${SURFSENSE_VERSION:-$SURFSENSE_DEFAULT_VERSION}"

  if ! surfsense_host_valid "$SURFSENSE_HOST"; then
    msg_error "Invalid SURFSENSE_HOST '${SURFSENSE_HOST}'"
    exit 1
  fi
  surfsense_port_valid "SURFSENSE_PORT" "$SURFSENSE_PORT" || exit 1
  if ! surfsense_allowed_hosts_valid "$SURFSENSE_ALLOWED_HOSTS"; then
    msg_error "Invalid SURFSENSE_ALLOWED_HOSTS '${SURFSENSE_ALLOWED_HOSTS}'"
    exit 1
  fi
  if ! surfsense_version_valid "$SURFSENSE_VERSION"; then
    msg_error "Invalid SURFSENSE_VERSION '${SURFSENSE_VERSION}'"
    exit 1
  fi
  SURFSENSE_VERSION="${SURFSENSE_VERSION#v}"

  msg_info "Installing System Dependencies and Caddy"
  $STD apt update
  $STD apt install -y \
    binutils \
    caddy \
    curl \
    fonts-dejavu-core \
    jq \
    libcairo2 \
    libcups2t64 \
    libdbus-1-3 \
    libfontconfig1 \
    libglib2.0-0t64 \
    libgomp1 \
    libnss3 \
    libsm6 \
    libssl3t64 \
    libvulkan1 \
    libx11-xcb1 \
    libxext6 \
    libxinerama1 \
    openssl \
    zstd
  systemctl disable --now caddy.service >/dev/null 2>&1 || true
  msg_ok "Installed System Dependencies"

  NODE_VERSION="24" setup_nodejs

  msg_info "Downloading SurfSense ${SURFSENSE_VERSION}"
  install -d -m 0755 "$SURFSENSE_ROOT" "${SURFSENSE_ROOT}/app/resources" "${SURFSENSE_ROOT}/bin"
  install -d -m 0700 "$SURFSENSE_VAR_DIR" "${SURFSENSE_VAR_DIR}/data"
  tmp_tar="$(mktemp /tmp/surfsense.XXXXXX.tar.gz)"
  tmp_deb="$(mktemp /tmp/surfsense.XXXXXX.deb)"
  tmp_extract="$(mktemp -d /tmp/surfsense-src.XXXXXX)"
  tmp_deb_dir="$(mktemp -d /tmp/surfsense-deb.XXXXXX)"

  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${SURFSENSE_GITHUB_REPO}/archive/refs/tags/v${SURFSENSE_VERSION}.tar.gz" -o "$tmp_tar"
  tar -xzf "$tmp_tar" -C "$tmp_extract" --strip-components=1
  rm -f "$tmp_tar"

  deb_url="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${SURFSENSE_GITHUB_REPO}/releases/tags/v${SURFSENSE_VERSION}" 2>/dev/null |
    jq -r '.assets[]?.browser_download_url | select(endswith(".deb"))' | head -n1 || true)"
  [[ -n "$deb_url" ]] || deb_url="https://github.com/${SURFSENSE_GITHUB_REPO}/releases/download/v${SURFSENSE_VERSION}/SurfSense.deb"

  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 180 \
    "$deb_url" -o "$tmp_deb"
  dpkg-deb -x "$tmp_deb" "$tmp_deb_dir"
  rm -f "$tmp_deb"

  for d in backend frontend models llamacpp sdcpp audiocpp opencode; do
    [[ -e "${tmp_deb_dir}/opt/SurfSense/resources/${d}" ]] && cp -a "${tmp_deb_dir}/opt/SurfSense/resources/${d}" "${SURFSENSE_ROOT}/app/"
  done
  [[ -d "${tmp_extract}/surfsense_local/headless" ]] && cp -a "${tmp_extract}/surfsense_local/headless" "${SURFSENSE_ROOT}/app/"
  [[ -d "${tmp_extract}/surfsense_local/sidecars" ]] && cp -a "${tmp_extract}/surfsense_local/sidecars" "${SURFSENSE_ROOT}/app/"
  [[ -d "${tmp_extract}/docker/surfsense/caddy" ]] && cp -a "${tmp_extract}/docker/surfsense/caddy" "${SURFSENSE_ROOT}/app/"
  if [[ -f "${SURFSENSE_ROOT}/app/headless/context-from-env.ts" ]]; then
    sed -i 's/packaged:[[:space:]]*false/packaged: true/g' "${SURFSENSE_ROOT}/app/headless/context-from-env.ts"
  fi
  rm -rf "$tmp_extract" "$tmp_deb_dir"
  msg_ok "Installed SurfSense ${SURFSENSE_VERSION} Payload"

  msg_info "Seeding SurfSense Environment"
  if [[ -f "$SURFSENSE_ENV_FILE" ]]; then
    chmod 600 "$SURFSENSE_ENV_FILE"
    msg_ok "Existing ${SURFSENSE_ENV_FILE} preserved; secrets not regenerated"
  else
    local_secret="$(openssl rand -hex 32)"
    umask 077
    {
      printf '# SurfSense environment configuration (mode 0600).\n'
      printf 'SURFSENSE_HOST=%s\n' "$SURFSENSE_HOST"
      printf 'SURFSENSE_PORT=%s\n' "$SURFSENSE_PORT"
      printf 'SURFSENSE_ALLOWED_HOSTS=%s\n' "$SURFSENSE_ALLOWED_HOSTS"
      printf 'SURFSENSE_VAR=%s\n' "$SURFSENSE_VAR_DIR"
      printf 'SURFSENSE_LOCAL_SECRET=%s\n' "$local_secret"
    } >"$SURFSENSE_ENV_FILE"
    chmod 600 "$SURFSENSE_ENV_FILE"
    msg_ok "Seeded ${SURFSENSE_ENV_FILE}"
  fi

  msg_info "Installing SurfSense Launcher"
  cat >"${SURFSENSE_ROOT}/bin/surfsense" <<EOF
#!/usr/bin/env bash
set -euo pipefail
SURFSENSE_ROOT="${SURFSENSE_ROOT}"
SURFSENSE_ENV_FILE="${SURFSENSE_ENV_FILE}"
SURFSENSE_DEFAULT_VAR="${SURFSENSE_VAR_DIR}"
EOF
  cat >>"${SURFSENSE_ROOT}/bin/surfsense" <<'EOF'
if [[ -r "$SURFSENSE_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$SURFSENSE_ENV_FILE"
  set +a
fi

if [[ "${SURFSENSE_TLS:-}" == "internal" || -n "${SURFSENSE_DOMAIN:-}" ]]; then
  echo "ERROR: low-port SURFSENSE_TLS=internal / SURFSENSE_DOMAIN modes are rejected in unprivileged containers" >&2
  exit 1
fi

SURFSENSE_VAR="${SURFSENSE_VAR:-$SURFSENSE_DEFAULT_VAR}"
SURFSENSE_HOST="${SURFSENSE_HOST:-127.0.0.1}"
SURFSENSE_PORT="${SURFSENSE_PORT:-18142}"
export SURFSENSE_VAR SURFSENSE_HOST SURFSENSE_PORT
export SURFSENSE_DATA_DIR="${SURFSENSE_VAR}/data"
export SURFSENSE_LOCAL_DATA_DIR="$SURFSENSE_DATA_DIR"
export SURFSENSE_LOCAL_BACKEND_DIR="${SURFSENSE_ROOT}/app/backend"
export SURFSENSE_LOCAL_MODELS_DIR="${SURFSENSE_ROOT}/app/models"
export SURFSENSE_LOCAL_RUNTIMES_DIR="${SURFSENSE_ROOT}/app"
install -d -m 0700 "$SURFSENSE_VAR" "$SURFSENSE_DATA_DIR" "${SURFSENSE_VAR}/caddy"
cp -a "${SURFSENSE_ROOT}/app/caddy/." "${SURFSENSE_VAR}/caddy/"
sed -i -E "s|^:[0-9]+[[:space:]]*\{|http://:${SURFSENSE_PORT} {\n\tbind ${SURFSENSE_HOST}|" "${SURFSENSE_VAR}/caddy/Caddyfile"
export SURFSENSE_LOCAL_CADDYFILE="${SURFSENSE_VAR}/caddy/Caddyfile"
export SURFSENSE_LOCAL_CADDY="${SURFSENSE_LOCAL_CADDY:-$(command -v caddy || printf '/usr/bin/caddy')}"
if [[ -f "${SURFSENSE_ROOT}/app/frontend/dist/index.html" ]]; then
  export SURFSENSE_LOCAL_FRONTEND_DIR="${SURFSENSE_ROOT}/app/frontend/dist"
elif [[ -f "${SURFSENSE_ROOT}/app/frontend/index.html" ]]; then
  export SURFSENSE_LOCAL_FRONTEND_DIR="${SURFSENSE_ROOT}/app/frontend"
else
  export SURFSENSE_LOCAL_FRONTEND_DIR="${SURFSENSE_ROOT}/app/frontend/dist"
fi

cd "${SURFSENSE_ROOT}/app"
exec node "${SURFSENSE_ROOT}/app/headless/main.ts" "$@"
EOF
  chmod 0755 "${SURFSENSE_ROOT}/bin/surfsense"
  ln -sf "${SURFSENSE_ROOT}/bin/surfsense" /usr/local/bin/surfsense
  printf '%s\n' "$SURFSENSE_VERSION" > "${SURFSENSE_ROOT}/version.txt"
  msg_ok "Installed SurfSense Launcher"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/surfsense.service
[Unit]
Description=SurfSense Headless AI Research Assistant
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${SURFSENSE_ENV_FILE}
ExecStart=/usr/local/bin/surfsense
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q surfsense
  systemctl restart surfsense
  msg_ok "Created Systemd Service"

  msg_info "Waiting for SurfSense /api/health"
  if ! surfsense_wait_for_health; then
    msg_error "SurfSense failed /api/health probe within 180s"
    exit 1
  fi
  msg_ok "SurfSense is healthy"

  motd_ssh
  customize
fi
