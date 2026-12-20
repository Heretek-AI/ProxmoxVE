#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/apache/superset

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Apache Superset settings. All values can be preset for unattended installs.
#   APACHE_SUPERSET_VERSION  PyPI release version (default: latest, resolved
#                            from PyPI; pin an exact version such as 6.1.0
#                            to freeze).
#   APACHE_SUPERSET_HOST     Listen address written to the env file as
#                            SUPERSET_BIND_ADDRESS (default:
#                            var_apache_superset_host from the ct script,
#                            else 127.0.0.1. Plain HTTP; set 0.0.0.0 or a
#                            LAN address only behind a TLS reverse proxy.)
#   APACHE_SUPERSET_PORT     Listen port (default: var_apache_superset_port
#                            from the ct script, else 18126; upstream
#                            Docker default is 8088).
# Native direct install via uv (CPython 3.12) + PyPI apache-superset,
# PostgreSQL 17 (core setup_postgresql helpers, database/user "superset"),
# and Redis (apt redis-server, loopback). Secrets (DB password, SECRET_KEY,
# admin password) are generated once into mode-0600 files and never
# overwritten on re-runs.
APACHE_SUPERSET_VERSION="${APACHE_SUPERSET_VERSION:-latest}"
APACHE_SUPERSET_HOST="${APACHE_SUPERSET_HOST:-${var_apache_superset_host:-127.0.0.1}}"
APACHE_SUPERSET_PORT="${APACHE_SUPERSET_PORT:-${var_apache_superset_port:-18126}}"
APACHE_SUPERSET_BASE_DIR="/opt/apache-superset"
APACHE_SUPERSET_VENV_DIR="${APACHE_SUPERSET_BASE_DIR}/.venv"
APACHE_SUPERSET_LIBEXEC_DIR="${APACHE_SUPERSET_BASE_DIR}/libexec"
APACHE_SUPERSET_SHARE_DIR="${APACHE_SUPERSET_BASE_DIR}/share"
APACHE_SUPERSET_VAR_DIR="${APACHE_SUPERSET_BASE_DIR}/var/apache-superset"
APACHE_SUPERSET_CONFIG_FILE="${APACHE_SUPERSET_VAR_DIR}/superset_config.py"
APACHE_SUPERSET_ENV_FILE="${APACHE_SUPERSET_BASE_DIR}/apache-superset.env"
APACHE_SUPERSET_SAMPLE_CONFIG="${APACHE_SUPERSET_SHARE_DIR}/superset_config.py.sample"
APACHE_SUPERSET_CREDS_FILE="/root/apache-superset-credentials.txt"
APACHE_SUPERSET_VERSION_FILE="${APACHE_SUPERSET_BASE_DIR}/.installed-version"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

apache_superset_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

apache_superset_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! apache_superset_port_valid APACHE_SUPERSET_PORT "$APACHE_SUPERSET_PORT"; then
  exit 1
fi
if ! apache_superset_host_valid "$APACHE_SUPERSET_HOST"; then
  msg_error "Invalid APACHE_SUPERSET_HOST value: $APACHE_SUPERSET_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$APACHE_SUPERSET_VERSION" != "latest" && (! "$APACHE_SUPERSET_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$APACHE_SUPERSET_VERSION" == *".."*) ]]; then
  msg_error "Invalid APACHE_SUPERSET_VERSION value: $APACHE_SUPERSET_VERSION (expected 'latest' or an exact version such as 6.1.0)"
  exit 1
fi

apache_superset_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$APACHE_SUPERSET_ENV_FILE" 2>/dev/null | tail -n 1
}

apache_superset_env_host() {
  local host=""
  if [[ -s "$APACHE_SUPERSET_ENV_FILE" ]]; then
    host="$(apache_superset_env_value SUPERSET_BIND_ADDRESS)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

apache_superset_env_port() {
  local port=""
  if [[ -s "$APACHE_SUPERSET_ENV_FILE" ]]; then
    port="$(apache_superset_env_value SUPERSET_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18126"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18126"
  fi
  printf '%s\n' "$port"
}

apache_superset_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

apache_superset_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"OK"* ]]
}

