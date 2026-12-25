#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCTI-Platform/opencti

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

OPENCTI_DEFAULT_PORT="18143"
OPENCTI_DEFAULT_VERSION="7.261215.0"
OPENCTI_ROOT="/opt/opencti"
OPENCTI_ENV_FILE="${OPENCTI_ROOT}/opencti.env"
OPENCTI_VAR_DIR="${OPENCTI_ROOT}/var/opencti"
OPENCTI_CREDS_FILE="/root/opencti-credentials.txt"
OPENCTI_ADMIN_EMAIL_DEFAULT="admin@opencti.local"
OPENCTI_GITHUB_REPO="OpenCTI-Platform/opencti"
SILO_VERSION="RELEASE.2026-12-16T00-00-00Z"
SILO_DEB_SHA256="6a2454ed0c9b58fba15aac8967d56c140aafaa81f05c4a9dcd2fb2f4e49b8b40"

opencti_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

opencti_base_url_valid() {
  local url="$1"
  [[ "$url" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || return 1
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    local p="${BASH_REMATCH[1]}"
    (( ${#p} <= 5 && 10#$p >= 1 && 10#$p <= 65535 )) || return 1
  fi
  return 0
}

opencti_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

opencti_env_value() {
  local key="$1"
  local line
  [[ -r "$OPENCTI_ENV_FILE" ]] || return 1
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
    printf '%s\n' "$val"
    return 0
  done < "$OPENCTI_ENV_FILE"
  return 1
}

opencti_env_port() {
  local val
  val="$(opencti_env_value "APP__PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${OPENCTI_PORT:-$OPENCTI_DEFAULT_PORT}"
  fi
}

opencti_seed_env() {
  install -d -m 0700 "$(dirname "$OPENCTI_ENV_FILE")" "$OPENCTI_VAR_DIR" "${OPENCTI_VAR_DIR}/logs" "${OPENCTI_VAR_DIR}/telemetry"
  if [[ -f "$OPENCTI_ENV_FILE" ]]; then
    chmod 600 "$OPENCTI_ENV_FILE"
    msg_ok "Existing ${OPENCTI_ENV_FILE} preserved"
    return 0
  fi

  local admin_pw admin_tok enc_key health_key redis_pw rabbit_pw minio_pw
  admin_pw="$(openssl rand -base64 24 | tr -d '/+=')"
  admin_tok="$(cat /proc/sys/kernel/random/uuid)"
  enc_key="$(openssl rand -base64 36 | tr -d '\n')"
  health_key="$(openssl rand -hex 32)"
  redis_pw="$(openssl rand -hex 32)"
  rabbit_pw="$(openssl rand -hex 32)"
  minio_pw="$(openssl rand -hex 32)"

  (
    umask 077
    cat >"$OPENCTI_ENV_FILE" <<EOF
OPENCTI_VAR=${OPENCTI_VAR_DIR}
APP__PORT=${OPENCTI_PORT}
APP__BASE_URL=${OPENCTI_BASE_URL}
APP__ADMIN__EMAIL=${OPENCTI_ADMIN_EMAIL_DEFAULT}
APP__ADMIN__PASSWORD=${admin_pw}
APP__ADMIN__TOKEN=${admin_tok}
APP__ENCRYPTION_KEY=${enc_key}
APP__HEALTH_ACCESS_KEY=${health_key}
OPENCTI_URL=http://127.0.0.1:${OPENCTI_PORT}
OPENCTI_TOKEN=${admin_tok}
REDIS__HOSTNAME=127.0.0.1
REDIS__PORT=6379
REDIS__PASSWORD=${redis_pw}
ELASTICSEARCH__URL=http://127.0.0.1:9200
RABBITMQ__HOSTNAME=127.0.0.1
RABBITMQ__PORT=5672
RABBITMQ__PORT_MANAGEMENT=15672
RABBITMQ__MANAGEMENT_SSL=false
RABBITMQ__USERNAME=opencti
RABBITMQ__PASSWORD=${rabbit_pw}
MINIO__ENDPOINT=127.0.0.1
MINIO__PORT=9000
MINIO__USE_SSL=false
MINIO__ACCESS_KEY=opencti
MINIO__SECRET_KEY=${minio_pw}
SMTP__ENABLED=false
EOF
  )
  chmod 600 "$OPENCTI_ENV_FILE"

  install -d -m 0700 "$(dirname "$OPENCTI_CREDS_FILE")"
  cat >"$OPENCTI_CREDS_FILE" <<EOF
OpenCTI Admin Credentials (generated into $(basename "$OPENCTI_ENV_FILE"))
Email: ${OPENCTI_ADMIN_EMAIL_DEFAULT}
Password: ${admin_pw}
Env File: ${OPENCTI_ENV_FILE}
EOF
  chmod 600 "$OPENCTI_CREDS_FILE"
  msg_ok "Seeded ${OPENCTI_ENV_FILE} and ${OPENCTI_CREDS_FILE}"
}

opencti_health_once() {
  local port="$1"
  local key body code
  key="$(opencti_env_value "APP__HEALTH_ACCESS_KEY" || true)"
  local url="http://127.0.0.1:${port}/health"
  [[ -n "$key" ]] && url="http://127.0.0.1:${port}/health?health_access_key=${key}"
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qiE '"status"\s*:\s*"success"|ok' <<< "${body%$'\n'*}"
}

opencti_wait_for_health() {
  local port deadline
  port="$(opencti_env_port)"
  OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS="${OPENCTI_HEALTH_TIMEOUT_SECS:-240}"
  [[ "$OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS" =~ ^[0-9]{1,9}$ ]] && (( 10#$OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS > 0 )) || OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS=240
  deadline=$((SECONDS + 10#$OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS))
  while (( SECONDS < deadline )); do
    if opencti_health_once "$port"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  OPENCTI_PORT="${OPENCTI_PORT:-${var_opencti_port:-$OPENCTI_DEFAULT_PORT}}"
  OPENCTI_BASE_URL="${OPENCTI_BASE_URL:-${var_opencti_base_url:-http://127.0.0.1:${OPENCTI_PORT}}}"
  OPENCTI_VERSION="${OPENCTI_VERSION:-$OPENCTI_DEFAULT_VERSION}"
  ES_HEAP="${ES_HEAP:-2g}"

  opencti_port_valid "OPENCTI_PORT" "$OPENCTI_PORT" || exit 1
  if ! opencti_base_url_valid "$OPENCTI_BASE_URL"; then
    msg_error "Invalid OPENCTI_BASE_URL '${OPENCTI_BASE_URL}'"
    exit 1
  fi
  if ! opencti_version_valid "$OPENCTI_VERSION"; then
    msg_error "Invalid OPENCTI_VERSION '${OPENCTI_VERSION}'"
    exit 1
  fi
  OPENCTI_VERSION="${OPENCTI_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    build-essential \
    ca-certificates \
    curl \
    gnupg \
    jq \
    libpython3.13 \
    openssl \
    python3.13 \
    python3.13-dev \
    rabbitmq-server \
    redis-server \
    zstd
  msg_ok "Installed System Dependencies"

  NODE_VERSION="24" setup_nodejs
  PYTHON_VERSION="3.13" setup_uv

  msg_info "Seeding OpenCTI Secrets and Environment"
  opencti_seed_env
  REDIS_PW="$(opencti_env_value "REDIS__PASSWORD")"
  RABBIT_PW="$(opencti_env_value "RABBITMQ__PASSWORD")"
  MINIO_ACCESS="$(opencti_env_value "MINIO__ACCESS_KEY")"
  MINIO_SECRET="$(opencti_env_value "MINIO__SECRET_KEY")"

  msg_info "Installing Elasticsearch 8.x"
  setup_deb822_repo \
    "elasticsearch" \
    "https://artifacts.elastic.co/GPG-KEY-elasticsearch" \
    "https://artifacts.elastic.co/packages/8.x/apt" \
    "stable" \
    "main"
  $STD apt update
  $STD apt install -y elasticsearch
  install -d -m 0755 /etc/elasticsearch/jvm.options.d
  cat >/etc/elasticsearch/elasticsearch.yml <<'EOF'
cluster.name: opencti
node.name: node-1
network.host: 127.0.0.1
http.port: 9200
discovery.type: single-node
xpack.security.enabled: false
xpack.security.transport.ssl.enabled: false
xpack.security.http.ssl.enabled: false
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
EOF
  cat >/etc/elasticsearch/jvm.options.d/heap.options <<EOF
-Xms${ES_HEAP}
-Xmx${ES_HEAP}
EOF
  chmod 0644 /etc/elasticsearch/elasticsearch.yml /etc/elasticsearch/jvm.options.d/heap.options
  systemctl enable -q --now elasticsearch
  es_deadline=$((SECONDS + 120))
  until curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:9200/_cluster/health" >/dev/null 2>&1; do
    if (( SECONDS >= es_deadline )); then
      msg_error "Elasticsearch failed to start within 120s"
      exit 1
    fi
    sleep 2
  done
  msg_ok "Configured Elasticsearch 8.x"

  msg_info "Configuring Redis and RabbitMQ"
  cat >/etc/redis/redis.conf.d-opencti.conf <<EOF
bind 127.0.0.1
port 6379
requirepass ${REDIS_PW}
EOF
  if ! grep -q "redis.conf.d-opencti.conf" /etc/redis/redis.conf 2>/dev/null; then
    printf '\ninclude /etc/redis/redis.conf.d-opencti.conf\n' >> /etc/redis/redis.conf
  fi
  systemctl enable -q --now redis-server
  systemctl restart redis-server

  cat >/etc/rabbitmq/rabbitmq-env.conf <<'EOF'
NODE_IP_ADDRESS=127.0.0.1
export ERL_EPMD_ADDRESS=127.0.0.1
EOF
  cat >/etc/rabbitmq/rabbitmq.conf <<'EOF'
listeners.tcp.1 = 127.0.0.1:5672
management.tcp.ip = 127.0.0.1
management.tcp.port = 15672
EOF
  $STD rabbitmq-plugins enable rabbitmq_management
  systemctl enable -q --now rabbitmq-server
  systemctl restart rabbitmq-server
  rabbitmqctl add_user opencti "$RABBIT_PW" >/dev/null 2>&1 || rabbitmqctl change_password opencti "$RABBIT_PW" >/dev/null
  rabbitmqctl set_user_tags opencti administrator >/dev/null
  rabbitmqctl set_permissions -p / opencti ".*" ".*" ".*" >/dev/null
  msg_ok "Configured Redis and RabbitMQ"

  msg_info "Installing pgsty/silo S3 (${SILO_VERSION})"
  silo_deb="$(mktemp /tmp/silo.XXXXXX.deb)"
  silo_stamp="${SILO_VERSION#RELEASE.}"
  silo_stamp="${silo_stamp//-/}"
  silo_stamp="${silo_stamp//:/}"
  silo_stamp="${silo_stamp//T/}"
  silo_stamp="${silo_stamp%Z}"
  silo_asset_url="https://github.com/pgsty/silo/releases/download/${SILO_VERSION}/silo_${silo_stamp}.0.0-1PGSTY_amd64.deb"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "$silo_asset_url" -o "$silo_deb" 2>/dev/null \
    || curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/pgsty/silo/releases/download/${SILO_VERSION}/silo_amd64.deb" -o "$silo_deb"
  echo "${SILO_DEB_SHA256}  ${silo_deb}" | sha256sum -c -
  $STD dpkg -i "$silo_deb"
  rm -f "$silo_deb"
  install -d -m 0750 /var/lib/silo
  cat >/etc/default/silo <<EOF
SILO_ACCESS_KEY=${MINIO_ACCESS}
SILO_SECRET_KEY=${MINIO_SECRET}
SILO_DATA_DIR=/var/lib/silo
SILO_ADDRESS=127.0.0.1:9000
SILO_CONSOLE_ADDRESS=127.0.0.1:9001
EOF
  chmod 600 /etc/default/silo
  systemctl enable -q --now silo 2>/dev/null || true
  msg_ok "Installed pgsty/silo S3"

  msg_info "Downloading OpenCTI ${OPENCTI_VERSION}"
  install -d -m 0755 "$OPENCTI_ROOT" "${OPENCTI_ROOT}/app" "${OPENCTI_ROOT}/bin"
  tmp_tar="$(mktemp /tmp/opencti.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
    "https://github.com/${OPENCTI_GITHUB_REPO}/releases/download/${OPENCTI_VERSION}/opencti-release-${OPENCTI_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
      "https://github.com/${OPENCTI_GITHUB_REPO}/releases/download/v${OPENCTI_VERSION}/opencti-release-v${OPENCTI_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${OPENCTI_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded OpenCTI ${OPENCTI_VERSION}"

  # Upstream ships a prebuilt node-calls-python binding linked against
  # libpython3.11, and its python bridge shells out to python3/python3-config.
  # Rebuilding against 3.13 produces an incompatible binary, so install a
  # uv-managed CPython 3.11 and point the launcher at it instead.
  $STD uv python install 3.11
  opencti_py311_bin="$(uv python find 3.11)"
  opencti_py311_home="$(dirname "$(dirname "${opencti_py311_bin}")")"
  install -d -m 0755 "${OPENCTI_ROOT}/python311-shim"
  ln -sf "${opencti_py311_bin}" "${OPENCTI_ROOT}/python311-shim/python3"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "${opencti_py311_home}/bin/python3.11-config" >"${OPENCTI_ROOT}/python311-shim/python3-config"
  chmod 0755 "${OPENCTI_ROOT}/python311-shim/python3-config"
  printf '%s\n' "${opencti_py311_home}" >"${OPENCTI_ROOT}/python311-home.txt"
  msg_ok "Installed Python 3.11 for node-calls-python bridge"

  msg_info "Installing OpenCTI Python Worker Environment"
  py313="$(command -v python3.13 || echo /usr/bin/python3.13)"
  $STD uv venv --python "$py313" "${OPENCTI_ROOT}/.venv"
  if [[ -f "${OPENCTI_ROOT}/app/opencti-platform/opencti-graphql/src/python/requirements.txt" ]]; then
    $STD uv pip install --python "${OPENCTI_ROOT}/.venv/bin/python" \
      -r "${OPENCTI_ROOT}/app/opencti-platform/opencti-graphql/src/python/requirements.txt" \
      "opentelemetry-exporter-prometheus==0.56b0"
  fi
  msg_ok "Installed Python Environment"

  # The native python bridge (node-calls-python) imports its runtime deps
  # (eql, stix2, ...) from app:python_execution_venv under the 3.11
  # interpreter, so the bridge venv must be built with 3.11 too.
  msg_info "Installing OpenCTI Python Bridge Environment (3.11)"
  $STD uv venv --python "${opencti_py311_bin}" "${OPENCTI_ROOT}/.venv311"
  if [[ -f "${OPENCTI_ROOT}/app/opencti-platform/opencti-graphql/src/python/requirements.txt" ]]; then
    $STD uv pip install --python "${OPENCTI_ROOT}/.venv311/bin/python" \
      -r "${OPENCTI_ROOT}/app/opencti-platform/opencti-graphql/src/python/requirements.txt"
  fi
  if ! grep -q '^APP__PYTHON_EXECUTION_VENV=' "$OPENCTI_ENV_FILE" 2>/dev/null; then
    printf 'APP__PYTHON_EXECUTION_VENV=%s\n' "${OPENCTI_ROOT}/.venv311/lib/python3.11/site-packages" >>"$OPENCTI_ENV_FILE"
    chmod 600 "$OPENCTI_ENV_FILE"
  fi
  msg_ok "Installed Python Bridge Environment"

  msg_info "Installing OpenCTI Wrappers"
  cat >"${OPENCTI_ROOT}/bin/opencti" <<EOF
#!/usr/bin/env bash
set -euo pipefail
OPENCTI_ROOT="${OPENCTI_ROOT}"
OPENCTI_ENV_FILE="${OPENCTI_ENV_FILE}"
EOF
  cat >>"${OPENCTI_ROOT}/bin/opencti" <<'EOF'
if [[ -r "$OPENCTI_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$OPENCTI_ENV_FILE"
  set +a
fi
export PATH="${OPENCTI_ROOT}/python311-shim:${OPENCTI_ROOT}/.venv/bin:${PATH}"
if [[ -r "${OPENCTI_ROOT}/python311-home.txt" ]]; then
  opencti_py311_home="$(cat "${OPENCTI_ROOT}/python311-home.txt")"
  if [[ -d "${opencti_py311_home}/lib" ]]; then
    export LD_LIBRARY_PATH="${opencti_py311_home}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
  fi
fi
cd "${OPENCTI_ROOT}/app/opencti-platform/opencti-graphql"
exec node build/back.mjs "$@"
EOF

  cat >"${OPENCTI_ROOT}/bin/opencti-worker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
OPENCTI_ROOT="${OPENCTI_ROOT}"
OPENCTI_ENV_FILE="${OPENCTI_ENV_FILE}"
EOF
  cat >>"${OPENCTI_ROOT}/bin/opencti-worker" <<'EOF'
if [[ -r "$OPENCTI_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$OPENCTI_ENV_FILE"
  set +a
fi
export PATH="${OPENCTI_ROOT}/.venv/bin:${PATH}"
if [[ -f "${OPENCTI_ROOT}/app/worker/worker.py" ]]; then
  cd "${OPENCTI_ROOT}/app/worker"
  exec "${OPENCTI_ROOT}/.venv/bin/python" worker.py "$@"
fi
exec "${OPENCTI_ROOT}/.venv/bin/python" -m opencti_worker "$@"
EOF
  chmod 0755 "${OPENCTI_ROOT}/bin/opencti" "${OPENCTI_ROOT}/bin/opencti-worker"
  ln -sf "${OPENCTI_ROOT}/bin/opencti" /usr/local/bin/opencti
  ln -sf "${OPENCTI_ROOT}/bin/opencti-worker" /usr/local/bin/opencti-worker
  printf '%s\n' "$OPENCTI_VERSION" > "${OPENCTI_ROOT}/version.txt"
  msg_ok "Installed OpenCTI Wrappers"

  msg_info "Creating Systemd Services"
  cat <<EOF >/etc/systemd/system/opencti.service
[Unit]
Description=OpenCTI Platform Server
After=network-online.target elasticsearch.service redis-server.service rabbitmq-server.service
Wants=network-online.target elasticsearch.service redis-server.service rabbitmq-server.service

[Service]
Type=simple
EnvironmentFile=${OPENCTI_ENV_FILE}
ExecStart=/usr/local/bin/opencti
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

  cat <<EOF >/etc/systemd/system/opencti-worker.service
[Unit]
Description=OpenCTI Ingestion Worker
After=network-online.target opencti.service rabbitmq-server.service
Requires=opencti.service

[Service]
Type=simple
EnvironmentFile=${OPENCTI_ENV_FILE}
ExecStart=/usr/local/bin/opencti-worker
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable -q opencti opencti-worker
  systemctl restart opencti
  systemctl restart opencti-worker
  msg_ok "Created Systemd Services"

  msg_info "Waiting for OpenCTI /health"
  if ! opencti_wait_for_health; then
    msg_error "OpenCTI failed /health probe within ${OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS:-240}s"
    exit 1
  fi
  msg_ok "OpenCTI is healthy"

  motd_ssh
  customize
fi
