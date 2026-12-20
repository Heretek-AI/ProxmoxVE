#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ahmetoner/whisper-asr-webservice

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

WHISPER_ASR_DEFAULT_HOST="127.0.0.1"
WHISPER_ASR_DEFAULT_PORT="18046"
WHISPER_ASR_DEFAULT_VERSION="2.0.1"
WHISPER_ASR_ROOT="/opt/whisper-asr-webservice"
WHISPER_ASR_ENV_FILE="${WHISPER_ASR_ROOT}/whisper-asr-webservice.env"
WHISPER_ASR_VAR_DIR="${WHISPER_ASR_ROOT}/var"
WHISPER_ASR_KEY_FILE="${WHISPER_ASR_VAR_DIR}/api_key"
WHISPER_ASR_CREDS_FILE="/root/whisper-asr-webservice-credentials.txt"
WHISPER_ASR_GITHUB_REPO="ahmetoner/whisper-asr-webservice"

whisper_asr_host_valid() {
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

whisper_asr_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

whisper_asr_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

whisper_asr_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WHISPER_ASR_ENV_FILE" ]] || return 1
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
  done < "$WHISPER_ASR_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

whisper_asr_env_host() {
  local val
  val="$(whisper_asr_env_value "WHISPER_ASR_HOST" || true)"
  if [[ -n "$val" ]] && whisper_asr_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${WHISPER_ASR_HOST:-$WHISPER_ASR_DEFAULT_HOST}"
  fi
}

whisper_asr_env_port() {
  local val
  val="$(whisper_asr_env_value "WHISPER_ASR_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${WHISPER_ASR_PORT:-$WHISPER_ASR_DEFAULT_PORT}"
  fi
}

whisper_asr_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

whisper_asr_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi '"ok"' <<< "${body%$'\n'*}"
}

whisper_asr_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(whisper_asr_env_host)"
  port="$(whisper_asr_env_port)"
  probe_host="$(whisper_asr_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/health"
  else
    probe_url="${probe_host}:${port}/health"
  fi
  deadline=$((SECONDS + 240))
  while (( SECONDS < deadline )); do
    if whisper_asr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WHISPER_ASR_HOST="${WHISPER_ASR_HOST:-${var_whisper_asr_webservice_host:-$WHISPER_ASR_DEFAULT_HOST}}"
  WHISPER_ASR_PORT="${WHISPER_ASR_PORT:-${var_whisper_asr_webservice_port:-$WHISPER_ASR_DEFAULT_PORT}}"
  WHISPER_ASR_VERSION="${WHISPER_ASR_VERSION:-$WHISPER_ASR_DEFAULT_VERSION}"

  if ! whisper_asr_host_valid "$WHISPER_ASR_HOST"; then
    msg_error "Invalid WHISPER_ASR_HOST '${WHISPER_ASR_HOST}'"
    exit 1
  fi
  whisper_asr_port_valid "WHISPER_ASR_PORT" "$WHISPER_ASR_PORT" || exit 1
  if ! whisper_asr_version_valid "$WHISPER_ASR_VERSION"; then
    msg_error "Invalid WHISPER_ASR_VERSION '${WHISPER_ASR_VERSION}'"
    exit 1
  fi
  WHISPER_ASR_VERSION="${WHISPER_ASR_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    jq \
    openssl \
    zstd
  msg_ok "Installed System Dependencies"

  PYTHON_VERSION="3.12" setup_uv

  msg_info "Downloading Whisper ASR Webservice ${WHISPER_ASR_VERSION}"
  install -d -m 0755 "$WHISPER_ASR_ROOT" "${WHISPER_ASR_ROOT}/app" "${WHISPER_ASR_ROOT}/bin"
  install -d -m 0700 "$WHISPER_ASR_VAR_DIR" "${WHISPER_ASR_VAR_DIR}/cache"
  tmp_tar="$(mktemp /tmp/whisper-asr.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${WHISPER_ASR_GITHUB_REPO}/archive/refs/tags/v${WHISPER_ASR_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${WHISPER_ASR_GITHUB_REPO}/archive/refs/tags/${WHISPER_ASR_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${WHISPER_ASR_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded Whisper ASR Webservice ${WHISPER_ASR_VERSION}"

  msg_info "Installing Locked CPU Environment via uv (Python 3.12)"
  (
    cd "${WHISPER_ASR_ROOT}/app"
    UV_PROJECT_ENVIRONMENT="${WHISPER_ASR_ROOT}/.venv" \
      $STD uv sync --locked --no-install-project --no-default-groups --group cpu --python 3.12
    UV_PROJECT_ENVIRONMENT="${WHISPER_ASR_ROOT}/.venv" \
      $STD uv sync --locked --no-build --no-default-groups --group cpu --python 3.12
  )
  msg_ok "Installed Python Environment"

  msg_info "Seeding Whisper ASR Environment and API Key"
  if [[ -f "$WHISPER_ASR_ENV_FILE" ]]; then
    chmod 600 "$WHISPER_ASR_ENV_FILE"
    msg_ok "Existing ${WHISPER_ASR_ENV_FILE} preserved"
  else
    umask 077
    cat >"$WHISPER_ASR_ENV_FILE" <<EOF
