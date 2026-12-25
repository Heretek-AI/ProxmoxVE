#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MISP/MISP

APP="MISP"
var_tags="${var_tags:-security;threat-intel;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_misp_host="${var_misp_host:-}"
export var_misp_port="${var_misp_port:-}"
export var_misp_base_url="${var_misp_base_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/misp-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="misp"
var_install="${NSAPP}-install"
color
catch_errors

MISP_ENV_FILE="/opt/misp/misp.env"
MISP_SRC_DIR="/opt/misp/src"
MISP_SHARE_DIR="/opt/misp/share/misp"
MISP_VERSION_FILE="/opt/misp/version"
MISP_PORT="${MISP_PORT:-18141}"
MISP_REPO="MISP/MISP"

misp_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MISP_ENV_FILE" 2>/dev/null | tail -n 1
}

misp_config_host() {
  local host=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    host="$(misp_env_value MISP_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

misp_config_port() {
  local port=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    port="$(misp_env_value MISP_PORT)"
  fi
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    printf '%s\n' "$MISP_PORT"
    return 0
  fi
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    port="$MISP_PORT"
  fi
  printf '%s\n' "$port"
}

misp_wait_for_login() {
  local host port deadline probe_url code
  host="$(misp_config_host)"
  port="$(misp_config_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="http://127.0.0.1:${port}/users/login"
    ;;
  *)
    probe_url="${host}:${port}/users/login"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    200 | 301 | 302 | 303)
      return 0
      ;;
    *) ;;
    esac
    sleep 3
  done
  return 1
}

