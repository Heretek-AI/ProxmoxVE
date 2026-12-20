#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/invoke-ai/InvokeAI

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

INVOKEAI_DEFAULT_HOST="127.0.0.1"
INVOKEAI_DEFAULT_PORT="18122"
INVOKEAI_DEFAULT_BACKEND="cpu"
INVOKEAI_DEFAULT_VERSION="7.0.0"
INVOKEAI_ROOT_DIR="/opt/invokeai"
INVOKEAI_ENV_FILE="/opt/invokeai/invokeai.env"
INVOKEAI_VAR_DIR="/opt/invokeai/var/invokeai"

invokeai_host_valid() {
  local host="$1"
  [[ -n "$host" && ! "$host" =~ [[:space:]] && ! "$host" =~ [/\\] ]]
}

invokeai_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

invokeai_backend_valid() {
  case "$1" in
    cpu|cu130|xpu|rocm7.2) return 0 ;;
    *) return 1 ;;
  esac
}

invokeai_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

invokeai_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$INVOKEAI_ENV_FILE" ]] || return 1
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
  done < "$INVOKEAI_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

invokeai_env_host() {
  local val
  val="$(invokeai_env_value "INVOKEAI_HOST" || true)"
  if [[ -n "$val" ]] && invokeai_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$INVOKEAI_HOST"
  fi
}

invokeai_env_port() {
  local val
  val="$(invokeai_env_value "INVOKEAI_PORT" || true)"
  if [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$INVOKEAI_PORT"
  fi
}

invokeai_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    ::) printf '::1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

invokeai_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -q '"version"' <<< "${body%$'\n'*}"
}