apache_superset_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(apache_superset_probe_host "$(apache_superset_env_host)")"
  port="$(apache_superset_env_port)"
  probe_url="http://${probe_host}:${port}/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if apache_superset_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

apache_superset_run_cli() {
  SUPERSET_VAR="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_HOME="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_CONFIG_PATH="$APACHE_SUPERSET_CONFIG_FILE" \
    SUPERSET_ENV=production \
    /usr/local/bin/apache-superset "$@"
}

apache_superset_seed_env_file() {
  local env_file="$1" var_dir="$2" config_file="$3" host="$4" port="$5"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file"
    return 2
  fi
  mkdir -p "$(dirname -- "$env_file")"
  (
    umask 077
    {
      printf '# Apache Superset service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart apache-superset\n'
      printf '# Non-secret service wiring only; SECRET_KEY and the database password\n'
      printf '# live in the mode-0600 Python config named by SUPERSET_CONFIG_PATH.\n'
      printf 'SUPERSET_VAR=%s\n' "$var_dir"
      printf 'SUPERSET_HOME=%s\n' "$var_dir"
      printf 'SUPERSET_CONFIG_PATH=%s\n' "$config_file"
      printf 'SUPERSET_BIND_ADDRESS=%s\n' "$host"
      printf 'SUPERSET_PORT=%s\n' "$port"
      printf 'SUPERSET_ENV=production\n'
    } >"$env_file"
  )
  chmod 600 "$env_file"
  return 0
}

apache_superset_seed_config() {
  local sample="$1" dest="$2" secret_key="$3" db_password="$4"
  if [[ -s "$dest" ]]; then
    chmod 600 "$dest"
    return 2
  fi
  if [[ ! -s "$sample" ]]; then
    return 1
  fi
  mkdir -p "$(dirname -- "$dest")"
  (
    umask 077
    cp "$sample" "$dest"
  )
  sed -i \
    -e "s|^SECRET_KEY = \"CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET\"$|SECRET_KEY = \"${secret_key}\"|" \
    -e "s|CHANGE_ME@127.0.0.1:5432/superset|${db_password}@127.0.0.1:5432/superset|" \
    "$dest"
  chmod 600 "$dest"
  if grep -q 'CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET' "$dest" || grep -q 'CHANGE_ME@127.0.0.1:5432/superset' "$dest"; then
    return 1
  fi
  return 0
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libffi-dev \
  libpq-dev \
  libssl-dev \
  openssl \
  python3-dev \
  redis-server
msg_ok "Installed Dependencies"
systemctl enable -q --now redis-server

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
apache_superset_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$apache_superset_python_bin" || ! -x "$apache_superset_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${apache_superset_python_bin:-empty})."
  exit 1
fi
ln -sf "$apache_superset_python_bin" /usr/local/bin/python3.12
unset apache_superset_python_bin
apache_superset_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$apache_superset_python_minor" != "3.12" ]]; then
  msg_error "Apache Superset requires CPython 3.12.x (found: ${apache_superset_python_minor:-none})."
  exit 1
fi
unset apache_superset_python_minor
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null))"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

if [[ "$APACHE_SUPERSET_VERSION" == "latest" ]]; then
  msg_info "Resolving latest Apache Superset version from PyPI"
  APACHE_SUPERSET_VERSION="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 10 --max-time 30 \
    "https://pypi.org/pypi/apache-superset/json" | jq -r '.info.version // empty')"
  if [[ -z "$APACHE_SUPERSET_VERSION" || ! "$APACHE_SUPERSET_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$APACHE_SUPERSET_VERSION" == *".."* ]]; then
    msg_error "Could not resolve a valid Apache Superset version from PyPI (got: ${APACHE_SUPERSET_VERSION:-empty})."
    exit 1
  fi
