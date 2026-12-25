#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.tryton.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

TRYTON_DEFAULT_HOST="127.0.0.1"
TRYTON_DEFAULT_PORT="18062"
TRYTON_DEFAULT_VERSION="8.2.5"
TRYTON_DEFAULT_SAO_VERSION="8.2.4"
TRYTON_ROOT="/opt/tryton"
TRYTON_ENV_FILE="${TRYTON_ROOT}/tryton.env"
TRYTON_CONFIG_FILE="${TRYTON_ROOT}/etc/trytond/trytond.conf"
TRYTON_PASS_FILE="${TRYTON_ROOT}/tryton-admin.pass"
TRYTON_VAR_DIR="${TRYTON_ROOT}/var/trytond/db"
TRYTON_DB_CREDS_FILE="/root/tryton-db-credentials.txt"

tryton_bind_valid() {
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

tryton_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

tryton_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

tryton_config_listen() {
  [[ -r "$TRYTON_CONFIG_FILE" ]] || return 1
  awk '
    /^\[web\]/ { in_web=1; next }
    /^\[/ { in_web=0 }
    in_web && /^[[:space:]]*listen[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      gsub(/[[:space:]]+$/, "")
      print
      exit
    }
  ' "$TRYTON_CONFIG_FILE"
}

tryton_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

tryton_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" =~ ^[23][0-9]{2}$ ]]
}

tryton_wait_for_health() {
  local listen host port probe_host probe_url deadline
  listen="$(tryton_config_listen || true)"
  host="${listen%:*}"
  port="${listen##*:}"
  [[ -n "$host" ]] && tryton_bind_valid "$host" || host="${TRYTON_HOST:-$TRYTON_DEFAULT_HOST}"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || port="${TRYTON_PORT:-$TRYTON_DEFAULT_PORT}"
  probe_host="$(tryton_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if tryton_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  TRYTON_HOST="${TRYTON_HOST:-${var_tryton_host:-$TRYTON_DEFAULT_HOST}}"
  TRYTON_PORT="${TRYTON_PORT:-${var_tryton_port:-$TRYTON_DEFAULT_PORT}}"
  TRYTON_VERSION="${TRYTON_VERSION:-$TRYTON_DEFAULT_VERSION}"

  if ! tryton_bind_valid "$TRYTON_HOST"; then
    msg_error "Invalid TRYTON_HOST '${TRYTON_HOST}'"
    exit 1
  fi
  tryton_port_valid "TRYTON_PORT" "$TRYTON_PORT" || exit 1
  if ! tryton_version_valid "$TRYTON_VERSION"; then
    msg_error "Invalid TRYTON_VERSION '${TRYTON_VERSION}'"
    exit 1
  fi
  TRYTON_SERIES="${TRYTON_VERSION%.*}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    jq \
    libpq-dev \
    libpq5 \
    libxmlsec1 \
    openssl \
    xmlsec1 \
    zstd
  msg_ok "Installed System Dependencies"

  NODE_VERSION="22" setup_nodejs
  PYTHON_VERSION="3.13" setup_uv

  msg_info "Installing PostgreSQL 16"
  PG_VERSION="16" setup_postgresql
  msg_ok "Installed PostgreSQL 16"

  msg_info "Installing Tryton ${TRYTON_VERSION} and Sao Web Client"
  install -d -m 0755 "$TRYTON_ROOT" "${TRYTON_ROOT}/sao"
  install -d -m 0700 "${TRYTON_ROOT}/etc/trytond" "$TRYTON_VAR_DIR"

  tmp_sao="$(mktemp /tmp/tryton-sao.XXXXXX.tgz)"
  sao_ver="$TRYTON_DEFAULT_SAO_VERSION"
  latest_sao="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://downloads.tryton.org/${TRYTON_SERIES}/" 2>/dev/null |
    grep -oE "tryton-sao-${TRYTON_SERIES}\.[0-9]+\.tgz" | sort -V | tail -n1 || true)"
  if [[ -n "$latest_sao" ]]; then
    sao_ver="${latest_sao#tryton-sao-}"
    sao_ver="${sao_ver%.tgz}"
  fi
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://downloads.tryton.org/${TRYTON_SERIES}/tryton-sao-${sao_ver}.tgz" -o "$tmp_sao" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://downloads.tryton.org/8.2/tryton-sao-${TRYTON_DEFAULT_SAO_VERSION}.tgz" -o "$tmp_sao"
  fi
  tar -xzf "$tmp_sao" -C "${TRYTON_ROOT}/sao" --strip-components=1
  rm -f "$tmp_sao"
  if [[ -f "${TRYTON_ROOT}/sao/package.json" ]]; then
    (cd "${TRYTON_ROOT}/sao" && $STD npm install --legacy-peer-deps --omit=dev --no-audit --no-fund) || true
  fi

  $STD uv venv --python 3.13 "${TRYTON_ROOT}/.venv"
  $STD uv pip install --python "${TRYTON_ROOT}/.venv/bin/python" \
    "trytond[postgresql]==${TRYTON_VERSION}" \
    "trytond-company==${TRYTON_SERIES}.*" \
    "trytond-country==${TRYTON_SERIES}.*" \
    "trytond-currency==${TRYTON_SERIES}.*" \
    "trytond-party==${TRYTON_SERIES}.*" \
    "trytond-product==${TRYTON_SERIES}.*" \
    "trytond-account==${TRYTON_SERIES}.*" \
    "trytond-account-invoice==${TRYTON_SERIES}.*" \
    "trytond-sale==${TRYTON_SERIES}.*" \
    "trytond-purchase==${TRYTON_SERIES}.*" \
    "trytond-stock==${TRYTON_SERIES}.*" \
    "trytond-project==${TRYTON_SERIES}.*" \
    "trytond-production==${TRYTON_SERIES}.*"

  for cmd in trytond trytond-admin trytond-cron trytond-worker; do
    [[ -x "${TRYTON_ROOT}/.venv/bin/${cmd}" ]] && ln -sf "${TRYTON_ROOT}/.venv/bin/${cmd}" "/usr/local/bin/${cmd}"
  done
  msg_ok "Installed Tryton ${TRYTON_VERSION}"

  msg_info "Seeding Tryton Configuration, Secrets, and Database"
  tryton_db_initialized_marker="${TRYTON_ROOT}/.db-initialized"
  if [[ -s "$TRYTON_CONFIG_FILE" ]]; then
    chmod 600 "$TRYTON_CONFIG_FILE"
    if [[ ! -s "$TRYTON_ENV_FILE" ]]; then
      (
        umask 077
        cat >"$TRYTON_ENV_FILE" <<EOF
TRYTON_CONFIG_FILE=${TRYTON_CONFIG_FILE}
EOF
      )
    fi
    chmod 600 "$TRYTON_ENV_FILE"
    pass_recreated=0
    if [[ ! -s "$TRYTON_PASS_FILE" ]]; then
      admin_pass="$(openssl rand -hex 20)"
      (
        umask 077
        printf '%s\n' "$admin_pass" >"$TRYTON_PASS_FILE"
      )
      pass_recreated=1
    fi
    chmod 600 "$TRYTON_PASS_FILE"
    if [[ ! -f "$tryton_db_initialized_marker" || "$pass_recreated" == "1" ]]; then
      admin_args=(-c "$TRYTON_CONFIG_FILE" -d tryton --all --administrator --email admin@example.com)
      if [[ "$pass_recreated" == "1" ]]; then
        admin_args+=(--password)
      fi
      TRYTONPASSFILE="$TRYTON_PASS_FILE" /usr/local/bin/trytond-admin "${admin_args[@]}" >/dev/null
      (
        umask 077
        : >"$tryton_db_initialized_marker"
      )
    fi
    chmod 600 "$tryton_db_initialized_marker"
    msg_ok "Existing Tryton configuration preserved; database initialization verified"
  else
    db_pass="$(openssl rand -hex 24)"
    admin_pass="$(openssl rand -hex 20)"
    if [[ ! -s "$TRYTON_DB_CREDS_FILE" ]]; then
      (
        umask 077
        : >"$TRYTON_DB_CREDS_FILE"
      )
    fi
    PG_DB_NAME="tryton" PG_DB_USER="tryton" PG_DB_PASS="$db_pass" PG_DB_CREDS_FILE="$TRYTON_DB_CREDS_FILE" setup_postgresql_db
    chmod 600 "$TRYTON_DB_CREDS_FILE"

    (
      umask 077
      cat >"$TRYTON_CONFIG_FILE" <<EOF
[web]
listen = ${TRYTON_HOST}:${TRYTON_PORT}
root = ${TRYTON_ROOT}/sao

[database]
uri = postgresql://tryton:${db_pass}@127.0.0.1:5432/tryton
path = ${TRYTON_VAR_DIR}
language = en
EOF
    )
    chmod 600 "$TRYTON_CONFIG_FILE"

    if [[ ! -s "$TRYTON_PASS_FILE" ]]; then
      (
        umask 077
        printf '%s\n' "$admin_pass" >"$TRYTON_PASS_FILE"
      )
    fi
    chmod 600 "$TRYTON_PASS_FILE"

    if [[ ! -s "$TRYTON_ENV_FILE" ]]; then
      (
        umask 077
        cat >"$TRYTON_ENV_FILE" <<EOF
TRYTON_CONFIG_FILE=${TRYTON_CONFIG_FILE}
EOF
      )
    fi
    chmod 600 "$TRYTON_ENV_FILE"

    TRYTONPASSFILE="$TRYTON_PASS_FILE" /usr/local/bin/trytond-admin \
      -c "$TRYTON_CONFIG_FILE" -d tryton --all --email admin@example.com >/dev/null
    (
      umask 077
      : >"$tryton_db_initialized_marker"
    )
    chmod 600 "$tryton_db_initialized_marker"
    msg_ok "Seeded Tryton Configuration and Database"
  fi
  printf '%s\n' "$TRYTON_VERSION" > "${TRYTON_ROOT}/version.txt"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/tryton.service
[Unit]
Description=Tryton ERP Server
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${TRYTON_ENV_FILE}
ExecStart=/usr/local/bin/trytond -c ${TRYTON_CONFIG_FILE}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q tryton
  systemctl restart tryton
  msg_ok "Created Systemd Service"

  msg_info "Waiting for Tryton Web Client"
  if ! tryton_wait_for_health; then
    msg_error "Tryton failed GET / probe within 120s"
    exit 1
  fi
  msg_ok "Tryton is healthy"

  motd_ssh
  customize
fi
