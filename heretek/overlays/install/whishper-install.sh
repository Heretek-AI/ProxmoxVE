#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pluja/anysub

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

WHISHPER_DEFAULT_HOST="127.0.0.1"
WHISHPER_DEFAULT_PORT="18016"
WHISHPER_DEFAULT_VERSION="4.4.0"
WHISHPER_ROOT="/opt/whishper"
WHISHPER_ENV_FILE="${WHISHPER_ROOT}/whishper.env"
WHISHPER_VAR_DIR="${WHISHPER_ROOT}/var/whishper"
WHISHPER_GITHUB_REPO="pluja/anysub"

whishper_host_valid() {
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

whishper_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

whishper_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

whishper_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WHISHPER_ENV_FILE" ]] || return 1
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
  done < "$WHISHPER_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

whishper_env_host() {
  local val
  val="$(whishper_env_value "WHISHPER_HOST" || true)"
  if [[ -n "$val" ]] && whishper_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${WHISHPER_HOST:-$WHISHPER_DEFAULT_HOST}"
  fi
}

whishper_env_port() {
  local val
  val="$(whishper_env_value "WHISHPER_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${WHISHPER_PORT:-$WHISHPER_DEFAULT_PORT}"
  fi
}

whishper_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

whishper_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi '"ok"' <<< "${body%$'\n'*}"
}

whishper_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(whishper_env_host)"
  port="$(whishper_env_port)"
  probe_host="$(whishper_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if whishper_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WHISHPER_HOST="${WHISHPER_HOST:-${var_whishper_host:-$WHISHPER_DEFAULT_HOST}}"
  WHISHPER_PORT="${WHISHPER_PORT:-${var_whishper_port:-$WHISHPER_DEFAULT_PORT}}"
  WHISHPER_VERSION="${WHISHPER_VERSION:-$WHISHPER_DEFAULT_VERSION}"

  if ! whishper_host_valid "$WHISHPER_HOST"; then
    msg_error "Invalid WHISHPER_HOST '${WHISHPER_HOST}'"
    exit 1
  fi
  whishper_port_valid "WHISHPER_PORT" "$WHISHPER_PORT" || exit 1
  if ! whishper_version_valid "$WHISHPER_VERSION"; then
    msg_error "Invalid WHISHPER_VERSION '${WHISHPER_VERSION}'"
    exit 1
  fi
  WHISHPER_VERSION="${WHISHPER_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    ffmpeg \
    jq \
    libgomp1 \
    openssl \
    zstd
  msg_ok "Installed System Dependencies"

  NODE_VERSION="24" setup_nodejs
  $STD npm install -g pnpm
  UV_PYTHON_INSTALL_DIR=/opt/uv-python PYTHON_VERSION="3.12" setup_uv

  if ! id whishper >/dev/null 2>&1; then
    useradd --system --home-dir "$WHISHPER_ROOT" --shell /usr/sbin/nologin whishper
  fi

  msg_info "Downloading Whishper (anysub) ${WHISHPER_VERSION}"
  install -d -m 0755 "$WHISHPER_ROOT" "${WHISHPER_ROOT}/src" "${WHISHPER_ROOT}/web" "${WHISHPER_ROOT}/bin" /opt/uv-python
  install -d -m 0750 "$WHISHPER_VAR_DIR" "${WHISHPER_VAR_DIR}/app/database" "${WHISHPER_VAR_DIR}/app/data" "${WHISHPER_VAR_DIR}/app/models" "${WHISHPER_VAR_DIR}/cpu"
  tmp_tar="$(mktemp /tmp/whishper.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
    "https://github.com/${WHISHPER_GITHUB_REPO}/archive/refs/tags/v${WHISHPER_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
      "https://github.com/${WHISHPER_GITHUB_REPO}/archive/refs/tags/${WHISHPER_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${WHISHPER_ROOT}/src" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded Whishper ${WHISHPER_VERSION}"

  msg_info "Building Whishper Web UI"
  (
    cd "${WHISHPER_ROOT}/src"
    $STD pnpm install --frozen-lockfile
    $STD pnpm --filter @anysub/web build
    $STD pnpm --filter @anysub/web deploy --prod "${WHISHPER_ROOT}/web"
  )
  for sub in build migrations scripts; do
    [[ -d "${WHISHPER_ROOT}/src/apps/web/${sub}" ]] && cp -a "${WHISHPER_ROOT}/src/apps/web/${sub}" "${WHISHPER_ROOT}/web/"
  done
  msg_ok "Built Whishper Web UI"

  msg_info "Installing WhisperX CPU Worker via uv (Python 3.12)"
  (
    cd "${WHISHPER_ROOT}/src/workers/inference"
    UV_PYTHON_INSTALL_DIR=/opt/uv-python UV_PROJECT_ENVIRONMENT="${WHISHPER_VAR_DIR}/cpu/venv" \
      $STD uv sync --locked --no-dev --extra speech --extra cpu --python 3.12
  )
  chmod -R a+rX /opt/uv-python
  chown -R whishper:whishper "$WHISHPER_VAR_DIR" "${WHISHPER_ROOT}/web"
  msg_ok "Installed CPU Worker Environment"

  msg_info "Seeding Whishper Environment"
  if [[ -f "$WHISHPER_ENV_FILE" ]]; then
    chmod 600 "$WHISHPER_ENV_FILE"
    msg_ok "Existing ${WHISHPER_ENV_FILE} preserved"
  else
    umask 077
    cat >"$WHISHPER_ENV_FILE" <<EOF
