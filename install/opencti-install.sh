#!/usr/bin/env bash

# Author: BillyOutlast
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

# OpenCTI settings. All values can be preset for unattended installs.
#   OPENCTI_VERSION   Tap package version (default: 7.261215.0, the
#                     version pinned by homebrew-tap pkg/packages.json
#                     and its formula; exact versions only, "latest"
#                     is refused because the per-package release ships a
#                     releases-shaped manifest that cannot resolve it)
#   OPENCTI_PORT      Platform listen port (default: var_opencti_port
#                     from the ct script, else 18143, the tap registry
#                     port; upstream's Docker default is 4000). The
#                     platform binds ALL interfaces on this port.
#   OPENCTI_BASE_URL  Public origin written as APP__BASE_URL (default:
#                     http://<OPENCTI_PUBLIC_HOST>:<port> when a public
#                     host was preset, else http://127.0.0.1:<port>;
#                     upstream uses it for links/tokens, include any
#                     base path and public port behind your proxy)
#   OPENCTI_PUBLIC_HOST  Public hostname shorthand for APP__BASE_URL
#                     when OPENCTI_BASE_URL is unset (default from
#                     var_opencti_host; does NOT change the listen
#                     address, which is always all interfaces)
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the
#                     only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE  Tap release base override (default: the
#                     per-package opencti-latest rolling release)
# OpenCTI's backing services are provisioned in this container and
# bound loopback-only: Elasticsearch 8.x (Elastic APT repo), Redis
# (password-protected), RabbitMQ (opencti user, management plugin
# enabled) and pgsty/silo S3 (pinned .deb, SHA-256 verified). The tap
# package is the official release platform runtime plus the Python
# worker; it requires Node 24.x (setup_nodejs), CPython 3.13 with
# python3.13-config (python3.13-dev) and libpython3.13.so.1.0.
# The mode-0600 env file /opt/opencti/opencti.env holds generated
# secrets once and is never regenerated over an existing file: a new
# APP__ENCRYPTION_KEY cannot decrypt stored secrets, new dependency
# passwords break the matching configured services, and new admin
# credentials change the seeded account. SMTP stays disabled until the
# operator configures a relay.
OPENCTI_VERSION="${OPENCTI_VERSION:-7.261215.0}"
OPENCTI_PORT="${OPENCTI_PORT:-${var_opencti_port:-18143}}"
OPENCTI_BASE_URL="${OPENCTI_BASE_URL:-${var_opencti_base_url:-}}"
OPENCTI_PUBLIC_HOST="${OPENCTI_PUBLIC_HOST:-${var_opencti_host:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
OPENCTI_ENV_FILE="/opt/opencti/opencti.env"
OPENCTI_CREDS_FILE="/root/opencti-credentials.txt"
OPENCTI_VAR_DIR="/opt/opencti/var/opencti"
OPENCTI_ADMIN_EMAIL_DEFAULT="admin@opencti.local"
SILO_DEB_URL="https://github.com/pgsty/silo/releases/download/RELEASE.2026-12-16T00-00-00Z/silo_20261216000000.0.0-1PGSTY_amd64.deb"
SILO_DEB_SHA256="6a2454ed0c9b58fba15aac8967d56c140aafaa81f05c4a9dcd2fb2f4e49b8b40"
ELASTIC_REPO_KEY_URL="https://artifacts.elastic.co/GPG-KEY-elasticsearch"
ELASTIC_REPO_KEYRING="/usr/share/keyrings/elasticsearch-keyring.gpg"
ELASTIC_REPO_LIST="/etc/apt/sources.list.d/elastic-8.x.list"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

