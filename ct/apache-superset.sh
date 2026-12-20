#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/apache/superset

APP="Apache Superset"
var_tags="${var_tags:-analytics;bi;dashboard}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Optional bind overrides, honoured the same way in ct and install:
# empty keeps the loopback bind 127.0.0.1:18126 (plain HTTP; put a TLS
# reverse proxy in front for non-loopback use).
export var_apache_superset_host="${var_apache_superset_host:-}"
export var_apache_superset_port="${var_apache_superset_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/apache-superset-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Apache Superset"
# would strip the space to apachesuperset and miss the hyphenated slug).
NSAPP="apache-superset"
var_install="${NSAPP}-install"
color
catch_errors

APACHE_SUPERSET_BASE_DIR="/opt/apache-superset"
APACHE_SUPERSET_VENV_DIR="${APACHE_SUPERSET_BASE_DIR}/.venv"
APACHE_SUPERSET_VAR_DIR="${APACHE_SUPERSET_BASE_DIR}/var/apache-superset"
APACHE_SUPERSET_CONFIG_FILE="${APACHE_SUPERSET_VAR_DIR}/superset_config.py"
APACHE_SUPERSET_ENV_FILE="${APACHE_SUPERSET_BASE_DIR}/apache-superset.env"
APACHE_SUPERSET_VERSION_FILE="${APACHE_SUPERSET_BASE_DIR}/.installed-version"

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed non-secret keys.
apache_superset_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$APACHE_SUPERSET_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind address from the env file (operator-editable after install),
# falling back to loopback 127.0.0.1 when unset or malformed.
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
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# Port from the env file (operator-editable after install), falling
# back to 18126 when unset or malformed.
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
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18126"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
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

# One bounded probe of the upstream health route. Superset's
# superset/views/health.py answers GET /health with HTTP 200 and body
# "OK" once the app is serving (the same route upstream's Docker
# healthcheck uses).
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

# Run the packaged Superset CLI against the stable operator config;
# secrets stay in the mode-0600 file and are never printed.
apache_superset_run_cli() {
  SUPERSET_VAR="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_HOME="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_CONFIG_PATH="$APACHE_SUPERSET_CONFIG_FILE" \
    SUPERSET_ENV=production \
    /usr/local/bin/apache-superset "$@"
}