misp_with_env() {
  (
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
      key="${line%%=*}"
      val="${line#*=}"
      if [[ ${#val} -ge 2 && "${val:0:1}" == "'" && "${val: -1}" == "'" ]]; then
        val="${val:1:${#val}-2}"
      elif [[ ${#val} -ge 2 && "${val:0:1}" == '"' && "${val: -1}" == '"' ]]; then
        val="${val:1:${#val}-2}"
      fi
      [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && export "$key=$val"
    done <"$MISP_ENV_FILE"
    "$@"
  )
}

misp_resolve_latest_version() {
  local tags_json latest_tag
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${MISP_REPO}/tags?per_page=30")" || return 1
  latest_tag="$(jq -r '.[].name // empty' <<<"$tags_json" \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V \
    | tail -n 1)"
  [[ -n "$latest_tag" ]] || return 1
  printf '%s\n' "${latest_tag#v}"
}

misp_runtime_home() {
  local home=""
  home="$(misp_with_env sh -c 'printf "%s" "${MISP_HOME:-}"' 2>/dev/null || true)"
  if [[ -z "$home" ]]; then
    home="/opt/misp/var/misp"
  fi
  case "$home" in
  /*) printf '%s\n' "$home" ;;
  *) printf '%s\n' "/opt/misp/var/misp" ;;
  esac
}

misp_rollback_and_probe() {
  local misp_home=""
  rm -rf "${MISP_SRC_DIR}.stage" "${MISP_SHARE_DIR}.stage"
  if [[ -d "${MISP_SRC_DIR}.bak" ]]; then
    rm -rf "$MISP_SRC_DIR"
    mv "${MISP_SRC_DIR}.bak" "$MISP_SRC_DIR" || true
  fi
  if [[ -d "${MISP_SHARE_DIR}.bak" ]]; then
    rm -rf "$MISP_SHARE_DIR"
    mv "${MISP_SHARE_DIR}.bak" "$MISP_SHARE_DIR" || true
  fi
  misp_home="$(misp_runtime_home 2>/dev/null || true)"
  [[ -n "$misp_home" ]] || misp_home="/opt/misp/var/misp"
  if [[ -d "${misp_home}/app.bak" ]]; then
    rm -rf "${misp_home}/app"
    mv "${misp_home}/app.bak" "${misp_home}/app" || true
  fi
  systemctl restart misp || true
  if misp_wait_for_login; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /users/login probe; check journalctl -u misp"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/misp || ! -d "$MISP_SRC_DIR/app" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$MISP_ENV_FILE" ]]; then
    msg_error "MISP env file ${MISP_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local version current_version
  msg_info "Checking latest ${APP} tag on GitHub"
  if ! version="$(misp_resolve_latest_version)"; then
    msg_error "Failed to resolve latest ${APP} release tag from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$MISP_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$MISP_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir repo_dir src_stage share_stage meta_file
  work_dir="$(mktemp -d)"
  repo_dir="${work_dir}/repo"
  src_stage="${MISP_SRC_DIR}.stage"
  share_stage="${MISP_SHARE_DIR}.stage"
  rm -rf "$src_stage" "$share_stage"

  msg_info "Cloning and staging ${APP} ${version} with submodules"
  if ! git clone --branch "v${version}" --depth 1 --recurse-submodules --shallow-submodules \
    "https://github.com/${MISP_REPO}.git" "$repo_dir"; then
    rm -rf "$work_dir"
    msg_error "Failed to clone ${APP} v${version}."
    exit 1
  fi

  if [[ -f "${repo_dir}/app/composer.phar" ]]; then
    if ! (
      cd "${repo_dir}/app"
      HOME="$work_dir" COMPOSER_HOME="${work_dir}/.composer" COMPOSER_ALLOW_SUPERUSER=1 \
        php composer.phar install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-progress
    ); then
      rm -rf "$work_dir"
      msg_error "Composer install failed for ${APP} ${version}."
      exit 1
    fi
  else
    if ! (
      cd "${repo_dir}/app"
      HOME="$work_dir" COMPOSER_HOME="${work_dir}/.composer" COMPOSER_ALLOW_SUPERUSER=1 \
        composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-progress
    ); then
      rm -rf "$work_dir"
      msg_error "Composer install failed for ${APP} ${version}."
      exit 1
    fi
  fi

  if [[ ! -f "${repo_dir}/app/Vendor/autoload.php" || ! -f "${repo_dir}/app/Lib/cakephp/lib/Cake/bootstrap.php" ]]; then
    rm -rf "$work_dir"
    msg_error "MISP ${version} staging tree is incomplete (missing Vendor/autoload.php or CakePHP)."
    exit 1
  fi

  rm -rf "${repo_dir}/app/Test" "${repo_dir}/app/composer.phar"
  mkdir -p "$src_stage" "$share_stage"
  cp -a "${repo_dir}/app" "${src_stage}/app"
  [[ -d "${repo_dir}/PyMISP" ]] && cp -a "${repo_dir}/PyMISP" "${src_stage}/PyMISP"
  for meta_file in VERSION.json describeTypes.json db_schema.json; do
    [[ -f "${repo_dir}/${meta_file}" ]] && cp -a "${repo_dir}/${meta_file}" "${src_stage}/${meta_file}"
  done
  for meta_file in INSTALL/POSTGRESQL.sql INSTALL/MARIADB.sql INSTALL/MYSQL.sql requirements.txt VERSION.json LICENSE; do
    [[ -f "${repo_dir}/${meta_file}" ]] && cp -a "${repo_dir}/${meta_file}" "${share_stage}/"
  done
  rm -rf "$work_dir"
  chmod -R a+rX "$src_stage" "$share_stage"
  msg_ok "Staged ${APP} ${version}"

  local misp_home="" deployed_app=""
  misp_home="$(misp_runtime_home 2>/dev/null || true)"
  [[ -n "$misp_home" ]] || misp_home="$MISP_HOME_DIR"
  deployed_app="${misp_home}/app"
  msg_info "Backing up deployed ${APP} application"
  if [[ -d "$deployed_app" ]]; then
    rm -rf "${deployed_app}.bak"
    if ! cp -a "$deployed_app" "${deployed_app}.bak"; then
      msg_error "Failed to back up deployed ${APP} application; running installation untouched"
      exit 1
    fi
  fi

  msg_info "Stopping service, swapping tree, and running MISP database migrations"
  systemctl stop misp || true
  rm -rf "${MISP_SRC_DIR}.bak" "${MISP_SHARE_DIR}.bak"
  mv "$MISP_SRC_DIR" "${MISP_SRC_DIR}.bak" || {
    misp_rollback_and_probe
    exit 1
  }
  mv "$src_stage" "$MISP_SRC_DIR" || {
    misp_rollback_and_probe
    exit 1
  }
  if [[ -d "$MISP_SHARE_DIR" ]]; then
    mv "$MISP_SHARE_DIR" "${MISP_SHARE_DIR}.bak" || true
  fi
  mv "$share_stage" "$MISP_SHARE_DIR" || {
    misp_rollback_and_probe
    exit 1
  }
  if ! misp_with_env /usr/local/bin/misp migrate; then
    msg_error "MISP migrations (cake Admin runUpdates) failed on ${version}; rolling back"
    misp_rollback_and_probe
    exit 1
  fi
  msg_ok "MISP database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart misp; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    misp_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if misp_wait_for_login; then
    if [[ -x /usr/local/bin/misp ]]; then
      sed -i -E "s|^MISP_VERSION=\"[^\"]*\"|MISP_VERSION=\"${version}\"|" /usr/local/bin/misp
    fi
    printf '%s\n' "$version" >"$MISP_VERSION_FILE"
    rm -rf "${MISP_SRC_DIR}.bak" "${MISP_SHARE_DIR}.bak" "${deployed_app}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /users/login probe on ${version}; rolling back"
  misp_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} MISP login (plain HTTP on loopback inside the container; no TLS listener configured here):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18141/${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/misp/misp.env (mode 0600); operator copy with the generated admin/database credentials: /root/misp-credentials.txt (mode 0600, root only, never printed here). The seeded admin account is admin@admin.test; change the generated password immediately on first login.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user misp) and Redis caches MISP data; the generated database password lives only in the files above and is never regenerated over an existing env file.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18141 by default (MISP_HOST/MISP_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; set MISP_SETTING_MISP__baseurl in the env file to that origin and restart MISP.${CL}"
echo -e "${INFO}${YW} Background workers, Supervisor, GPG key generation, S/MIME/email, Python STIX modules and ZeroMQ are not bundled: MISP_SETTING_MISP__background_jobs defaults to false (synchronous mode). Taxonomies/warninglists/galaxies can be ingested later with: misp cake Admin updateJSON.${CL}"