opencti_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the bounds check below applies.
    ;;
  esac
  if [[ ${#port} -gt 5 ]]; then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

opencti_base_url_valid() {
  local url="$1" hostport port
  [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]] || return 1
  hostport="${url#*://}"
  if [[ "$hostport" == *:* ]]; then
    port="${hostport##*:}"
    if ((10#$port < 1 || 10#$port > 65535)); then
      return 1
    fi
  fi
  return 0
}

opencti_version_valid() {
  local version="$1"
  [[ "$version" != "latest" && "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$version" != *".."* ]]
}

if ! opencti_port_valid OPENCTI_PORT "$OPENCTI_PORT"; then
  exit 1
fi
if [[ -n "$OPENCTI_PUBLIC_HOST" && ! "$OPENCTI_PUBLIC_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
  msg_error "Invalid OPENCTI_PUBLIC_HOST value: $OPENCTI_PUBLIC_HOST (expected a bare hostname such as opencti.example.com)"
  exit 1
fi
if [[ -z "$OPENCTI_BASE_URL" ]]; then
  if [[ -n "$OPENCTI_PUBLIC_HOST" ]]; then
    OPENCTI_BASE_URL="http://${OPENCTI_PUBLIC_HOST}:${OPENCTI_PORT}"
  else
    OPENCTI_BASE_URL="http://127.0.0.1:${OPENCTI_PORT}"
  fi
fi
if ! opencti_base_url_valid "$OPENCTI_BASE_URL"; then
  msg_error "Invalid OPENCTI_BASE_URL value: $OPENCTI_BASE_URL (expected a bare http(s) origin such as https://opencti.example.com)"
  exit 1
fi
if ! opencti_version_valid "$OPENCTI_VERSION"; then
  msg_error "Invalid OPENCTI_VERSION value: $OPENCTI_VERSION (expected an exact version such as 7.261215.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
opencti_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENCTI_ENV_FILE" 2>/dev/null | tail -n 1
}

# APP__PORT from the env file (operator-editable after install),
# falling back to the validated install-time value.
opencti_env_port() {
  local port=""
  if [[ -s "$OPENCTI_ENV_FILE" ]]; then
    port="$(opencti_env_value APP__PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OPENCTI_PORT" ;;
  *)
    if [[ ${#port} -gt 5 ]]; then
      port="$OPENCTI_PORT"
    elif ((10#$port < 1 || 10#$port > 65535)); then
      port="$OPENCTI_PORT"
    else
      port=$((10#$port))
    fi
    ;;
  esac
  printf '%s\n' "$port"
}

# One bounded probe of the platform health route. GET /health with the
# configured APP__HEALTH_ACCESS_KEY answers HTTP 200 with
# {"status":"success"} once the platform is initialized and the health
# monitor reports Elasticsearch/S3/RabbitMQ/Redis healthy; a default
# ChangeMe or wrong key answers 401. Never prints the key.
opencti_health_once() {
  local port="$1" health_key probe_url probe code body
  health_key="$(opencti_env_value APP__HEALTH_ACCESS_KEY)"
  if [[ -z "$health_key" ]]; then
    return 1
  fi
  probe_url="http://127.0.0.1:${port}/health?health_access_key=${health_key}"
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"success"'* ]]
}

opencti_wait_for_health() {
  local deadline port
  deadline=$((SECONDS + 240))
  while ((SECONDS < deadline)); do
    port="$(opencti_env_port)"
    if opencti_health_once "$port"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

opencti_wait_for_http() {
  local label="$1" url="$2" timeout_seconds="$3" deadline code
  deadline=$((SECONDS + timeout_seconds))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  msg_error "${label} did not become ready at ${url} within ${timeout_seconds} seconds"
  return 1
}

# Roll the tap package back, relink both launchers, restart the
# platform, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
opencti_rollback_and_probe() {
  if tap_pkg_rollback opencti; then
    ln -sf /opt/opencti/current/bin/opencti /usr/local/bin/opencti
    ln -sf /opt/opencti/current/bin/opencti-worker /usr/local/bin/opencti-worker
    systemctl restart opencti || true
    if opencti_wait_for_health; then
      if systemctl is-enabled -q opencti-worker 2>/dev/null; then
        systemctl restart opencti-worker || true
      fi
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /health probe; check journalctl -u opencti"
    fi
  else
    msg_error "Rollback failed; check journalctl -u opencti"
  fi
}

# Seed the mode-0600 env file and an operator credentials copy once.
# An existing env file is preserved untouched: generated secrets must
# stay stable across reinstalls/upgrades.
opencti_seed_env() {
  if [[ -s "$OPENCTI_ENV_FILE" ]]; then
    msg_info "Existing ${OPENCTI_ENV_FILE} preserved; secrets not regenerated"
    chmod 600 "$OPENCTI_ENV_FILE" 2>/dev/null || true
    return 0
  fi
  local admin_email admin_password admin_token health_key encryption_key
  local redis_password rabbitmq_password silo_secret
  admin_email="$OPENCTI_ADMIN_EMAIL_DEFAULT"
  admin_password="$(openssl rand -hex 20)Aa1!"
  admin_token="$(tr -d '\n' </proc/sys/kernel/random/uuid)"
  health_key="$(openssl rand -hex 32)"
  encryption_key="$(openssl rand -base64 32 | tr -d '\n')"
  redis_password="$(openssl rand -hex 32)"
  rabbitmq_password="$(openssl rand -hex 32)"
  silo_secret="$(openssl rand -hex 32)"
  mkdir -p "$(dirname "$OPENCTI_ENV_FILE")"
  chmod 700 "$(dirname "$OPENCTI_ENV_FILE")"
  (
    umask 077
    cat >"$OPENCTI_ENV_FILE" <<EOF
# OpenCTI configuration (generated once by the Heretek installer; mode 0600).
# OPENCTI_VAR keeps runtime state (logs/telemetry/app symlinks) outside
# the versioned tap keg at /opt/opencti/current.
OPENCTI_VAR=${OPENCTI_VAR_DIR}
APP__PORT=${OPENCTI_PORT}
APP__BASE_URL=${OPENCTI_BASE_URL}
APP__ADMIN__EMAIL=${admin_email}
APP__ADMIN__PASSWORD=${admin_password}
APP__ADMIN__TOKEN=${admin_token}
APP__ENCRYPTION_KEY=${encryption_key}
APP__HEALTH_ACCESS_KEY=${health_key}
OPENCTI_URL=http://127.0.0.1:${OPENCTI_PORT}
OPENCTI_TOKEN=${admin_token}
REDIS__HOSTNAME=127.0.0.1
REDIS__PORT=6379
REDIS__PASSWORD=${redis_password}
ELASTICSEARCH__URL=http://127.0.0.1:9200
RABBITMQ__HOSTNAME=127.0.0.1
RABBITMQ__PORT=5672
RABBITMQ__USERNAME=opencti
RABBITMQ__PASSWORD=${rabbitmq_password}
MINIO__ENDPOINT=127.0.0.1
MINIO__PORT=9000
MINIO__USE_SSL=false
MINIO__ACCESS_KEY=opencti
MINIO__SECRET_KEY=${silo_secret}
SMTP__ENABLED=false
EOF
  )
  chmod 600 "$OPENCTI_ENV_FILE"
  (
    umask 077
    cat >"$OPENCTI_CREDS_FILE" <<EOF
OpenCTI initial administrator and API credentials:
  email: ${admin_email}
  password: ${admin_password}
  api token: ${admin_token}
  health access key: ${health_key}
All service credentials and settings are in ${OPENCTI_ENV_FILE} (mode 0600).
EOF
  )
  chmod 600 "$OPENCTI_CREDS_FILE"
  msg_ok "Generated OpenCTI secrets into ${OPENCTI_ENV_FILE} and ${OPENCTI_CREDS_FILE} (mode 0600, never printed)"
  unset admin_password admin_token health_key encryption_key redis_password rabbitmq_password silo_secret
}

opencti_install_elasticsearch() {
  local key_file="/tmp/elasticsearch-key.asc"
  mkdir -p /usr/share/keyrings || return 1
  rm -f "$key_file" "$ELASTIC_REPO_KEYRING" || return 1
  curl "${CURL_HTTPS_OPTS[@]}" -fsSL "$ELASTIC_REPO_KEY_URL" -o "$key_file" || return 1
  gpg --batch --yes --dearmor -o "$ELASTIC_REPO_KEYRING" "$key_file" || return 1
  rm -f "$key_file" || return 1
  printf 'deb [signed-by=%s] https://artifacts.elastic.co/packages/8.x/apt stable main\n' "$ELASTIC_REPO_KEYRING" >"$ELASTIC_REPO_LIST" || return 1
  $STD apt update || return 1
  $STD apt install -y elasticsearch || return 1
  return 0
}

opencti_configure_elasticsearch() {
  mkdir -p /etc/elasticsearch/jvm.options.d || return 1
  cat >/etc/elasticsearch/elasticsearch.yml <<'EOF' || return 1
cluster.name: opencti
node.name: opencti-node
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
network.host: 127.0.0.1
http.port: 9200
discovery.type: single-node
xpack.security.enabled: false
xpack.ml.enabled: false
thread_pool.search.queue_size: 5000
logger.org.elasticsearch.discovery: ERROR
EOF
  chown root:elasticsearch /etc/elasticsearch/elasticsearch.yml || return 1
  chmod 660 /etc/elasticsearch/elasticsearch.yml || return 1
  cat >/etc/elasticsearch/jvm.options.d/heap.options <<'EOF' || return 1
-Xms2g
-Xmx2g
EOF
  chown root:elasticsearch /etc/elasticsearch/jvm.options.d/heap.options || return 1
  chmod 644 /etc/elasticsearch/jvm.options.d/heap.options || return 1
  # Required by Elasticsearch for large mappings; ignored when the
  # container lacks permission (loopback single-node skips production
  # bootstrap checks, but a Proxmox host may need this set host-side).
  sysctl -w vm.max_map_count=1048575 >/dev/null 2>&1 || true
  systemctl enable -q elasticsearch || return 1
  systemctl restart elasticsearch || return 1
  opencti_wait_for_http "Elasticsearch" "http://127.0.0.1:9200/_cluster/health?wait_for_status=yellow" 180 || return 1
  return 0
}

opencti_configure_redis() {
  local redis_password deadline
  redis_password="$(opencti_env_value REDIS__PASSWORD)"
  if [[ -z "$redis_password" ]]; then
    msg_error "REDIS__PASSWORD is missing from ${OPENCTI_ENV_FILE}"
    return 1
  fi
  if [[ -f /etc/redis/redis.conf ]]; then
    sed -i -e '/^[[:space:]]*bind[[:space:]]/d' -e '/^[[:space:]]*requirepass[[:space:]]/d' /etc/redis/redis.conf || return 1
    printf '\nbind 127.0.0.1\nprotected-mode yes\nrequirepass %s\n' "$redis_password" >>/etc/redis/redis.conf || return 1
    chown root:redis /etc/redis/redis.conf || return 1
    chmod 640 /etc/redis/redis.conf || return 1
  fi
  systemctl enable -q redis-server || return 1
  systemctl restart redis-server || return 1
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if REDISCLI_AUTH="$redis_password" redis-cli -h 127.0.0.1 -p 6379 ping 2>/dev/null | grep -q PONG; then
      return 0
    fi
    sleep 2
  done
  msg_error "Redis did not answer PING on 127.0.0.1:6379"
  return 1
}

opencti_configure_rabbitmq() {
  local rabbit_password deadline
  rabbit_password="$(opencti_env_value RABBITMQ__PASSWORD)"
  if [[ -z "$rabbit_password" ]]; then
    msg_error "RABBITMQ__PASSWORD is missing from ${OPENCTI_ENV_FILE}"
    return 1
  fi
  cat >/etc/rabbitmq/rabbitmq.conf <<'EOF' || return 1
listeners.tcp.default = 127.0.0.1:5672
management.tcp.ip = 127.0.0.1
management.tcp.port = 15672
distribution.listener.interface = 127.0.0.1
max_message_size = 536870912
consumer_timeout = 86400000
EOF
  chown root:rabbitmq /etc/rabbitmq/rabbitmq.conf || return 1
  chmod 640 /etc/rabbitmq/rabbitmq.conf || return 1
  mkdir -p /etc/systemd/system/epmd.socket.d /etc/systemd/system/epmd.service.d /etc/systemd/system/rabbitmq-server.service.d || return 1
  cat >/etc/systemd/system/epmd.socket.d/loopback.conf <<'EOF' || return 1
[Socket]
ListenStream=
ListenStream=127.0.0.1:4369
EOF
  cat >/etc/systemd/system/epmd.service.d/loopback.conf <<'EOF' || return 1
[Service]
Environment=ERL_EPMD_ADDRESS=127.0.0.1
EOF
  cat >/etc/systemd/system/rabbitmq-server.service.d/loopback.conf <<'EOF' || return 1
[Service]
Environment=ERL_EPMD_ADDRESS=127.0.0.1
EOF
  rabbitmq-plugins enable --offline rabbitmq_management >/dev/null 2>&1 || return 1
  systemctl daemon-reload || return 1
  if systemctl cat epmd.socket >/dev/null 2>&1; then
    systemctl restart epmd.socket epmd.service || return 1
  fi
  systemctl enable -q rabbitmq-server || return 1
  systemctl restart rabbitmq-server || return 1
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if timeout 10 rabbitmq-diagnostics -q ping >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done
  if ! timeout 10 rabbitmq-diagnostics -q ping >/dev/null 2>&1; then
    msg_error "RabbitMQ did not become ready"
    return 1
  fi
  if ! rabbitmqctl add_user opencti "$rabbit_password" >/dev/null 2>&1; then
    if ! rabbitmqctl change_password opencti "$rabbit_password" >/dev/null 2>&1; then
      msg_error "Could not create or update the RabbitMQ opencti user"
      return 1
    fi
  fi
  rabbitmqctl set_user_tags opencti administrator >/dev/null || return 1
  rabbitmqctl set_permissions -p / opencti ".*" ".*" ".*" >/dev/null || return 1
  return 0
}

opencti_install_and_configure_silo() {
  local silo_deb="/tmp/silo-opencti.deb" silo_user silo_password
  silo_user="$(opencti_env_value MINIO__ACCESS_KEY)"
  silo_password="$(opencti_env_value MINIO__SECRET_KEY)"
  if [[ -z "$silo_user" || -z "$silo_password" ]]; then
    msg_error "MINIO__ACCESS_KEY/MINIO__SECRET_KEY are missing from ${OPENCTI_ENV_FILE}"
    return 1
  fi
  rm -f "$silo_deb" || return 1
  curl "${CURL_HTTPS_OPTS[@]}" -fsSL "$SILO_DEB_URL" -o "$silo_deb" || return 1
  if ! printf '%s  %s\n' "$SILO_DEB_SHA256" "$silo_deb" | sha256sum -c -; then
    rm -f "$silo_deb" || true
    msg_error "Silo package checksum verification failed"
    return 1
  fi
  if ! $STD apt install -y "$silo_deb"; then
    rm -f "$silo_deb" || true
    msg_error "Silo package installation failed"
    return 1
  fi
  rm -f "$silo_deb" || return 1
  install -d -o silo -g silo -m 0700 /var/lib/opencti-silo || return 1
  (
    umask 077
    printf 'MINIO_ROOT_USER=%s\nMINIO_ROOT_PASSWORD=%s\nMINIO_VOLUMES=/var/lib/opencti-silo\nMINIO_OPTS="--address 127.0.0.1:9000 --console-address 127.0.0.1:9001"\n' "$silo_user" "$silo_password" >/etc/default/silo
  ) || return 1
  chmod 600 /etc/default/silo || return 1
  systemctl enable -q silo || return 1
  systemctl restart silo || return 1
  opencti_wait_for_http "Silo" "http://127.0.0.1:9000/minio/health/live" 60 || return 1
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  gnupg \
  jq \
  libpython3.13 \
  openssl \
  python3 \
  python3.13 \
  python3.13-dev \
  rabbitmq-server \
  redis-server \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "OpenCTI requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged build targets."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

if ! command -v python3.13 >/dev/null 2>&1 || ! command -v python3.13-config >/dev/null 2>&1; then
  msg_error "OpenCTI requires python3.13 and python3.13-config on PATH (python3.13-dev)."
  exit 1
fi

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl "${CURL_HTTPS_OPTS[@]}" -fsSL -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (opencti-latest / opencti-<version>, never the repository-
# wide latest), so point tap-pkg at the per-package tag unless the
# operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/opencti-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing OpenCTI from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"7.261215.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install opencti "$OPENCTI_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of opencti failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=opencti); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/opencti/current/bin/opencti || ! -x /opt/opencti/current/bin/opencti-worker ]]; then
  msg_error "Tap package activated but /opt/opencti/current/bin/opencti or opencti-worker is missing or not executable."
  exit 1
fi
ln -sf /opt/opencti/current/bin/opencti /usr/local/bin/opencti
ln -sf /opt/opencti/current/bin/opencti-worker /usr/local/bin/opencti-worker

# The launchers embed relocated runtime names; an absolute build-host
# path or a missing tool means the standalone package cannot run here.
# Fail closed instead of enabling a dead service.
opencti_launcher_node="$(sed -n 's/^OPENCTI_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/opencti/current/bin/opencti)" | head -n 1)"
if [[ "$opencti_launcher_node" != "node" ]] || ! command -v node >/dev/null 2>&1; then
  msg_error "OpenCTI launcher is not relocated for this host (OPENCTI_NODE=${opencti_launcher_node:-missing}); refusing to enable a dead service."
  exit 1
fi
opencti_worker_python="$(sed -n 's/^OPENCTI_WORKER_PYTHON="\(.*\)"$/\1/p' "$(readlink -f /opt/opencti/current/bin/opencti-worker)" | head -n 1)"
if [[ "$opencti_worker_python" != "python3.13" ]]; then
  msg_error "OpenCTI worker launcher is not relocated for this host (OPENCTI_WORKER_PYTHON=${opencti_worker_python:-missing})."
  exit 1
fi
unset opencti_launcher_node opencti_worker_python
msg_ok "Installed OpenCTI from the tap"

msg_info "Preparing OpenCTI state and environment"
mkdir -p /opt/opencti "$OPENCTI_VAR_DIR"
chmod 700 /opt/opencti "$OPENCTI_VAR_DIR"
opencti_seed_env
chmod 600 "$OPENCTI_ENV_FILE"
msg_ok "Prepared state directory and environment file"

msg_info "Installing Elasticsearch 8"
if ! opencti_install_elasticsearch; then
  msg_error "Failed to install Elasticsearch 8"
  exit 1
fi
msg_info "Configuring Elasticsearch 8"
if ! opencti_configure_elasticsearch; then
  msg_error "Elasticsearch did not become ready on 127.0.0.1:9200; check journalctl -u elasticsearch (the Proxmox host may need sysctl -w vm.max_map_count=1048575)"
  exit 1
fi
msg_ok "Elasticsearch is ready"

msg_info "Configuring Redis"
if ! opencti_configure_redis; then
  msg_error "Redis configuration failed"
  exit 1
fi
msg_ok "Redis is ready"

msg_info "Configuring RabbitMQ"
if ! opencti_configure_rabbitmq; then
  msg_error "RabbitMQ configuration failed"
  exit 1
fi
msg_ok "RabbitMQ is ready"

msg_info "Installing and configuring Silo S3"
if ! opencti_install_and_configure_silo; then
  msg_error "Silo S3 configuration failed"
  exit 1
fi
msg_ok "Silo S3 is ready"

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/opencti.service
[Unit]
Description=OpenCTI cyber threat intelligence platform
After=network-online.target elasticsearch.service redis-server.service rabbitmq-server.service silo.service
Wants=network-online.target elasticsearch.service redis-server.service rabbitmq-server.service silo.service

[Service]
Type=simple
EnvironmentFile=${OPENCTI_ENV_FILE}
ExecStart=/usr/local/bin/opencti
WorkingDirectory=/opt/opencti
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/opencti-worker.service
[Unit]
Description=OpenCTI Python ingestion worker
After=network-online.target opencti.service
Wants=network-online.target opencti.service

[Service]
Type=simple
EnvironmentFile=${OPENCTI_ENV_FILE}
ExecStart=/usr/local/bin/opencti-worker
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q opencti opencti-worker
systemctl restart opencti
msg_ok "Created Services"

msg_info "Waiting for OpenCTI health probe"
if ! opencti_wait_for_health; then
  msg_error "OpenCTI did not pass the /health probe within 240 seconds on port $(opencti_env_port). Check: journalctl -u opencti"
  exit 1
fi
msg_ok "OpenCTI health probe passed"

msg_info "Starting OpenCTI worker"
if ! systemctl restart opencti-worker; then
  msg_error "OpenCTI platform is healthy but the worker failed to start; check journalctl -u opencti-worker"
else
  msg_ok "OpenCTI worker started"
fi

msg_info "Note: initial admin login is ${OPENCTI_ADMIN_EMAIL_DEFAULT} with the password in ${OPENCTI_CREDS_FILE} (mode 0600); change it after first sign-in."
msg_info "Note: the platform binds ALL interfaces on port $(opencti_env_port) in plain HTTP (no bind-host knob upstream). Set APP__BASE_URL in ${OPENCTI_ENV_FILE} to your public origin, front it with your own TLS reverse proxy/firewall, then: systemctl restart opencti"
msg_info "Note: Elasticsearch, Redis, RabbitMQ and Silo listen loopback-only in this container. SMTP is disabled by default; configure a relay in ${OPENCTI_ENV_FILE} before enabling notifications."

motd_ssh
customize
cleanup_lxc