fi

msg_info "Installing Apache Superset ${APACHE_SUPERSET_VERSION} with uv"
mkdir -p "$APACHE_SUPERSET_BASE_DIR" "$APACHE_SUPERSET_LIBEXEC_DIR" "$APACHE_SUPERSET_SHARE_DIR" "$APACHE_SUPERSET_VAR_DIR"
chmod 700 "$APACHE_SUPERSET_VAR_DIR"
$STD uv venv "$APACHE_SUPERSET_VENV_DIR" --python 3.12
$STD uv pip install --python "${APACHE_SUPERSET_VENV_DIR}/bin/python" --no-cache \
  "apache-superset==${APACHE_SUPERSET_VERSION}" \
  "flask-caching==2.3.1" \
  psycopg2-binary \
  gunicorn \
  celery \
  redis \
  rich

cat <<'PY' >"${APACHE_SUPERSET_LIBEXEC_DIR}/superset-cli.py"
import sys

from superset.cli.main import superset

if __name__ == "__main__":
    quit(superset())
PY

cat <<'PY' >"$APACHE_SUPERSET_SAMPLE_CONFIG"
# Apache Superset configuration sample.
import os

from celery.schedules import crontab

SECRET_KEY = "CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET"

SQLALCHEMY_DATABASE_URI = (
    "postgresql+psycopg2://superset:CHANGE_ME@127.0.0.1:5432/superset"
)

REDIS_HOST = os.environ.get("REDIS_HOST", "127.0.0.1")
REDIS_PORT = int(os.environ.get("REDIS_PORT", "6379"))
REDIS_CELERY_DB = os.environ.get("REDIS_CELERY_DB", "0")
REDIS_RESULTS_DB = os.environ.get("REDIS_RESULTS_DB", "1")

CACHE_CONFIG = {
    "CACHE_TYPE": "RedisCache",
    "CACHE_DEFAULT_TIMEOUT": 300,
    "CACHE_KEY_PREFIX": "superset_",
    "CACHE_REDIS_HOST": REDIS_HOST,
    "CACHE_REDIS_PORT": REDIS_PORT,
    "CACHE_REDIS_DB": REDIS_RESULTS_DB,
}
DATA_CACHE_CONFIG = CACHE_CONFIG
THUMBNAIL_CACHE_CONFIG = CACHE_CONFIG


class CeleryConfig:
    broker_url = f"redis://{REDIS_HOST}:{REDIS_PORT}/{REDIS_CELERY_DB}"
    imports = (
        "superset.sql_lab",
        "superset.tasks.scheduler",
        "superset.tasks.thumbnails",
        "superset.tasks.cache",
    )
    result_backend = f"redis://{REDIS_HOST}:{REDIS_PORT}/{REDIS_RESULTS_DB}"
    worker_prefetch_multiplier = 1
    task_acks_late = False
    beat_schedule = {
        "reports.scheduler": {
            "task": "reports.scheduler",
            "schedule": crontab(minute="*", hour="*"),
        },
        "reports.prune_log": {
            "task": "reports.prune_log",
            "schedule": crontab(minute=10, hour=0),
        },
    }


CELERY_CONFIG = CeleryConfig
PY

cat <<'LAUNCHER_EOF' >/usr/local/bin/apache-superset
#!/usr/bin/env bash
set -euo pipefail

APACHE_SUPERSET_BASE="/opt/apache-superset"
APACHE_SUPERSET_PYTHON="${APACHE_SUPERSET_BASE}/.venv/bin/python"
APACHE_SUPERSET_LIBEXEC="${APACHE_SUPERSET_BASE}/libexec"
APACHE_SUPERSET_SAMPLE="${APACHE_SUPERSET_BASE}/share/superset_config.py.sample"
APACHE_SUPERSET_VAR_DEFAULT="${APACHE_SUPERSET_BASE}/var/apache-superset"