invokeai_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(invokeai_env_host)"
  port="$(invokeai_env_port)"
  probe_host="$(invokeai_probe_host "$host")"
  if [[ "$probe_host" == *:* ]]; then
    probe_url="http://[${probe_host}]:${port}/api/v1/app/version"
  elif [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/v1/app/version"
  else
    probe_url="${probe_host}:${port}/api/v1/app/version"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if invokeai_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

invokeai_run_setup() {
  if [[ ! -x /usr/local/bin/invokeai-setup ]]; then
    msg_error "invokeai-setup launcher is missing"
    return 1
  fi
  /usr/local/bin/invokeai-setup --quiet
}

invokeai_check_launcher() {
  local launcher="$1"
  if [[ ! -x "$launcher" ]]; then
    msg_error "Expected InvokeAI launcher missing or not executable: ${launcher}"
    return 1
  fi
  return 0
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  INVOKEAI_HOST="${INVOKEAI_HOST:-${var_invokeai_host:-$INVOKEAI_DEFAULT_HOST}}"
  INVOKEAI_PORT="${INVOKEAI_PORT:-${var_invokeai_port:-$INVOKEAI_DEFAULT_PORT}}"
  INVOKEAI_TORCH_BACKEND="${INVOKEAI_TORCH_BACKEND:-${var_invokeai_torch_backend:-$INVOKEAI_DEFAULT_BACKEND}}"
  INVOKEAI_VERSION="${INVOKEAI_VERSION:-$INVOKEAI_DEFAULT_VERSION}"

  if ! invokeai_host_valid "$INVOKEAI_HOST"; then
    msg_error "Invalid INVOKEAI_HOST '${INVOKEAI_HOST}'"
    exit 1
  fi
  invokeai_port_valid "INVOKEAI_PORT" "$INVOKEAI_PORT" || exit 1
  if ! invokeai_backend_valid "$INVOKEAI_TORCH_BACKEND"; then
    msg_error "Invalid INVOKEAI_TORCH_BACKEND '${INVOKEAI_TORCH_BACKEND}'"
    exit 1
  fi
  if ! invokeai_version_valid "$INVOKEAI_VERSION"; then
    msg_error "Invalid INVOKEAI_VERSION '${INVOKEAI_VERSION}'"
    exit 1
  fi

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    jq \
    libgl1 \
    libglib2.0-0 \
    libglx-mesa0 \
    libgomp1 \
    openssl \
    zstd
  msg_ok "Installed System Dependencies"

  PYTHON_VERSION="3.12" setup_uv

  invokeai_python_bin="$(command -v python3.12 || find /root/.local/share/uv/python /opt -maxdepth 4 -name 'python3.12' -type f -executable 2>/dev/null | head -n1 || true)"
  if [[ -n "$invokeai_python_bin" && ! -x /usr/local/bin/python3.12 ]]; then
    ln -sf "$invokeai_python_bin" /usr/local/bin/python3.12
  fi
  if ! command -v uv >/dev/null 2>&1; then
    msg_error "uv binary not available on PATH after setup_uv"
    exit 1
  fi

  msg_info "Seeding InvokeAI Environment"
  INVOKEAI_ROOT_DATA="${INVOKEAI_VAR_DIR}/data"
  INVOKEAI_VENV_DIR="${INVOKEAI_VAR_DIR}/${INVOKEAI_TORCH_BACKEND}/venv"
  install -d -m 0700 "$INVOKEAI_ROOT_DIR" "$INVOKEAI_VAR_DIR" "$INVOKEAI_ROOT_DATA" "$(dirname "$INVOKEAI_VENV_DIR")"
  install -d -m 0755 "${INVOKEAI_ROOT_DIR}/bin"

  if [[ -f "$INVOKEAI_ENV_FILE" ]]; then
    chmod 600 "$INVOKEAI_ENV_FILE"
    msg_ok "Existing ${INVOKEAI_ENV_FILE} preserved; values not regenerated"
  else
    umask 077
    {
      printf '# InvokeAI environment configuration (no generated passwords;\n'
      printf '# create admin user in the first-run setup UI).\n'
      printf 'INVOKEAI_HOST=%s\n' "$INVOKEAI_HOST"
      printf 'INVOKEAI_PORT=%s\n' "$INVOKEAI_PORT"
      printf 'INVOKEAI_VAR=%s\n' "$INVOKEAI_VAR_DIR"
      printf 'INVOKEAI_ROOT=%s\n' "$INVOKEAI_ROOT_DATA"
      printf 'INVOKEAI_TORCH_BACKEND=%s\n' "$INVOKEAI_TORCH_BACKEND"
      printf 'INVOKEAI_ALLOW_ROOT=1\n'
      printf 'INVOKEAI_PACKAGE_SPEC=%s\n' "invokeai==${INVOKEAI_VERSION}"
    } >"$INVOKEAI_ENV_FILE"
    chmod 600 "$INVOKEAI_ENV_FILE"
    msg_ok "Seeded ${INVOKEAI_ENV_FILE}"
  fi

  if [[ "${INVOKEAI_SKIP_DISK_CHECK:-0}" != "1" ]]; then
    avail_kb="$(df -Pk "$INVOKEAI_VAR_DIR" | awk 'NR==2 {print $4}')"
    if [[ -n "$avail_kb" ]] && (( avail_kb < 20971520 )); then
      msg_error "InvokeAI requires at least 20 GiB free under ${INVOKEAI_VAR_DIR} for PyTorch and models (found $((avail_kb / 1024)) MiB)"
      exit 1
    fi
  fi

  msg_info "Installing InvokeAI ${INVOKEAI_VERSION} (${INVOKEAI_TORCH_BACKEND}) via uv"
  $STD uv venv --python 3.12 "$INVOKEAI_VENV_DIR"
  $STD uv pip install --python "${INVOKEAI_VENV_DIR}/bin/python" \
    --torch-backend="$INVOKEAI_TORCH_BACKEND" \
    "invokeai==${INVOKEAI_VERSION}"
  msg_ok "Installed InvokeAI ${INVOKEAI_VERSION}"

  msg_info "Installing Standalone Launchers"
  cat >"${INVOKEAI_ROOT_DIR}/bin/invokeai" <<EOF
#!/usr/bin/env bash
set -euo pipefail
INVOKEAI_ENV_FILE="${INVOKEAI_ENV_FILE}"
INVOKEAI_DEFAULT_VAR="${INVOKEAI_VAR_DIR}"
INVOKEAI_DEFAULT_BACKEND="${INVOKEAI_TORCH_BACKEND}"
EOF
  cat >>"${INVOKEAI_ROOT_DIR}/bin/invokeai" <<'EOF'
if [[ -r "$INVOKEAI_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$INVOKEAI_ENV_FILE"
  set +a
fi

INVOKEAI_VAR="${INVOKEAI_VAR:-$INVOKEAI_DEFAULT_VAR}"
INVOKEAI_ROOT="${INVOKEAI_ROOT:-${INVOKEAI_VAR}/data}"
INVOKEAI_TORCH_BACKEND="${INVOKEAI_TORCH_BACKEND:-$INVOKEAI_DEFAULT_BACKEND}"
INVOKEAI_ALLOW_ROOT="${INVOKEAI_ALLOW_ROOT:-1}"
export INVOKEAI_VAR INVOKEAI_ROOT INVOKEAI_TORCH_BACKEND INVOKEAI_ALLOW_ROOT
install -d -m 0700 "$INVOKEAI_VAR" "$INVOKEAI_ROOT"

venv="${INVOKEAI_VAR}/${INVOKEAI_TORCH_BACKEND}/venv"
cmd="${1:-invokeai-web}"
case "$cmd" in
  invokeai-web)
    shift || true
    exec "${venv}/bin/invokeai-web" "$@"
    ;;
  invokeai-setup)
    shift || true
    if [[ -x "${venv}/bin/invokeai-setup" ]]; then
      exec "${venv}/bin/invokeai-setup" "$@"
    fi
    exit 0
    ;;
  invokeai-configure|invokeai-batch|invokeai-db-maintenance)
    shift || true
    if [[ ! -x "${venv}/bin/${cmd}" ]]; then
      echo "invokeai: ${cmd} is not provided by the installed InvokeAI release" >&2
      exit 1
    fi
    exec "${venv}/bin/${cmd}" "$@"
    ;;
  *)
    exec "${venv}/bin/invokeai-web" "$@"
    ;;
