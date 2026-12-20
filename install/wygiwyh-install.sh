#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eitchtee/WYGIWYH

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

WYGIWYH_DEFAULT_HOST="127.0.0.1"
WYGIWYH_DEFAULT_PORT="18116"
WYGIWYH_DEFAULT_VERSION="0.28.0"
WYGIWYH_ROOT="/opt/wygiwyh"
WYGIWYH_ENV_FILE="${WYGIWYH_ROOT}/wygiwyh.env"
WYGIWYH_VAR_DIR="${WYGIWYH_ROOT}/var/wygiwyh"
WYGIWYH_CREDS_FILE="/root/wygiwyh-credentials.txt"
WYGIWYH_GITHUB_REPO="eitchtee/WYGIWYH"

wygiwyh_host_valid() {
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

wygiwyh_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

wygiwyh_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

wygiwyh_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WYGIWYH_ENV_FILE" ]] || return 1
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
  done < "$WYGIWYH_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

wygiwyh_env_host() {
  local val
  val="$(wygiwyh_env_value "WYGIWYH_HOST" || true)"
  if [[ -n "$val" ]] && wygiwyh_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${WYGIWYH_HOST:-$WYGIWYH_DEFAULT_HOST}"
  fi
}

wygiwyh_env_port() {
  local val
  val="$(wygiwyh_env_value "WYGIWYH_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${WYGIWYH_PORT:-$WYGIWYH_DEFAULT_PORT}"
  fi
}

wygiwyh_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

wygiwyh_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi "WYGIWYH" <<< "${body%$'\n'*}"
}