apache_superset_usage() {
  cat <<'USAGE'
Usage: apache-superset [command] [args]

  (no args) or `start`
      run the Gunicorn web server (gthread worker) on
      SUPERSET_BIND_ADDRESS:SUPERSET_PORT (defaults 127.0.0.1:18126)
  db upgrade | init | fab ... | <superset cli args>
      pass through to the bundled Superset CLI
  worker
      run a Celery worker
  beat
      run Celery beat
USAGE
}

case "${1:-}" in
  -h|--help)
    apache_superset_usage
    exit 0
    ;;
  --version)
    ver="$(cat "${APACHE_SUPERSET_BASE}/.installed-version" 2>/dev/null || "$APACHE_SUPERSET_PYTHON" -c 'from importlib.metadata import version; print(version("apache-superset"))' 2>/dev/null || echo unknown)"
    printf 'apache-superset %s (upstream Apache Superset %s)\n' "$ver" "$ver"
    exit 0
    ;;
  *)
    ;;
esac

APACHE_SUPERSET_VAR="${SUPERSET_VAR:-$APACHE_SUPERSET_VAR_DEFAULT}"
APACHE_SUPERSET_CONFIG="${SUPERSET_CONFIG_PATH:-$APACHE_SUPERSET_VAR/superset_config.py}"

if [[ ! -f "$APACHE_SUPERSET_CONFIG" ]]; then
  printf 'apache-superset: error: config file not found: %s\n' "$APACHE_SUPERSET_CONFIG" >&2
  printf 'Create it (mode 600) from %s and set a strong SECRET_KEY, SQLALCHEMY_DATABASE_URI and Redis settings.\n' "$APACHE_SUPERSET_SAMPLE" >&2
  exit 1
fi
if [[ ! -r "$APACHE_SUPERSET_CONFIG" ]]; then
  printf 'apache-superset: error: config file is not readable: %s\n' "$APACHE_SUPERSET_CONFIG" >&2
  exit 1
fi
if grep -Eq '^[[:space:]]*SECRET_KEY[[:space:]]*=[[:space:]]*"CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET"' "$APACHE_SUPERSET_CONFIG"; then
  printf 'apache-superset: error: %s still contains the placeholder SECRET_KEY.\n' "$APACHE_SUPERSET_CONFIG" >&2
  exit 1
fi
if grep -q 'CHANGE_ME@127.0.0.1:5432/superset' "$APACHE_SUPERSET_CONFIG"; then
  printf 'apache-superset: error: %s still contains the placeholder database password.\n' "$APACHE_SUPERSET_CONFIG" >&2
  exit 1
fi

export SUPERSET_CONFIG_PATH="$APACHE_SUPERSET_CONFIG"
export SUPERSET_HOME="${SUPERSET_HOME:-$APACHE_SUPERSET_VAR}"
export SUPERSET_ENV="${SUPERSET_ENV:-production}"
mkdir -p "$SUPERSET_HOME"
cd "$SUPERSET_HOME"