esac
EOF
  chmod 0755 "${INVOKEAI_ROOT_DIR}/bin/invokeai"

  for tool in invokeai-web invokeai-setup; do
    cat >"${INVOKEAI_ROOT_DIR}/bin/${tool}" <<EOF
#!/usr/bin/env bash
exec "${INVOKEAI_ROOT_DIR}/bin/invokeai" "${tool}" "\$@"
EOF
    chmod 0755 "${INVOKEAI_ROOT_DIR}/bin/${tool}"
    invokeai_check_launcher "${INVOKEAI_ROOT_DIR}/bin/${tool}"
    ln -sf "${INVOKEAI_ROOT_DIR}/bin/${tool}" "/usr/local/bin/${tool}"
  done
  invokeai_check_launcher "${INVOKEAI_ROOT_DIR}/bin/invokeai"
  ln -sf "${INVOKEAI_ROOT_DIR}/bin/invokeai" /usr/local/bin/invokeai

  if ! invokeai_run_setup; then
    msg_error "invokeai-setup failed during installation"
    exit 1
  fi
  printf '%s\n' "$INVOKEAI_VERSION" > "${INVOKEAI_ROOT_DIR}/version.txt"
  msg_ok "Installed Standalone Launchers"

  msg_info "Creating Service"
  cat <<EOF >/etc/systemd/system/invokeai.service
[Unit]
Description=InvokeAI Web UI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${INVOKEAI_ENV_FILE}
ExecStart=/usr/local/bin/invokeai-web
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q invokeai
  systemctl restart invokeai
  msg_ok "Created Service"

  msg_info "Waiting for InvokeAI API"
  if ! invokeai_wait_for_health; then
    msg_error "InvokeAI failed to answer /api/v1/app/version within 180s"
    exit 1
  fi
  msg_ok "InvokeAI is healthy"

  motd_ssh
  customize
fi
