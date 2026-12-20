#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mantisbt/mantisbt

APP="MantisBT"
var_tags="${var_tags:-bug-tracker;issue-tracker;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_mantisbt_host="${var_mantisbt_host:-}"
export var_mantisbt_port="${var_mantisbt_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mantisbt-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mantisbt"
var_install="${NSAPP}-install"
color
catch_errors

# Stable config, uploads, and env live outside the application tree.
MANTISBT_ENV_FILE="/opt/mantisbt/mantisbt.env"
MANTISBT_APP_DIR="/opt/mantisbt/app"
MANTISBT_SHARE_DIR="/opt/mantisbt/share/mantisbt"
MANTISBT_VERSION_FILE="/opt/mantisbt/version"
MANTISBT_DEFAULT_HOST="127.0.0.1"
MANTISBT_DEFAULT_PORT="18059"
MANTISBT_REPO="mantisbt/mantisbt"

mantisbt_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MANTISBT_ENV_FILE" 2>/dev/null | tail -n 1
}

mantisbt_env_host() {
  local host=""
  if [[ -s "$MANTISBT_ENV_FILE" ]]; then
    host="$(mantisbt_env_value MANTISBT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="$MANTISBT_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

mantisbt_env_port() {
  local port=""
  if [[ -s "$MANTISBT_ENV_FILE" ]]; then
    port="$(mantisbt_env_value MANTISBT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$MANTISBT_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MANTISBT_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

mantisbt_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

mantisbt_probe_once() {
  local probe_url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  200 | 301 | 302 | 303 | 307 | 308)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

mantisbt_wait_for_probe() {
  local host port probe_host deadline probe_url
  host="$(mantisbt_env_host)"
  port="$(mantisbt_env_port)"
  probe_host="$(mantisbt_probe_host "$host")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if mantisbt_probe_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

mantisbt_resolve_latest_version() {
  local tags_json latest_tag
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${MANTISBT_REPO}/tags?per_page=30")" || return 1
  latest_tag="$(jq -r '.[].name // empty' <<<"$tags_json" \
    | grep -E '^release-[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V \
    | tail -n 1)"
  [[ -n "$latest_tag" ]] || return 1
  printf '%s\n' "${latest_tag#release-}"
}

mantisbt_rollback_and_probe() {
  local backup_dir="${MANTISBT_APP_DIR}.bak"
  rm -rf "${MANTISBT_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$MANTISBT_APP_DIR"
    mv "$backup_dir" "$MANTISBT_APP_DIR" || true
  fi
  if [[ -s "${MANTISBT_SHARE_DIR}/config_inc.php.sample.bak" ]]; then
    mv "${MANTISBT_SHARE_DIR}/config_inc.php.sample.bak" "${MANTISBT_SHARE_DIR}/config_inc.php.sample" || true
  fi
  systemctl restart mantisbt || true
  if mantisbt_wait_for_probe; then
    msg_error "Rolled back to the previous ${APP} version (responding again); the update itself failed"
  else
    msg_error "Rollback version also failed the frontend probe; check journalctl -u mantisbt"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/mantisbt || ! -d "$MANTISBT_APP_DIR" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$MANTISBT_ENV_FILE" ]]; then
    msg_error "MantisBT env file ${MANTISBT_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local version current_version
  msg_info "Checking latest ${APP} tag on GitHub"
  if ! version="$(mantisbt_resolve_latest_version)"; then
    msg_error "Failed to resolve latest ${APP} release tag from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$MANTISBT_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$MANTISBT_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir stage_dir archive tarball_url
  work_dir="$(mktemp -d)"
  archive="${work_dir}/mantisbt.tar.gz"
  stage_dir="${MANTISBT_APP_DIR}.stage"
  tarball_url="https://github.com/${MANTISBT_REPO}/archive/refs/tags/release-${version}.tar.gz"
  rm -rf "$stage_dir"

  msg_info "Downloading and building ${APP} ${version} in staging"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
    rm -rf "$work_dir"
    msg_error "Failed to download ${APP} ${version} archive."
    exit 1
  fi
  mkdir -p "$stage_dir"
  if ! tar -xzf "$archive" -C "$stage_dir" --strip-components=1; then
    rm -rf "$work_dir" "$stage_dir"
    msg_error "Failed to extract ${APP} ${version} archive."
    exit 1
  fi
  rm -rf "$work_dir"
  if ! COMPOSER_ALLOW_SUPERUSER=1 composer install \
    --working-dir="$stage_dir" \
    --no-dev \
    --prefer-dist \
    --optimize-autoloader \
    --no-interaction; then
    rm -rf "$stage_dir"
    msg_error "Composer dependency installation failed for ${APP} ${version}."
    exit 1
  fi
  rm -rf \
    "${stage_dir}/.github" "${stage_dir}/.gitignore" "${stage_dir}/.travis.yml" \
    "${stage_dir}/.mailmap" "${stage_dir}/.imgbotconfig" "${stage_dir}/.composer-home" \
    "${stage_dir}/build" "${stage_dir}/docbook" "${stage_dir}/tests" \
    "${stage_dir}/composer.json" "${stage_dir}/composer.lock" \
    "${stage_dir}/api/rest/generated"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP} and swapping application tree"
  systemctl stop mantisbt || true
  rm -rf "${MANTISBT_APP_DIR}.bak" "${MANTISBT_SHARE_DIR}/config_inc.php.sample.bak"
  mv "$MANTISBT_APP_DIR" "${MANTISBT_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    mantisbt_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$MANTISBT_APP_DIR" || {
    mantisbt_rollback_and_probe
    exit 1
  }
  if [[ -f "${MANTISBT_SHARE_DIR}/config_inc.php.sample" ]]; then
    cp -a "${MANTISBT_SHARE_DIR}/config_inc.php.sample" "${MANTISBT_SHARE_DIR}/config_inc.php.sample.bak"
  fi
  if [[ -s "${MANTISBT_APP_DIR}/config/config_inc.php.sample" ]]; then
    mkdir -p "$MANTISBT_SHARE_DIR"
    cp -a "${MANTISBT_APP_DIR}/config/config_inc.php.sample" "${MANTISBT_SHARE_DIR}/config_inc.php.sample"
  fi
  if [[ -x /usr/local/bin/mantisbt ]]; then
    sed -i -E "s|^MANTISBT_VERSION=\"[^\"]*\"|MANTISBT_VERSION=\"${version}\"|" /usr/local/bin/mantisbt || true
  fi
  msg_ok "Swapped ${APP} application tree"

  msg_info "Restarting Service"
  if ! systemctl restart mantisbt; then
    msg_error "Failed to restart ${APP} on version ${version}; rolling back"
    mantisbt_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if mantisbt_wait_for_probe; then
    printf '%s\n' "$version" >"$MANTISBT_VERSION_FILE"
    rm -rf "${MANTISBT_APP_DIR}.bak" "${MANTISBT_SHARE_DIR}/config_inc.php.sample.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the frontend probe on ${version}; rolling back"
  mantisbt_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
# shellcheck disable=SC2016 # $g_path is MantisBT config syntax printed literally
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s MantisBT web UI (plain HTTP; the managed nginx/php-fpm launcher has no TLS listener configured):%s\n%s%shttp://127.0.0.1:18059/%s\n%s%s Runtime env file: /opt/mantisbt/mantisbt.env (mode 0600; MANTISBT_HOST/MANTISBT_PORT/MANTISBT_VAR). Site config: /opt/mantisbt/var/mantisbt/config/config_inc.php (mode 0600; generated database password and crypto master salt, never printed).%s\n%s%s Database: MariaDB runs in this container (database and user mantisbt); the generated password lives only in config_inc.php and /root/mantisbt-db-credentials.txt (both mode 0600, root only).%s\n%s%s One-time setup: open /admin/check/index.php, then run the web installer at /admin/install.php and click Install/Upgrade to create the schema. It creates the default administrator account with password root -- change it immediately. Afterwards remove /opt/mantisbt/app/admin (or block /admin/ at your reverse proxy); repeat after every upgrade.%s\n%s%s The service binds loopback 127.0.0.1:18059 by default and speaks plain HTTP. Front the port with a TLS reverse proxy on your public hostname and set $g_path in config_inc.php to the public URL; do not expose plain HTTP raw to the internet.%s\n%s%s Licence: GPL-2.0-or-later (upstream mantisbt/mantisbt).%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${BGN}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