case "${1:-start}" in
  start)
    shift || true
    bind_address="${SUPERSET_BIND_ADDRESS:-127.0.0.1}"
    bind_port="${SUPERSET_PORT:-18126}"
    exec "$APACHE_SUPERSET_PYTHON" -m gunicorn \
      --bind "${bind_address}:${bind_port}" \
      --access-logfile "${ACCESS_LOG_FILE:--}" \
      --error-logfile "${ERROR_LOG_FILE:--}" \
      --workers "${SERVER_WORKER_AMOUNT:-1}" \
      --worker-class "${SERVER_WORKER_CLASS:-gthread}" \
      --threads "${SERVER_THREADS_AMOUNT:-20}" \
      --log-level "${GUNICORN_LOGLEVEL:-info}" \
      --timeout "${GUNICORN_TIMEOUT:-60}" \
      --keep-alive "${GUNICORN_KEEPALIVE:-2}" \
      --max-requests "${WORKER_MAX_REQUESTS:-0}" \
      --max-requests-jitter "${WORKER_MAX_REQUESTS_JITTER:-0}" \
      --limit-request-line "${SERVER_LIMIT_REQUEST_LINE:-0}" \
      --limit-request-field_size "${SERVER_LIMIT_REQUEST_FIELD_SIZE:-0}" \
      "superset.app:create_app()" "$@"
    ;;
  worker)
    shift
    exec "$APACHE_SUPERSET_PYTHON" -m celery \
      --app=superset.tasks.celery_app:app worker -O fair -l INFO \
      --concurrency="${CELERYD_CONCURRENCY:-2}" "$@"
    ;;
  beat)
    shift
    exec "$APACHE_SUPERSET_PYTHON" -m celery \
      --app=superset.tasks.celery_app:app beat \
      --pidfile="${CELERYBEAT_PIDFILE:-$SUPERSET_HOME/celerybeat.pid}" \
      -l INFO -s "$SUPERSET_HOME/celerybeat-schedule" "$@"
    ;;
  *)
    exec "$APACHE_SUPERSET_PYTHON" "${APACHE_SUPERSET_LIBEXEC}/superset-cli.py" "$@"
    ;;
esac
LAUNCHER_EOF
chmod 0755 /usr/local/bin/apache-superset
msg_ok "Installed Apache Superset ${APACHE_SUPERSET_VERSION}"

msg_info "Seeding Apache Superset configuration and PostgreSQL database"
apache_superset_seeded_config=0
if [[ -s "$APACHE_SUPERSET_CONFIG_FILE" ]]; then
  chmod 600 "$APACHE_SUPERSET_CONFIG_FILE"
  msg_info "Existing ${APACHE_SUPERSET_CONFIG_FILE} preserved; secrets not regenerated"
else
  apache_superset_db_password="$(openssl rand -hex 32)"
  apache_superset_secret_key="$(openssl rand -base64 42 | tr -d '\n')"
  apache_superset_admin_password="$(openssl rand -hex 16)"
  (
    umask 077
    : >"$APACHE_SUPERSET_CREDS_FILE"
  )
  PG_DB_NAME="superset" PG_DB_USER="superset" PG_DB_PASS="$apache_superset_db_password" PG_DB_CREDS_FILE="$APACHE_SUPERSET_CREDS_FILE" setup_postgresql_db
  chmod 600 "$APACHE_SUPERSET_CREDS_FILE"
  if ! apache_superset_seed_config "$APACHE_SUPERSET_SAMPLE_CONFIG" "$APACHE_SUPERSET_CONFIG_FILE" "$apache_superset_secret_key" "$apache_superset_db_password"; then
    msg_error "Failed to seed ${APACHE_SUPERSET_CONFIG_FILE} from ${APACHE_SUPERSET_SAMPLE_CONFIG}; the sample is missing or still contains placeholders."
    exit 1
  fi
  (
    umask 077
    {
      printf '# Apache Superset operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf 'DATABASE_NAME=superset\n'
      printf 'DATABASE_USER=superset\n'
      printf 'DATABASE_PASSWORD=%s\n' "$apache_superset_db_password"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_EMAIL=admin@superset.com\n'
      printf 'ADMIN_PASSWORD=%s\n' "$apache_superset_admin_password"
      printf '# SECRET_KEY lives in %s (mode 0600); never rotate it casually because it encrypts stored database credentials.\n' "$APACHE_SUPERSET_CONFIG_FILE"
    } >>"$APACHE_SUPERSET_CREDS_FILE"
  )
  chmod 600 "$APACHE_SUPERSET_CREDS_FILE"
  apache_superset_seeded_config=1
  unset apache_superset_db_password apache_superset_secret_key
  msg_ok "Generated Apache Superset secrets into ${APACHE_SUPERSET_CONFIG_FILE} and ${APACHE_SUPERSET_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$APACHE_SUPERSET_CONFIG_FILE"