wygiwyh_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(wygiwyh_env_host)"
  port="$(wygiwyh_env_port)"
  probe_host="$(wygiwyh_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/login/"
  else
    probe_url="${probe_host}:${port}/login/"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if wygiwyh_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WYGIWYH_HOST="${WYGIWYH_HOST:-${var_wygiwyh_host:-$WYGIWYH_DEFAULT_HOST}}"
  WYGIWYH_PORT="${WYGIWYH_PORT:-${var_wygiwyh_port:-$WYGIWYH_DEFAULT_PORT}}"
  WYGIWYH_VERSION="${WYGIWYH_VERSION:-$WYGIWYH_DEFAULT_VERSION}"

  if ! wygiwyh_host_valid "$WYGIWYH_HOST"; then
    msg_error "Invalid WYGIWYH_HOST '${WYGIWYH_HOST}'"
    exit 1
  fi
  wygiwyh_port_valid "WYGIWYH_PORT" "$WYGIWYH_PORT" || exit 1
  if ! wygiwyh_version_valid "$WYGIWYH_VERSION"; then
    msg_error "Invalid WYGIWYH_VERSION '${WYGIWYH_VERSION}'"
    exit 1
  fi
  WYGIWYH_VERSION="${WYGIWYH_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    gettext \
    jq \
    libpq-dev \
    libpq5 \
    openssl \
    zstd
  msg_ok "Installed System Dependencies"

  wygiwyh_operator_node_options="${NODE_OPTIONS:-}"
  NODE_VERSION="22" setup_nodejs
  PYTHON_VERSION="3.14" setup_uv

  msg_info "Installing PostgreSQL 16"
  PG_VERSION="16" setup_postgresql
  msg_ok "Installed PostgreSQL 16"

  msg_info "Downloading WYGIWYH ${WYGIWYH_VERSION}"
  install -d -m 0755 "$WYGIWYH_ROOT" "${WYGIWYH_ROOT}/app" "${WYGIWYH_ROOT}/bin"
  install -d -m 0700 "$WYGIWYH_VAR_DIR" "${WYGIWYH_VAR_DIR}/attachments" "${WYGIWYH_VAR_DIR}/cache"
  tmp_tar="$(mktemp /tmp/wygiwyh.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${WYGIWYH_GITHUB_REPO}/archive/refs/tags/v${WYGIWYH_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${WYGIWYH_GITHUB_REPO}/archive/refs/tags/${WYGIWYH_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${WYGIWYH_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded WYGIWYH ${WYGIWYH_VERSION}"

  if [[ -d "${WYGIWYH_ROOT}/app/frontend" ]]; then
    msg_info "Building WYGIWYH Frontend"
    (
      cd "${WYGIWYH_ROOT}/app/frontend"
      wygiwyh_toks=()
      wygiwyh_rest="${wygiwyh_operator_node_options} "
      while [[ -n "${wygiwyh_rest// /}" ]]; do
        wygiwyh_rest="${wygiwyh_rest#"${wygiwyh_rest%%[! ]*}"}"
        [[ -n "$wygiwyh_rest" ]] || break
        wygiwyh_tok=""
        wygiwyh_i=0
        wygiwyh_len=${#wygiwyh_rest}
        while (( wygiwyh_i < wygiwyh_len )); do
          wygiwyh_ch="${wygiwyh_rest:wygiwyh_i:1}"
          case "$wygiwyh_ch" in
          '"')
            wygiwyh_tok+='"'
            ((wygiwyh_i+=1))
            while (( wygiwyh_i < wygiwyh_len )); do
              wygiwyh_inner="${wygiwyh_rest:wygiwyh_i:1}"
              if [[ "$wygiwyh_inner" == '"' ]]; then
                wygiwyh_tok+='"'
                ((wygiwyh_i+=1))
                break
              elif [[ "$wygiwyh_inner" == '\' ]] && (( wygiwyh_i + 1 < wygiwyh_len )); then
                wygiwyh_tok+="$wygiwyh_inner${wygiwyh_rest:wygiwyh_i+1:1}"
                ((wygiwyh_i+=2))
              else
                wygiwyh_tok+="$wygiwyh_inner"
                ((wygiwyh_i+=1))
              fi
            done
            ;;
          ' ')
            break
            ;;
          *)
            wygiwyh_tok+="$wygiwyh_ch"
            ((wygiwyh_i+=1))
            ;;
          esac
        done
        wygiwyh_rest="${wygiwyh_rest:wygiwyh_i}"
        wygiwyh_toks+=("$wygiwyh_tok")
      done
      wygiwyh_build_node_options=""
      wygiwyh_skip_heap_value=0
      for wygiwyh_tok in "${wygiwyh_toks[@]}"; do
        if [[ "$wygiwyh_skip_heap_value" == "1" ]]; then
          if [[ "$wygiwyh_tok" =~ ^[0-9]+$ ]]; then
            wygiwyh_skip_heap_value=0
            continue
          fi
          echo "ERROR: --max-old-space-size in NODE_OPTIONS requires a numeric value" >&2
          exit 1
        fi
        case "$wygiwyh_tok" in
        --max-old-space-size=*) ;;
        --max-old-space-size) wygiwyh_skip_heap_value=1 ;;
        *) wygiwyh_build_node_options="${wygiwyh_build_node_options:+${wygiwyh_build_node_options} }${wygiwyh_tok}" ;;
        esac
      done
      export NODE_OPTIONS="${wygiwyh_build_node_options:+${wygiwyh_build_node_options} }--max-old-space-size=768"
      $STD npm ci --no-audit --no-fund
      $STD npm run build
    )
    msg_ok "Built WYGIWYH Frontend"
  fi

  msg_info "Installing Python 3.14 Environment via uv"
  if [[ -f "${WYGIWYH_ROOT}/app/uv.lock" ]]; then
    (
      cd "${WYGIWYH_ROOT}/app"
      UV_PROJECT_ENVIRONMENT="${WYGIWYH_ROOT}/.venv" $STD uv sync --locked --no-dev --python 3.14
    )
  else
    $STD uv venv --python 3.14 "${WYGIWYH_ROOT}/.venv"
    $STD uv pip install --python "${WYGIWYH_ROOT}/.venv/bin/python" -r "${WYGIWYH_ROOT}/app/requirements.txt"
  fi
  if [[ -f "${WYGIWYH_ROOT}/app/app/WYGIWYH/settings.py" ]]; then
    sed -i 's|ATTACHMENT_MEDIA_ROOT\s*=.*|ATTACHMENT_MEDIA_ROOT = os.environ.get("WYGIWYH_ATTACHMENT_MEDIA_ROOT", os.path.join(BASE_DIR, "attachments"))|' \
      "${WYGIWYH_ROOT}/app/app/WYGIWYH/settings.py" || true
  fi
  if [[ -d "${WYGIWYH_ROOT}/app/app" ]]; then
    (
      cd "${WYGIWYH_ROOT}/app/app"
      "${WYGIWYH_ROOT}/.venv/bin/python" manage.py compilemessages >/dev/null 2>&1 || true
      SECRET_KEY="build-static-placeholder" "${WYGIWYH_ROOT}/.venv/bin/python" manage.py collectstatic --noinput >/dev/null 2>&1 || true
    )
  fi
  msg_ok "Installed Python Environment"

  msg_info "Seeding WYGIWYH Secrets and PostgreSQL Database"
  if [[ -s "$WYGIWYH_ENV_FILE" ]]; then
    chmod 600 "$WYGIWYH_ENV_FILE"
    msg_ok "Existing ${WYGIWYH_ENV_FILE} preserved; secrets not regenerated"
  else
    secret_key="$(openssl rand -hex 32)"
    sql_pass="$(openssl rand -hex 24)"
    admin_pass="$(openssl rand -base64 18 | tr -d '/+=')"
    (
      umask 077
      : >"$WYGIWYH_CREDS_FILE"
    )
    PG_DB_NAME="wygiwyh" PG_DB_USER="wygiwyh" PG_DB_PASS="$sql_pass" PG_DB_CREDS_FILE="$WYGIWYH_CREDS_FILE" setup_postgresql_db
    chmod 600 "$WYGIWYH_CREDS_FILE"
    (
      umask 077
      cat >"$WYGIWYH_ENV_FILE" <<EOF
WYGIWYH_HOST=${WYGIWYH_HOST}
WYGIWYH_PORT=${WYGIWYH_PORT}
WYGIWYH_VAR=${WYGIWYH_VAR_DIR}
WYGIWYH_ATTACHMENT_MEDIA_ROOT=${WYGIWYH_VAR_DIR}/attachments
IMPORT_TEMP_ROOT=${WYGIWYH_VAR_DIR}/import-temp
SECRET_KEY=${secret_key}
SQL_ENGINE=django.db.backends.postgresql
SQL_DATABASE=wygiwyh
SQL_USER=wygiwyh
SQL_PASSWORD=${sql_pass}
SQL_HOST=127.0.0.1
SQL_PORT=5432
ADMIN_EMAIL=admin@wygiwyh.local
ADMIN_PASSWORD=${admin_pass}
DJANGO_ALLOWED_HOSTS="127.0.0.1 localhost"
URL=${var_wygiwyh_url:-http://127.0.0.1:${WYGIWYH_PORT}}
HTTPS_ENABLED=false
DEBUG=false
EOF
    )
    chmod 600 "$WYGIWYH_ENV_FILE"
    cat >>"$WYGIWYH_CREDS_FILE" <<EOF
ADMIN_EMAIL=admin@wygiwyh.local
ADMIN_PASSWORD=${admin_pass}
ENV_FILE=${WYGIWYH_ENV_FILE}
EOF
    chmod 600 "$WYGIWYH_CREDS_FILE"
    msg_ok "Seeded ${WYGIWYH_ENV_FILE} and PostgreSQL database"
  fi

  msg_info "Installing WYGIWYH Launcher"
  cat >"${WYGIWYH_ROOT}/bin/wygiwyh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
WYGIWYH_ROOT="${WYGIWYH_ROOT}"
WYGIWYH_ENV_FILE="${WYGIWYH_ENV_FILE}"
WYGIWYH_DEFAULT_VAR="${WYGIWYH_VAR_DIR}"
EOF
  cat >>"${WYGIWYH_ROOT}/bin/wygiwyh" <<'EOF'
if [[ -r "$WYGIWYH_ENV_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    export "${key}=${val}"
  done < "$WYGIWYH_ENV_FILE"
fi

WYGIWYH_VAR="${WYGIWYH_VAR:-$WYGIWYH_DEFAULT_VAR}"
WYGIWYH_HOST="${WYGIWYH_HOST:-127.0.0.1}"
WYGIWYH_PORT="${WYGIWYH_PORT:-18116}"
export WYGIWYH_ATTACHMENT_MEDIA_ROOT="${WYGIWYH_ATTACHMENT_MEDIA_ROOT:-${WYGIWYH_VAR}/attachments}"
export IMPORT_TEMP_ROOT="${IMPORT_TEMP_ROOT:-${WYGIWYH_VAR}/import-temp}"
install -d -m 0700 "$WYGIWYH_VAR" "$WYGIWYH_ATTACHMENT_MEDIA_ROOT" "${WYGIWYH_VAR}/cache" "$IMPORT_TEMP_ROOT"

PY="${WYGIWYH_ROOT}/.venv/bin/python"
cd "${WYGIWYH_ROOT}/app/app"
"$PY" manage.py migrate --noinput
"$PY" manage.py setup_users || true
"$PY" manage.py setup_oauth || true
"$PY" manage.py procrastinate defer check_for_updates || true

"$PY" manage.py procrastinate worker &
worker_pid=$!
trap 'kill "$worker_pid" 2>/dev/null || true' EXIT INT TERM

exec "${WYGIWYH_ROOT}/.venv/bin/gunicorn" WYGIWYH.wsgi:application \
  --bind "${WYGIWYH_HOST}:${WYGIWYH_PORT}" \
  --workers "${WEB_CONCURRENCY:-2}" \
  --threads "${WEB_THREADS:-2}" \
  --timeout 600
EOF
  chmod 0755 "${WYGIWYH_ROOT}/bin/wygiwyh"
  ln -sf "${WYGIWYH_ROOT}/bin/wygiwyh" /usr/local/bin/wygiwyh
  printf '%s\n' "$WYGIWYH_VERSION" > "${WYGIWYH_ROOT}/version.txt"
  msg_ok "Installed WYGIWYH Launcher"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/wygiwyh.service
[Unit]
Description=WYGIWYH Personal Finance Tracker
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${WYGIWYH_ENV_FILE}
ExecStart=/usr/local/bin/wygiwyh
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q wygiwyh
  systemctl restart wygiwyh
  msg_ok "Created Systemd Service"

  msg_info "Waiting for WYGIWYH /login/"
  if ! wygiwyh_wait_for_health; then
    msg_error "WYGIWYH failed /login/ probe within 180s"
    exit 1
  fi
  msg_ok "WYGIWYH is healthy"

  motd_ssh
  customize
fi
