#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DRYTRIX/TimeTracker

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

TIMETRACKER_DEFAULT_HOST="127.0.0.1"
TIMETRACKER_DEFAULT_PORT="18060"
TIMETRACKER_DEFAULT_VERSION="5.24.0"
TIMETRACKER_ROOT="/opt/timetracker"
TIMETRACKER_ENV_FILE="${TIMETRACKER_ROOT}/timetracker.env"
TIMETRACKER_VAR_DIR="${TIMETRACKER_ROOT}/var/timetracker"
TIMETRACKER_GITHUB_REPO="DRYTRIX/TimeTracker"

timetracker_host_valid() {
  case "$1" in
    127.0.0.1|localhost) return 0 ;;
    *) return 1 ;;
  esac
}

timetracker_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

timetracker_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

timetracker_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$TIMETRACKER_ENV_FILE" ]] || return 1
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
  done < "$TIMETRACKER_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

timetracker_env_port() {
  local val
  val="$(timetracker_env_value "PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${TIMETRACKER_PORT:-$TIMETRACKER_DEFAULT_PORT}"
  fi
}

timetracker_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

timetracker_wait_for_health() {
  local port deadline probe_url
  port="$(timetracker_env_port)"
  probe_url="http://127.0.0.1:${port}/_ready"
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if timetracker_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  TIMETRACKER_HOST="${TIMETRACKER_HOST:-${var_timetracker_host:-$TIMETRACKER_DEFAULT_HOST}}"
  TIMETRACKER_PORT="${TIMETRACKER_PORT:-${var_timetracker_port:-$TIMETRACKER_DEFAULT_PORT}}"
  TIMETRACKER_VERSION="${TIMETRACKER_VERSION:-$TIMETRACKER_DEFAULT_VERSION}"

  if ! timetracker_host_valid "$TIMETRACKER_HOST"; then
    msg_error "Invalid TIMETRACKER_HOST '${TIMETRACKER_HOST}' (must be 127.0.0.1 or localhost)"
    exit 1
  fi
  timetracker_port_valid "TIMETRACKER_PORT" "$TIMETRACKER_PORT" || exit 1
  if ! timetracker_version_valid "$TIMETRACKER_VERSION"; then
    msg_error "Invalid TIMETRACKER_VERSION '${TIMETRACKER_VERSION}'"
    exit 1
  fi
  TIMETRACKER_VERSION="${TIMETRACKER_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    build-essential \
    ca-certificates \
    curl \
    gettext \
    jq \
    libcairo2 \
    libgdk-pixbuf-2.0-0 \
    libpango-1.0-0 \
    libpangoft2-1.0-0 \
    libpq-dev \
    libxmlsec1 \
    libxmlsec1-dev \
    openssl \
    tesseract-ocr \
    zstd
  msg_ok "Installed System Dependencies"

  NODE_VERSION="22" setup_nodejs
  PYTHON_VERSION="3.13" setup_uv

  msg_info "Downloading TimeTracker ${TIMETRACKER_VERSION}"
  install -d -m 0755 "$TIMETRACKER_ROOT" "${TIMETRACKER_ROOT}/app" "${TIMETRACKER_ROOT}/bin"
  install -d -m 0700 "$TIMETRACKER_VAR_DIR" "${TIMETRACKER_VAR_DIR}/uploads" "${TIMETRACKER_VAR_DIR}/backups" "${TIMETRACKER_VAR_DIR}/logos"
  tmp_tar="$(mktemp /tmp/timetracker.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${TIMETRACKER_GITHUB_REPO}/archive/refs/tags/v${TIMETRACKER_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${TIMETRACKER_GITHUB_REPO}/archive/refs/tags/${TIMETRACKER_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${TIMETRACKER_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded TimeTracker ${TIMETRACKER_VERSION}"

  if [[ -f "${TIMETRACKER_ROOT}/app/package.json" ]]; then
    msg_info "Building TimeTracker Frontend Assets"
    (
      cd "${TIMETRACKER_ROOT}/app"
      $STD npm ci --no-audit --no-fund
      $STD npm run build:docker
    )
    msg_ok "Built Frontend Assets"
  fi

  msg_info "Creating Python 3.13 Virtual Environment"
  req_tmp="$(mktemp /tmp/timetracker-req.XXXXXX.txt)"
  grep -vi '^psycogreen==' "${TIMETRACKER_ROOT}/app/requirements.txt" >"$req_tmp"
  $STD uv venv --python 3.13 "${TIMETRACKER_ROOT}/.venv"
  $STD uv pip install --python "${TIMETRACKER_ROOT}/.venv/bin/python" -r "$req_tmp"
  rm -f "$req_tmp"
  if [[ -d "${TIMETRACKER_ROOT}/app/translations" ]]; then
    (cd "${TIMETRACKER_ROOT}/app" && "${TIMETRACKER_ROOT}/.venv/bin/pybabel" compile -d translations >/dev/null 2>&1) || true
  fi
  for start_script in "${TIMETRACKER_ROOT}/app/docker/start-fixed.py" "${TIMETRACKER_ROOT}/app/start.py"; do
    [[ -f "$start_script" ]] || continue
    sed -i \
      -e "s|0\.0\.0\.0|127.0.0.1|g" \
      -e "s|/usr/local/bin/gunicorn|${TIMETRACKER_ROOT}/.venv/bin/gunicorn|g" \
      -e "s|/app|${TIMETRACKER_ROOT}/app|g" \
      "$start_script"
  done
  msg_ok "Installed Python Dependencies"

  msg_info "Seeding TimeTracker Environment"
  if [[ -f "$TIMETRACKER_ENV_FILE" ]]; then
    chmod 600 "$TIMETRACKER_ENV_FILE"
    msg_ok "Existing ${TIMETRACKER_ENV_FILE} preserved; SECRET_KEY not regenerated"
  else
    secret_key="$(openssl rand -hex 32)"
    umask 077
    {
      printf '# TimeTracker service environment (mode 0600).\n'
      printf 'PORT=%s\n' "$TIMETRACKER_PORT"
      printf 'TIMETRACKER_HOST=%s\n' "$TIMETRACKER_HOST"
      printf 'TIMETRACKER_VAR=%s\n' "$TIMETRACKER_VAR_DIR"
      printf 'DATABASE_URL=sqlite:///%s/timetracker.db\n' "$TIMETRACKER_VAR_DIR"
      printf 'SECRET_KEY=%s\n' "$secret_key"
    } >"$TIMETRACKER_ENV_FILE"
    chmod 600 "$TIMETRACKER_ENV_FILE"
    msg_ok "Seeded ${TIMETRACKER_ENV_FILE}"
  fi

  msg_info "Installing TimeTracker Launcher"
  cat >"${TIMETRACKER_ROOT}/bin/timetracker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
TIMETRACKER_ROOT="${TIMETRACKER_ROOT}"
TIMETRACKER_ENV_FILE="${TIMETRACKER_ENV_FILE}"
TIMETRACKER_DEFAULT_VAR="${TIMETRACKER_VAR_DIR}"
EOF
  cat >>"${TIMETRACKER_ROOT}/bin/timetracker" <<'EOF'
if [[ -r "$TIMETRACKER_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$TIMETRACKER_ENV_FILE"
  set +a
fi

TIMETRACKER_VAR="${TIMETRACKER_VAR:-$TIMETRACKER_DEFAULT_VAR}"
install -d -m 0700 "$TIMETRACKER_VAR" "${TIMETRACKER_VAR}/uploads" "${TIMETRACKER_VAR}/backups" "${TIMETRACKER_VAR}/logos"
export PORT="${PORT:-18060}"
export UPLOAD_FOLDER="${UPLOAD_FOLDER:-${TIMETRACKER_VAR}/uploads}"
export BACKUP_FOLDER="${BACKUP_FOLDER:-${TIMETRACKER_VAR}/backups}"
export PATH="${TIMETRACKER_ROOT}/.venv/bin:${PATH}"
export PYTHONPATH="${TIMETRACKER_ROOT}/app${PYTHONPATH:+:${PYTHONPATH}}"

cd "${TIMETRACKER_ROOT}/app"
if [[ -f "${TIMETRACKER_ROOT}/app/docker/start-fixed.py" ]]; then
  exec "${TIMETRACKER_ROOT}/.venv/bin/python" "${TIMETRACKER_ROOT}/app/docker/start-fixed.py" "$@"
elif [[ -f "${TIMETRACKER_ROOT}/app/start.py" ]]; then
  exec "${TIMETRACKER_ROOT}/.venv/bin/python" "${TIMETRACKER_ROOT}/app/start.py" "$@"
fi
exec "${TIMETRACKER_ROOT}/.venv/bin/gunicorn" --bind "127.0.0.1:${PORT}" --worker-class eventlet --workers 1 "app:create_app()"
EOF
  chmod 0755 "${TIMETRACKER_ROOT}/bin/timetracker"
  ln -sf "${TIMETRACKER_ROOT}/bin/timetracker" /usr/local/bin/timetracker
  printf '%s\n' "$TIMETRACKER_VERSION" > "${TIMETRACKER_ROOT}/version.txt"
  msg_ok "Installed TimeTracker Launcher"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/timetracker.service
[Unit]
Description=TimeTracker Web Application
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${TIMETRACKER_ENV_FILE}
ExecStart=/usr/local/bin/timetracker
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q timetracker
  systemctl restart timetracker
  msg_ok "Created Systemd Service"

  msg_info "Waiting for TimeTracker /_ready"
  if ! timetracker_wait_for_health; then
    msg_error "TimeTracker failed /_ready probe within 180s"
    exit 1
  fi
  msg_ok "TimeTracker is healthy"

  motd_ssh
  customize
fi