msg_info "Seeding Apache Superset service environment"
if apache_superset_seed_env_file "$APACHE_SUPERSET_ENV_FILE" "$APACHE_SUPERSET_VAR_DIR" "$APACHE_SUPERSET_CONFIG_FILE" "$APACHE_SUPERSET_HOST" "$APACHE_SUPERSET_PORT"; then
  msg_ok "Created ${APACHE_SUPERSET_ENV_FILE} (mode 0600)"
else
  msg_info "Existing ${APACHE_SUPERSET_ENV_FILE} preserved; bind/port and service environment not rewritten"
fi
chmod 600 "$APACHE_SUPERSET_ENV_FILE"

msg_info "Initializing Apache Superset database schema"
if ! apache_superset_run_cli db upgrade; then
  msg_error "Apache Superset db upgrade failed; the service was not enabled. Check: journalctl -u postgresql and ${APACHE_SUPERSET_CONFIG_FILE}"
  exit 1
fi
msg_ok "Apache Superset database schema initialized"

if [[ "$apache_superset_seeded_config" == "1" ]]; then
  msg_info "Creating Apache Superset admin user"
  if ! apache_superset_run_cli fab create-admin \
    --username admin \
    --email admin@superset.com \
    --password "$apache_superset_admin_password" \
    --firstname Superset \
    --lastname Admin; then
    msg_error "Apache Superset admin user creation failed; the service was not enabled."
    exit 1
  fi
  unset apache_superset_admin_password
  msg_ok "Created Apache Superset admin user (username admin; password stored in ${APACHE_SUPERSET_CREDS_FILE}, mode 0600, never printed)"
fi

msg_info "Syncing Apache Superset roles and permissions"
if ! apache_superset_run_cli init; then
  msg_error "Apache Superset init failed; the service was not enabled."
  exit 1
fi
msg_ok "Synced Apache Superset roles and permissions"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/apache-superset.service
[Unit]
Description=Apache Superset business intelligence web application (Gunicorn)
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${APACHE_SUPERSET_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/apache-superset
WorkingDirectory=${APACHE_SUPERSET_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q apache-superset
systemctl restart apache-superset
msg_ok "Created Service"

msg_info "Waiting for Apache Superset health probe"
if ! apache_superset_wait_for_health; then
  msg_error "Apache Superset did not pass the /health probe within 180 seconds on $(apache_superset_probe_host "$(apache_superset_env_host)"):$(apache_superset_env_port). Check: journalctl -u apache-superset"
  exit 1
fi
printf '%s\n' "$APACHE_SUPERSET_VERSION" >"$APACHE_SUPERSET_VERSION_FILE"
msg_ok "Apache Superset health probe passed"

msg_info "Note: the web service binds loopback 127.0.0.1:18126 in plain HTTP by default. For LAN or public use set SUPERSET_BIND_ADDRESS/SUPERSET_PORT in ${APACHE_SUPERSET_ENV_FILE}, put your own TLS reverse proxy on your public hostname in front, and restart: systemctl restart apache-superset. Do not expose the plain-HTTP bind raw to the internet."
msg_info "Warning: sign in as admin with the password in ${APACHE_SUPERSET_CREDS_FILE} (mode 0600, root only, never printed) and change it immediately. Keep ${APACHE_SUPERSET_CONFIG_FILE} (SECRET_KEY, SQLALCHEMY_DATABASE_URI, Redis cache config) and ${APACHE_SUPERSET_ENV_FILE} private and backed up together with the PostgreSQL data; the installer and updater preserve existing files and never regenerate secrets over them."
msg_info "Note: PostgreSQL 17 and Redis run in this container (database and user superset, Redis on loopback); Celery worker and beat (alerts/reports, async SQL Lab, thumbnails) are not started by the web service: run apache-superset worker / apache-superset beat with ${APACHE_SUPERSET_ENV_FILE} when needed. Chromium/Chrome for report screenshots and optional third-party database driver extras are not bundled."

motd_ssh
customize
cleanup_lxc