# Roll back the staged virtualenv, restore config/env backup if taken,
# restart the previous version, and probe /health.
apache_superset_rollback_and_probe() {
  local backup_dir="$1"
  rm -rf "$APACHE_SUPERSET_VENV_DIR"
  if [[ -d "${APACHE_SUPERSET_VENV_DIR}.previous" ]]; then
    mv "${APACHE_SUPERSET_VENV_DIR}.previous" "$APACHE_SUPERSET_VENV_DIR" || true
  fi
  if [[ -n "$backup_dir" && -d "$backup_dir" ]]; then
    if [[ -f "${backup_dir}/superset_config.py" ]]; then
      cp -a "${backup_dir}/superset_config.py" "$APACHE_SUPERSET_CONFIG_FILE" || true
      chmod 600 "$APACHE_SUPERSET_CONFIG_FILE" || true
    fi
    if [[ -f "${backup_dir}/apache-superset.env" ]]; then
      cp -a "${backup_dir}/apache-superset.env" "$APACHE_SUPERSET_ENV_FILE" || true
      chmod 600 "$APACHE_SUPERSET_ENV_FILE" || true
    fi
  fi
  systemctl restart apache-superset || true
  if apache_superset_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /health probe; check journalctl -u apache-superset"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "${APACHE_SUPERSET_VENV_DIR}/bin/python" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$APACHE_SUPERSET_ENV_FILE" || ! -s "$APACHE_SUPERSET_CONFIG_FILE" ]]; then
    msg_error "Apache Superset env/config not found (${APACHE_SUPERSET_ENV_FILE}, ${APACHE_SUPERSET_CONFIG_FILE}); reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x /usr/local/bin/apache-superset ]]; then
    msg_error "apache-superset launcher not found at /usr/local/bin/apache-superset; reinstall ${APP}."
    exit 1
  fi

  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    msg_error "uv is required on PATH to update ${APP}; reinstall ${APP} to provision it."
    exit 1
  fi

  local target_version="${APACHE_SUPERSET_VERSION:-latest}"
  if [[ "$target_version" == "latest" ]]; then
    msg_info "Checking PyPI for the latest ${APP} release"
    target_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
      "https://pypi.org/pypi/apache-superset/json" 2>/dev/null | jq -r '.info.version // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$target_version" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Could not resolve a valid target version for ${APP} (got: ${target_version:-empty})."
    exit 1
  fi

  local installed_version=""
  installed_version="$(cat "$APACHE_SUPERSET_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$installed_version" == "$target_version" && -x "${APACHE_SUPERSET_VENV_DIR}/bin/gunicorn" ]]; then
    msg_ok "Already on ${APP} ${target_version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${target_version} via uv (service stays running)"
  local staging_venv="${APACHE_SUPERSET_VENV_DIR}.next"
  rm -rf "$staging_venv"
  if ! $STD uv venv "$staging_venv" --python 3.12; then
    rm -rf "$staging_venv"
    msg_error "Failed to create staging virtualenv for ${APP} ${target_version}; current version unchanged"
    exit 1
  fi
  if ! $STD uv pip install --python "${staging_venv}/bin/python" --no-cache \
    "apache-superset==${target_version}" \
    "flask-caching==2.3.1" \
    psycopg2-binary \
    gunicorn \
    celery \
    redis \
    rich; then
    rm -rf "$staging_venv"
    msg_error "Failed to install ${APP} ${target_version} packages into staging venv; current version unchanged"
    exit 1
  fi
  msg_ok "Staged ${APP} ${target_version}"

  local backup_dir="${APACHE_SUPERSET_BASE_DIR}/.update-backup-$$"
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir"
  if ! cp -a "$APACHE_SUPERSET_CONFIG_FILE" "${backup_dir}/superset_config.py" ||
    ! cp -a "$APACHE_SUPERSET_ENV_FILE" "${backup_dir}/apache-superset.env"; then
    rm -rf "$backup_dir" "$staging_venv"
    msg_error "Failed to back up ${APP} configuration; aborting before stopping service"
    exit 1
  fi

  msg_info "Stopping Service"
  systemctl stop apache-superset || true
  msg_ok "Stopped Service"

  rm -rf "${APACHE_SUPERSET_VENV_DIR}.previous"
  if [[ -d "$APACHE_SUPERSET_VENV_DIR" ]]; then
    if ! mv "$APACHE_SUPERSET_VENV_DIR" "${APACHE_SUPERSET_VENV_DIR}.previous"; then
      rm -rf "$staging_venv" "$backup_dir"
      systemctl start apache-superset || true
      msg_error "Failed to park previous ${APP} virtualenv; restarted previous version"
      exit 1
    fi
  fi
  if ! mv "$staging_venv" "$APACHE_SUPERSET_VENV_DIR"; then
    apache_superset_rollback_and_probe "$backup_dir"
    rm -rf "$backup_dir"
    exit 1
  fi

  msg_info "Applying Apache Superset schema migrations and roles"
  if ! apache_superset_run_cli db upgrade; then
    msg_error "${APP} db upgrade failed on ${target_version}; rolling back"
    apache_superset_rollback_and_probe "$backup_dir"
    rm -rf "$backup_dir"
    exit 1
  fi
  if ! apache_superset_run_cli init; then
    msg_error "${APP} init failed on ${target_version}; rolling back"
    apache_superset_rollback_and_probe "$backup_dir"
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Applied Apache Superset schema migrations and roles"

  msg_info "Restarting Service"
  if ! systemctl restart apache-superset; then
    msg_error "Failed to restart ${APP} on ${target_version}; rolling back"
    apache_superset_rollback_and_probe "$backup_dir"
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  msg_info "Waiting for Apache Superset health probe"
  if apache_superset_wait_for_health; then
    printf '%s\n' "$target_version" >"$APACHE_SUPERSET_VERSION_FILE"
    rm -rf "${APACHE_SUPERSET_VENV_DIR}.previous" "$backup_dir"
    msg_ok "Updated successfully to ${target_version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /health probe on ${target_version}; rolling back"
  apache_superset_rollback_and_probe "$backup_dir"
  rm -rf "$backup_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Apache Superset dashboard: port 18126 on the container address, plain HTTP (the Gunicorn service has no TLS listener configured).${CL}"
echo -e "${INFO}${YW} Admin credentials were generated randomly at install time and written with the generated PostgreSQL password to /root/apache-superset-credentials.txt (mode 0600, root only, never printed here). Sign in and change the admin password after first use.${CL}"
echo -e "${INFO}${YW} Operator config: /opt/apache-superset/var/apache-superset/superset_config.py (mode 0600; SECRET_KEY, database URI, Redis settings); service env: /opt/apache-superset/apache-superset.env. Keep SECRET_KEY stable across reinstalls because it encrypts stored database credentials, and back up the config and credential files with the PostgreSQL data.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18126 in plain HTTP by default. For LAN or public use, set SUPERSET_BIND_ADDRESS/SUPERSET_PORT in the env file and put your own TLS reverse proxy in front; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Celery worker and beat (alerts/reports, async SQL Lab, thumbnails) are not started by the web service; run apache-superset worker / apache-superset beat with the env file when you need them. Chromium/Chrome for report screenshots and optional third-party database driver extras are not bundled.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update stage a fresh uv CPython 3.12 virtualenv from PyPI before stopping the service, back up config/env, run db upgrade + init, and gate on the /health probe with automatic rollback. Licence: Apache-2.0 with bundled third-party NOTICE subcomponents.${CL}"
