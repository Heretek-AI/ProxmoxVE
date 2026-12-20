#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.com/esaqa/psono/psono-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

PSONO_DEFAULT_HOST="127.0.0.1"
PSONO_DEFAULT_PORT="18115"
PSONO_DEFAULT_VERSION="7.5.16"
PSONO_ROOT="/opt/psono"
PSONO_HOME_DIR="$PSONO_ROOT"
PSONO_ENV_FILE="${PSONO_ROOT}/psono.env"
PSONO_SETTINGS_FILE="${PSONO_ROOT}/.psono_server/settings.yaml"
PSONO_CREDS_FILE="/root/psono-credentials.txt"
PSONO_GITLAB_PROJECT="esaqa%2Fpsono%2Fpsono-server"

psono_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  if [[ "$host" == "localhost" || "$host" == "0.0.0.0" ]]; then
    return 0
  fi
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

psono_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

psono_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

psono_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$PSONO_ENV_FILE" ]] || return 1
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
  done < "$PSONO_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

psono_env_host() {
  local val
  val="$(psono_env_value "PSONO_HOST" || true)"
  if [[ -n "$val" && ! "$val" =~ [[:space:]] ]]; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${PSONO_HOST:-$PSONO_DEFAULT_HOST}"
  fi
}

psono_env_port() {
  local val
  val="$(psono_env_value "PSONO_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${PSONO_PORT:-$PSONO_DEFAULT_PORT}"
  fi
}

psono_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    ::1) printf '[::1]\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

psono_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qiE '"db_read".*true|"healthy".*true' <<< "${body%$'\n'*}"
}

psono_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(psono_env_host)"
  port="$(psono_env_port)"
  probe_host="$(psono_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" || "$probe_host" == "[::1]" ]]; then
    probe_url="http://${probe_host}:${port}/healthcheck/"
  else
    probe_url="${probe_host}:${port}/healthcheck/"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if psono_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