WHISPER_ASR_HOST=${WHISPER_ASR_HOST}
WHISPER_ASR_PORT=${WHISPER_ASR_PORT}
WHISPER_ASR_VAR=${WHISPER_ASR_VAR_DIR}
ASR_ENGINE=faster_whisper
ASR_MODEL=base
ASR_DEVICE=cpu
EOF
    chmod 600 "$WHISPER_ASR_ENV_FILE"
    msg_ok "Seeded ${WHISPER_ASR_ENV_FILE}"
  fi

  if [[ -e "$WHISPER_ASR_KEY_FILE" ]]; then
    if [[ -z "$(tr -d '[:space:]' <"$WHISPER_ASR_KEY_FILE")" ]]; then
      msg_error "Existing ${WHISPER_ASR_KEY_FILE} is empty or whitespace-only; refusing to overwrite"
      exit 1
    fi
    chmod 600 "$WHISPER_ASR_KEY_FILE"
    msg_ok "Existing ${WHISPER_ASR_KEY_FILE} preserved"
  else
    api_key="$(openssl rand -hex 32)"
    umask 077
    printf '%s\n' "$api_key" >"$WHISPER_ASR_KEY_FILE"
    chmod 600 "$WHISPER_ASR_KEY_FILE"
    cat >"$WHISPER_ASR_CREDS_FILE" <<EOF
Whisper ASR Webservice API Key File: ${WHISPER_ASR_KEY_FILE}
X-API-Key: ${api_key}
EOF
    chmod 600 "$WHISPER_ASR_CREDS_FILE"
    msg_ok "Seeded ${WHISPER_ASR_KEY_FILE} and ${WHISPER_ASR_CREDS_FILE}"
  fi

  msg_info "Installing Launcher"
  cat >"${WHISPER_ASR_ROOT}/bin/whisper-asr-webservice" <<EOF
#!/usr/bin/env bash
set -euo pipefail
WHISPER_ASR_ROOT="${WHISPER_ASR_ROOT}"
WHISPER_ASR_ENV_FILE="${WHISPER_ASR_ENV_FILE}"
WHISPER_ASR_DEFAULT_VAR="${WHISPER_ASR_VAR_DIR}"
EOF
  cat >>"${WHISPER_ASR_ROOT}/bin/whisper-asr-webservice" <<'EOF'
if [[ -r "$WHISPER_ASR_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$WHISPER_ASR_ENV_FILE"
  set +a
fi

if [[ "${ASR_DEVICE:-cpu}" == "cuda" ]]; then
  echo "ERROR: ASR_DEVICE=cuda is unsupported on this CPU-only build" >&2
  exit 1
fi

WHISPER_ASR_VAR="${WHISPER_ASR_VAR:-$WHISPER_ASR_DEFAULT_VAR}"
WHISPER_ASR_HOST="${WHISPER_ASR_HOST:-127.0.0.1}"
WHISPER_ASR_PORT="${WHISPER_ASR_PORT:-18046}"
install -d -m 0700 "$WHISPER_ASR_VAR" "${WHISPER_ASR_VAR}/cache"
export XDG_CACHE_HOME="${WHISPER_ASR_VAR}/cache"

if [[ -z "${API_KEY:-}" && -r "${WHISPER_ASR_VAR}/api_key" ]]; then
  API_KEY="$(tr -d '\r\n' <"${WHISPER_ASR_VAR}/api_key")"
  export API_KEY
fi

cd "${WHISPER_ASR_ROOT}/app"
if [[ -x "${WHISPER_ASR_ROOT}/.venv/bin/whisper-asr-webservice" ]]; then
  exec "${WHISPER_ASR_ROOT}/.venv/bin/whisper-asr-webservice" --host "$WHISPER_ASR_HOST" --port "$WHISPER_ASR_PORT" "$@"
fi
exec "${WHISPER_ASR_ROOT}/.venv/bin/uvicorn" app.webservice:app --host "$WHISPER_ASR_HOST" --port "$WHISPER_ASR_PORT" "$@"
EOF
  chmod 0755 "${WHISPER_ASR_ROOT}/bin/whisper-asr-webservice"
  ln -sf "${WHISPER_ASR_ROOT}/bin/whisper-asr-webservice" /usr/local/bin/whisper-asr-webservice
  printf '%s\n' "$WHISPER_ASR_VERSION" > "${WHISPER_ASR_ROOT}/version.txt"
  msg_ok "Installed Launcher"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/whisper-asr-webservice.service
[Unit]
Description=Whisper ASR Webservice
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${WHISPER_ASR_ENV_FILE}
ExecStart=/usr/local/bin/whisper-asr-webservice
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q whisper-asr-webservice
  systemctl restart whisper-asr-webservice
  msg_ok "Created Systemd Service"

  msg_info "Waiting for Whisper ASR Webservice /health"
  if ! whisper_asr_wait_for_health; then
    msg_error "Whisper ASR Webservice failed /health probe within 240s"
    exit 1
  fi
  msg_ok "Whisper ASR Webservice is healthy"

  motd_ssh
  customize
fi