WHISHPER_HOST=${WHISHPER_HOST}
WHISHPER_PORT=${WHISHPER_PORT}
WHISHPER_VAR=${WHISHPER_VAR_DIR}
ANYSUB_DEVICE=cpu
EOF
    chmod 600 "$WHISHPER_ENV_FILE"
    msg_ok "Seeded ${WHISHPER_ENV_FILE}"
  fi

  msg_info "Installing Whishper Launcher"
  cat >"${WHISHPER_ROOT}/bin/whishper" <<EOF
#!/usr/bin/env bash
set -euo pipefail
WHISHPER_ROOT="${WHISHPER_ROOT}"
WHISHPER_ENV_FILE="${WHISHPER_ENV_FILE}"
WHISHPER_DEFAULT_VAR="${WHISHPER_VAR_DIR}"
EOF
  cat >>"${WHISHPER_ROOT}/bin/whishper" <<'EOF'
if [[ "${ANYSUB_DEVICE:-cpu}" == "cuda" ]]; then
  echo "ERROR: ANYSUB_DEVICE=cuda is unsupported on this CPU-only build" >&2
  exit 1
fi

WHISHPER_VAR="${WHISHPER_VAR:-$WHISHPER_DEFAULT_VAR}"
WHISHPER_HOST="${WHISHPER_HOST:-127.0.0.1}"
WHISHPER_PORT="${WHISHPER_PORT:-18016}"
export HOST="$WHISHPER_HOST"
export PORT="$WHISHPER_PORT"
export BETTER_AUTH_URL="${BETTER_AUTH_URL:-http://${WHISHPER_HOST}:${WHISHPER_PORT}}"
export ANYSUB_APP_URL="${ANYSUB_APP_URL:-http://${WHISHPER_HOST}:${WHISHPER_PORT}}"
export ANYSUB_DATABASE_FILE="${ANYSUB_DATABASE_FILE:-${WHISHPER_VAR}/app/database/anysub.db}"
export DATA_ROOT="${DATA_ROOT:-${WHISHPER_VAR}/app/data}"
export ANYSUB_DATA_ROOT="${ANYSUB_DATA_ROOT:-$DATA_ROOT}"
export ANYSUB_MODEL_ROOT="${ANYSUB_MODEL_ROOT:-${WHISHPER_VAR}/app/models}"
export ANYSUB_WORKER_TOKEN_FILE="${ANYSUB_WORKER_TOKEN_FILE:-${DATA_ROOT}/.anysub/worker-token}"
export ANYSUB_WORKER_ID_FILE="${ANYSUB_WORKER_ID_FILE:-${ANYSUB_MODEL_ROOT}/.worker-id}"

"${WHISHPER_VAR}/cpu/venv/bin/anysub-worker" &
worker_pid=$!
trap 'kill "$worker_pid" 2>/dev/null || true' EXIT INT TERM

cd "${WHISHPER_ROOT}/web"
exec node build/index.js "$@"
EOF
  chmod 0755 "${WHISHPER_ROOT}/bin/whishper"
  ln -sf "${WHISHPER_ROOT}/bin/whishper" /usr/local/bin/whishper
  printf '%s\n' "$WHISHPER_VERSION" > "${WHISHPER_ROOT}/version.txt"
  msg_ok "Installed Whishper Launcher"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/whishper.service
[Unit]
Description=Whishper (Anysub) Transcription Studio
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=whishper
Group=whishper
EnvironmentFile=${WHISHPER_ENV_FILE}
ExecStart=/usr/local/bin/whishper
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q whishper
  systemctl restart whishper
  msg_ok "Created Systemd Service"

  msg_info "Waiting for Whishper /api/health"
  if ! whishper_wait_for_health; then
    msg_error "Whishper failed /api/health probe within 180s"
    exit 1
  fi
  msg_ok "Whishper is healthy"

  motd_ssh
  customize
fi