psono_seed_settings() {
  local sample="$1" target="$2" host_url="$3"
  mkdir -p -- "$(dirname -- "$target")" || return 1
  chmod 700 -- "$(dirname -- "$target")" || return 1
  if [[ -s "$target" ]]; then
    chmod 600 -- "$target"
    return 0
  fi
  (
    umask 077
    if [[ -s "$sample" ]]; then
      cp -- "$sample" "$target"
    else
      cat >"$target" <<EOF
HOST_URL: '${host_url}'
ALLOWED_DOMAINS: ['*']
DEBUG: false
EOF
    fi
  ) || return 1
  chmod 600 -- "$target"
  sed -i \
    -e "s|^HOST_URL:.*|HOST_URL: '${host_url}'|" \
    -e "s|^ALLOWED_DOMAINS:.*|ALLOWED_DOMAINS: ['*']|" \
    "$target"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  PSONO_HOST="${PSONO_HOST:-${var_psono_host:-$PSONO_DEFAULT_HOST}}"
  PSONO_PORT="${PSONO_PORT:-${var_psono_port:-$PSONO_DEFAULT_PORT}}"
  PSONO_VERSION="${PSONO_VERSION:-$PSONO_DEFAULT_VERSION}"

  if ! psono_host_valid "$PSONO_HOST"; then
    msg_error "Invalid PSONO_HOST '${PSONO_HOST}'"
    exit 1
  fi
  psono_port_valid "PSONO_PORT" "$PSONO_PORT" || exit 1
  if ! psono_version_valid "$PSONO_VERSION"; then
    msg_error "Invalid PSONO_VERSION '${PSONO_VERSION}'"
    exit 1
  fi
  PSONO_VERSION="${PSONO_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    build-essential \
    ca-certificates \
    curl \
    jq \
    libffi-dev \
    libpq-dev \
    libssl-dev \
    libyaml-dev \
    openssl \
    zstd
  msg_ok "Installed System Dependencies"

  msg_info "Installing CPython 3.14 via uv"
  PYTHON_VERSION="3.14" setup_uv
  psono_python_bin="$(uv python find 3.14 2>/dev/null || true)"
  if [[ -z "$psono_python_bin" || ! -x "$psono_python_bin" ]]; then
    msg_error "CPython 3.14 not found after setup_uv"
    exit 1
  fi
  ln -sf "$psono_python_bin" /usr/local/bin/python3.14
  msg_ok "Installed CPython 3.14"

  msg_info "Installing PostgreSQL 16"
  PG_VERSION="16" setup_postgresql
  msg_ok "Installed PostgreSQL 16"

  msg_info "Downloading Psono Server ${PSONO_VERSION}"
  install -d -m 0755 "$PSONO_ROOT" "${PSONO_ROOT}/app" "${PSONO_ROOT}/bin"
  tmp_tar="$(mktemp /tmp/psono.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://gitlab.com/esaqa/psono/psono-server/-/archive/v${PSONO_VERSION}/psono-server-v${PSONO_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://gitlab.com/esaqa/psono/psono-server/-/archive/${PSONO_VERSION}/psono-server-${PSONO_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${PSONO_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded Psono Server ${PSONO_VERSION}"

  msg_info "Creating Python 3.14 Virtual Environment"
  req_args=("-r" "${PSONO_ROOT}/app/requirements.txt")
  [[ -f "${PSONO_ROOT}/app/requirements-amd64.txt" ]] && req_args+=("-r" "${PSONO_ROOT}/app/requirements-amd64.txt")
  $STD uv venv --python 3.14 "${PSONO_ROOT}/.venv"
  $STD uv pip install --python "${PSONO_ROOT}/.venv/bin/python" "${req_args[@]}"
  msg_ok "Installed Python Dependencies"

  msg_info "Seeding Psono Secrets, Settings, and PostgreSQL Database"
  chmod 700 "$PSONO_ROOT"
  if [[ -s "$PSONO_ENV_FILE" ]]; then
    chmod 600 "$PSONO_ENV_FILE"
    msg_ok "Existing ${PSONO_ENV_FILE} preserved; secrets not regenerated"
  else
    psono_db_password="$(openssl rand -hex 32)"
    psono_secret_key="$(openssl rand -hex 32)"
    psono_activation_secret="$(openssl rand -hex 32)"
    psono_db_secret="$(openssl rand -hex 32)"
    psono_email_salt="$("${PSONO_ROOT}/.venv/bin/python" -c 'import bcrypt; print(bcrypt.gensalt().decode())')"
    psono_key_lines="$("${PSONO_ROOT}/.venv/bin/python" -c 'from nacl.public import PrivateKey; import nacl.encoding; box = PrivateKey.generate(); print(box.encode(encoder=nacl.encoding.HexEncoder).decode()); print(box.public_key.encode(encoder=nacl.encoding.HexEncoder).decode())')"
    psono_private_key="$(printf '%s\n' "$psono_key_lines" | sed -n '1p')"
    psono_public_key="$(printf '%s\n' "$psono_key_lines" | sed -n '2p')"

    (
      umask 077
      : >"$PSONO_CREDS_FILE"
    )
    PG_DB_NAME="psono" PG_DB_USER="psono" PG_DB_PASS="$psono_db_password" PG_DB_EXTENSIONS="pgcrypto,ltree" PG_DB_CREDS_FILE="$PSONO_CREDS_FILE" setup_postgresql_db
    chmod 600 "$PSONO_CREDS_FILE"
    psono_database_url="postgresql://psono:${psono_db_password}@127.0.0.1:5432/psono"

    (
      umask 077
      {
        printf 'PSONO_HOME=%s\n' "$PSONO_HOME_DIR"
        printf 'PSONO_HOST=%s\n' "$PSONO_HOST"
        printf 'PSONO_PORT=%s\n' "$PSONO_PORT"
        printf 'PSONO_DATABASE_URL=%s\n' "$psono_database_url"
        printf 'PSONO_SECRET_KEY=%s\n' "$psono_secret_key"
        printf 'PSONO_ACTIVATION_LINK_SECRET=%s\n' "$psono_activation_secret"
        printf 'PSONO_DB_SECRET=%s\n' "$psono_db_secret"
        printf 'PSONO_EMAIL_SECRET_SALT=%s\n' "$psono_email_salt"
        printf 'PSONO_PRIVATE_KEY=%s\n' "$psono_private_key"
        printf 'PSONO_PUBLIC_KEY=%s\n' "$psono_public_key"
        printf 'PSONO_HEALTHCHECK_TIME_SYNC_ENABLED=false\n'
      } >"$PSONO_ENV_FILE"
    )
    chmod 600 "$PSONO_ENV_FILE"

    (
      umask 077
      {
        printf '# Psono operator credentials (generated at install time, mode 0600).\n'
        printf 'PSONO_DATABASE_URL=%s\n' "$psono_database_url"
        printf 'PSONO_ENV_FILE=%s\n' "$PSONO_ENV_FILE"
      } >>"$PSONO_CREDS_FILE"
    )
    chmod 600 "$PSONO_CREDS_FILE"
    msg_ok "Seeded ${PSONO_ENV_FILE} and PostgreSQL database"
  fi

  psono_public_scheme="${PSONO_PUBLIC_SCHEME:-http}"
  case "$psono_public_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PSONO_PUBLIC_SCHEME: ${psono_public_scheme} (expected http or https)"
    exit 1
    ;;
  esac
  psono_seed_settings "${PSONO_ROOT}/app/configs/mainconfig/settings.yaml" "$PSONO_SETTINGS_FILE" "${psono_public_scheme}://$(psono_probe_host "$PSONO_HOST"):${PSONO_PORT}"

  msg_info "Installing Psono Launcher"
  cat >"${PSONO_ROOT}/bin/psono" <<EOF
#!/usr/bin/env bash
set -euo pipefail
PSONO_ROOT="${PSONO_ROOT}"
PSONO_ENV_FILE="${PSONO_ENV_FILE}"
EOF
  cat >>"${PSONO_ROOT}/bin/psono" <<'EOF'
if [[ -r "$PSONO_ENV_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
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
  done < "$PSONO_ENV_FILE"
fi
export HOME="${PSONO_HOME:-$PSONO_ROOT}"
export DJANGO_SETTINGS_MODULE="${DJANGO_SETTINGS_MODULE:-psono.settings}"
export PYTHONPATH="${PSONO_ROOT}/app/psono:${PYTHONPATH:-}"
VENV_PY="${PSONO_ROOT}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  echo "ERROR: missing Psono Python runtime at $VENV_PY" >&2
  exit 1
fi
cd "${PSONO_ROOT}/app/psono"
cmd="${1:-start}"
shift || true
case "$cmd" in
  start)
    exec "${PSONO_ROOT}/.venv/bin/daphne" -b "${PSONO_HOST:-127.0.0.1}" -p "${PSONO_PORT:-18115}" asgi:application
    ;;
  migrate)
    "$VENV_PY" manage.py migrate --noinput
    ;;
  manage)
    exec "$VENV_PY" manage.py "$@"
    ;;
  *)
    echo "Usage: psono {start|migrate|manage [args...]}" >&2
    exit 2
    ;;
esac
EOF
  chmod 0755 "${PSONO_ROOT}/bin/psono"
  ln -sf "${PSONO_ROOT}/bin/psono" /usr/local/bin/psono
  /usr/local/bin/psono migrate
  printf '%s\n' "$PSONO_VERSION" > "${PSONO_ROOT}/version.txt"
  msg_ok "Installed Psono Launcher and ran initial migrations"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/psono.service
[Unit]
Description=Psono Server (Daphne ASGI)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
ExecStart=/usr/local/bin/psono start
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q psono
  systemctl restart psono
  msg_ok "Created Systemd Service"

  msg_info "Waiting for Psono /healthcheck/"
  if ! psono_wait_for_health; then
    msg_error "Psono failed /healthcheck/ probe within 120s"
    exit 1
  fi
  msg_ok "Psono is healthy"

  motd_ssh
  customize
fi
