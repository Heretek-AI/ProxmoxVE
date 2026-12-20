#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/diskoverdata/diskover-community

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

DISKOVER_CE_DEFAULT_HOST="127.0.0.1"
DISKOVER_CE_DEFAULT_PORT="18140"
DISKOVER_CE_DEFAULT_VERSION="2.3.5"
DISKOVER_CE_ROOT="/opt/diskover-ce"
DISKOVER_CE_ENV_FILE="${DISKOVER_CE_ROOT}/diskover-ce.env"
DISKOVER_CE_VAR_DIR="${DISKOVER_CE_ROOT}/var/diskover-ce"
DISKOVER_CE_GITHUB_REPO="diskoverdata/diskover-community"

# Accept valid IPv4 literals or RFC-1123 hostnames without whitespace or
# path characters (matching formula host validation).
diskover_host_valid() {
  local host="$1"
  [[ -n "$host" && "$host" != [[:space:]]* && "$host" != *[[:space:]]* ]] || return 1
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
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# Strip optional leading zeros, reject values > 5 digits or outside 1..65535.
diskover_port_normalize() {
  local port="$1"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  local val=$((10#$port))
  (( val >= 1 && val <= 65535 )) || return 1
  printf '%s\n' "$val"
}

diskover_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

diskover_ce_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$DISKOVER_CE_ENV_FILE" ]] || return 1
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
  done < "$DISKOVER_CE_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

diskover_ce_config_host() {
  local val
  val="$(diskover_ce_env_value "DISKOVER_CE_HOST" || true)"
  if [[ -n "$val" ]] && diskover_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$DISKOVER_CE_DEFAULT_HOST"
  fi
}

diskover_ce_config_port() {
  local val norm
  val="$(diskover_ce_env_value "DISKOVER_CE_PORT" || true)"
  if norm="$(diskover_port_normalize "$val" 2>/dev/null)"; then
    printf '%s\n' "$norm"
  else
    printf '%s\n' "$DISKOVER_CE_DEFAULT_PORT"
  fi
}

diskover_ce_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

diskover_ce_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi "diskover ce" <<< "${body%$'\n'*}"
}

diskover_ce_wait_for_site() {
  local host port probe_host probe_url deadline
  host="$(diskover_ce_config_host)"
  port="$(diskover_ce_config_port)"
  probe_host="$(diskover_ce_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/login.php"
  else
    probe_url="${probe_host}:${port}/login.php"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if diskover_ce_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

diskover_seed_env() {
  local env_file="$1"
  local host="$2"
  local port="$3"
  local var_dir="$4"
  install -d -m 0700 "$(dirname "$env_file")" "$var_dir" "${var_dir}/db" "${var_dir}/logs" "${var_dir}/cache"
  if [[ ! -f "$env_file" ]]; then
    (
      umask 0177
      cat >"$env_file" <<EOF
# Diskover CE environment configuration (no generated application secret;
# upstream ships fixed default login diskover / darkdata — rotate via UI).
DISKOVER_CE_HOST=${host}
DISKOVER_CE_PORT=${port}
DISKOVER_CE_VAR=${var_dir}
DATABASE=${var_dir}/db/diskoverdb.sqlite3
ES_HOST=127.0.0.1
ES_PORT=9200
EOF
    )
  fi
  chmod 600 "$env_file"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  DISKOVER_HOST="${DISKOVER_HOST:-${var_diskover_ce_host:-$DISKOVER_CE_DEFAULT_HOST}}"
  DISKOVER_PORT="${DISKOVER_PORT:-${var_diskover_ce_port:-$DISKOVER_CE_DEFAULT_PORT}}"
  DISKOVER_VERSION="${DISKOVER_VERSION:-$DISKOVER_CE_DEFAULT_VERSION}"
  ES_HEAP="${ES_HEAP:-1g}"

  if ! diskover_host_valid "$DISKOVER_HOST"; then
    msg_error "Invalid DISKOVER_HOST '${DISKOVER_HOST}' (must be an IPv4 literal or hostname without whitespace)"
    exit 1
  fi
  if ! DISKOVER_PORT="$(diskover_port_normalize "$DISKOVER_PORT")"; then
    msg_error "Invalid DISKOVER_PORT '${DISKOVER_PORT}' (must be 1..65535)"
    exit 1
  fi
  if ! diskover_version_valid "$DISKOVER_VERSION"; then
    msg_error "Invalid DISKOVER_VERSION '${DISKOVER_VERSION}'"
    exit 1
  fi
  DISKOVER_VERSION="${DISKOVER_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    gnupg \
    php-cli \
    php-curl \
    php-mbstring \
    php-sqlite3 \
    php-xml \
    python3 \
    zstd
  for diskover_php_ext in sqlite3 curl; do
    if ! php -m | grep -qi "^${diskover_php_ext}$"; then
      msg_error "Required PHP extension '${diskover_php_ext}' is missing after apt install"
      exit 1
    fi
  done
  msg_ok "Installed System Dependencies"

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
cluster.name: diskover-ce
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
      msg_error "Elasticsearch did not become ready on 127.0.0.1:9200 within 120s"
      exit 1
    fi
    sleep 2
  done
  msg_ok "Installed and started Elasticsearch 8.x"

  PYTHON_VERSION="3.12" setup_uv

  msg_info "Downloading Diskover CE ${DISKOVER_VERSION}"
  install -d -m 0755 "${DISKOVER_CE_ROOT}" "${DISKOVER_CE_ROOT}/app" "${DISKOVER_CE_ROOT}/bin"
  tmp_tar="$(mktemp /tmp/diskover-ce.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${DISKOVER_CE_GITHUB_REPO}/archive/refs/tags/v${DISKOVER_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${DISKOVER_CE_GITHUB_REPO}/archive/refs/tags/${DISKOVER_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${DISKOVER_CE_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"

  for f in "${DISKOVER_CE_ROOT}/app/diskover/diskover_db.py" "${DISKOVER_CE_ROOT}/app/diskover/diskover_elasticsearch.py"; do
    [[ -f "$f" ]] || continue
    if grep -q "from distutils.util import strtobool" "$f"; then
      sed -i 's/from distutils.util import strtobool/def strtobool(v): return str(v).strip().lower() in ("y", "yes", "t", "true", "on", "1")/' "$f"
    fi
  done
  msg_ok "Downloaded Diskover CE ${DISKOVER_VERSION}"

  msg_info "Creating Python 3.12 Virtual Environment and Installing Requirements"
  $STD uv venv --python 3.12 "${DISKOVER_CE_ROOT}/.venv"
  $STD uv pip install --python "${DISKOVER_CE_ROOT}/.venv/bin/python" -r "${DISKOVER_CE_ROOT}/app/diskover/requirements.txt"
  msg_ok "Installed Python Dependencies"

  msg_info "Seeding Diskover CE Environment and Runtime Wrapper"
  if [[ -f "$DISKOVER_CE_ENV_FILE" ]]; then
    diskover_seed_env "$DISKOVER_CE_ENV_FILE" "$DISKOVER_HOST" "$DISKOVER_PORT" "$DISKOVER_CE_VAR_DIR"
    msg_ok "Existing ${DISKOVER_CE_ENV_FILE} preserved"
  else
    diskover_seed_env "$DISKOVER_CE_ENV_FILE" "$DISKOVER_HOST" "$DISKOVER_PORT" "$DISKOVER_CE_VAR_DIR"
    msg_ok "Seeded ${DISKOVER_CE_ENV_FILE}"
  fi

  DISKOVER_CE_PHP="$(command -v php || true)"
  if [[ -z "$DISKOVER_CE_PHP" || ! -x "$DISKOVER_CE_PHP" ]]; then
    msg_error "launcher is missing DISKOVER_CE_PHP"
    exit 1
  fi

  cat >"${DISKOVER_CE_ROOT}/bin/diskover-ce" <<EOF
#!/usr/bin/env bash
set -euo pipefail
DISKOVER_CE_PHP="${DISKOVER_CE_PHP}"
DISKOVER_CE_ROOT="${DISKOVER_CE_ROOT}"
DISKOVER_CE_ENV="${DISKOVER_CE_ENV_FILE}"
DISKOVER_CE_DEFAULT_VAR="${DISKOVER_CE_VAR_DIR}"
EOF
  cat >>"${DISKOVER_CE_ROOT}/bin/diskover-ce" <<'EOF'
if [[ ! -x "$DISKOVER_CE_PHP" ]]; then
  echo "ERROR: launcher points at nonexistent PHP runtime: $DISKOVER_CE_PHP" >&2
  exit 1
fi

if [[ -r "$DISKOVER_CE_ENV" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$DISKOVER_CE_ENV"
  set +a
fi

DISKOVER_CE_VAR="${DISKOVER_CE_VAR:-$DISKOVER_CE_DEFAULT_VAR}"
export DISKOVER_CE_VAR
export DATABASE="${DATABASE:-${DISKOVER_CE_VAR}/db/diskoverdb.sqlite3}"
export ES_HOST="${ES_HOST:-127.0.0.1}"
export ES_PORT="${ES_PORT:-9200}"
install -d -m 0700 "${DISKOVER_CE_VAR}" "${DISKOVER_CE_VAR}/db" "${DISKOVER_CE_VAR}/logs" "${DISKOVER_CE_VAR}/cache"

cmd="${1:-serve}"
shift || true
case "$cmd" in
  serve)
    host="${DISKOVER_CE_HOST:-127.0.0.1}"
    port="${DISKOVER_CE_PORT:-18140}"
    export DISKOVER_WEB_PUBLIC="${DISKOVER_CE_ROOT}/app/diskover-web/public"
    exec "$DISKOVER_CE_PHP" -S "${host}:${port}" -t "${DISKOVER_CE_ROOT}/app/diskover-web/public"
    ;;
  scan)
    cd "${DISKOVER_CE_ROOT}/app/diskover"
    exec "${DISKOVER_CE_ROOT}/.venv/bin/python" "${DISKOVER_CE_ROOT}/app/diskover/diskover.py" "$@"
    ;;
  *)
    echo "Usage: diskover-ce {serve|scan [args...]}" >&2
    exit 2
    ;;
esac
EOF
  chmod 0755 "${DISKOVER_CE_ROOT}/bin/diskover-ce"

  if [[ ! -x "$DISKOVER_CE_PHP" ]]; then
    msg_error "refusing to enable a dead service"
    exit 1
  fi
  ln -sf "${DISKOVER_CE_ROOT}/bin/diskover-ce" /usr/local/bin/diskover-ce
  printf '%s\n' "$DISKOVER_VERSION" > "${DISKOVER_CE_ROOT}/version.txt"
  msg_ok "Installed Diskover CE Wrapper"

  msg_info "Creating Systemd Service"
  cat >/etc/systemd/system/diskover-ce.service <<EOF
[Unit]
Description=Diskover CE Web UI
After=network-online.target elasticsearch.service
Wants=network-online.target elasticsearch.service

[Service]
Type=simple
EnvironmentFile=${DISKOVER_CE_ENV_FILE}
ExecStart=/usr/local/bin/diskover-ce serve
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q diskover-ce
  systemctl start diskover-ce

  msg_info "Waiting for Diskover CE Web UI"
  if ! diskover_ce_wait_for_site; then
    msg_error "Diskover CE failed to become healthy on login page probe"
    exit 1
  fi
  msg_ok "Diskover CE is healthy"

  motd_ssh
  customize
fi
