#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/moodle/moodle

APP="Moodle"
var_tags="${var_tags:-lms;education;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_moodle_host="${var_moodle_host:-}"
export var_moodle_port="${var_moodle_port:-}"
export var_moodle_wwwroot="${var_moodle_wwwroot:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/moodle-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="moodle"
var_install="${NSAPP}-install"
color
catch_errors

MOODLE_ENV_FILE="/opt/moodle/moodle.env"
MOODLE_APP_DIR="/opt/moodle/app"
MOODLE_VERSION_FILE="/opt/moodle/version"
MOODLE_DEFAULT_PORT="18128"
MOODLE_HEALTH_PATH="/login/index.php"
MOODLE_REPO="moodle/moodle"

moodle_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MOODLE_ENV_FILE" 2>/dev/null | tail -n 1
}

moodle_env_host() {
  local host=""
  if [[ -s "$MOODLE_ENV_FILE" ]]; then
    host="$(moodle_env_value MOODLE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

moodle_env_port() {
  local port=""
  if [[ -s "$MOODLE_ENV_FILE" ]]; then
    port="$(moodle_env_value MOODLE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MOODLE_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MOODLE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

moodle_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

moodle_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"<title>"* ]]
}

moodle_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(moodle_probe_host "$(moodle_env_host)")"
  port="$(moodle_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}${MOODLE_HEALTH_PATH}"
    ;;
  *)
    probe_url="${probe_host}:${port}${MOODLE_HEALTH_PATH}"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if moodle_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

moodle_resolve_latest_version() {
  local tags_json latest_tag
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${MOODLE_REPO}/tags?per_page=30")" || return 1
  latest_tag="$(jq -r '.[].name // empty' <<<"$tags_json" \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V \
    | tail -n 1)"
  [[ -n "$latest_tag" ]] || return 1
  printf '%s\n' "${latest_tag#v}"
}

moodle_write_config_stub() {
  local target_dir="$1"
  cat >"${target_dir}/config.php" <<'PHP'
<?php
// Root config stub redirecting to the persistent editable config outside the app tree.
$moodle_app_dir = getenv('MOODLE_APP_DIR');
if ($moodle_app_dir === false || $moodle_app_dir === '') {
    putenv('MOODLE_APP_DIR=' . __DIR__);
}
$moodle_config = getenv('MOODLE_CONFIG_FILE');
if ($moodle_config === false || $moodle_config === '') {
    $moodle_config = '/opt/moodle/config.php';
}
if (!is_file($moodle_config)) {
    fwrite(STDERR, "MOODLE_CONFIG_FILE does not exist: {$moodle_config}\n");
    exit (1);
}
require $moodle_config;
PHP
}

moodle_rollback_and_probe() {
  local backup_dir="${MOODLE_APP_DIR}.bak"
  rm -rf "${MOODLE_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$MOODLE_APP_DIR"
    mv "$backup_dir" "$MOODLE_APP_DIR" || true
  fi
  systemctl restart moodle || true
  if moodle_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the login health probe; check journalctl -u moodle"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/moodle || ! -f "$MOODLE_APP_DIR/public/index.php" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$MOODLE_ENV_FILE" ]]; then
    msg_error "Moodle env file ${MOODLE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local php_version=""
  php_version="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
  case "$php_version" in
  8.3.* | 8.4.*) ;;
  *)
    msg_error "Moodle requires PHP 8.3/8.4 on PATH (found: ${php_version:-none}); reinstall ${APP} to provision PHP 8.4."
    exit 1
    ;;
  esac

  local version current_version
  msg_info "Checking latest ${APP} tag on GitHub"
  if ! version="$(moodle_resolve_latest_version)"; then
    msg_error "Failed to resolve latest ${APP} release tag from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$MOODLE_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$MOODLE_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir stage_dir archive tarball_url
  work_dir="$(mktemp -d)"
  archive="${work_dir}/moodle.tar.gz"
  stage_dir="${MOODLE_APP_DIR}.stage"
  tarball_url="https://github.com/${MOODLE_REPO}/archive/refs/tags/v${version}.tar.gz"
  rm -rf "$stage_dir"

  msg_info "Downloading and staging ${APP} ${version}"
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
  if [[ ! -f "${stage_dir}/public/index.php" || ! -f "${stage_dir}/admin/cli/upgrade.php" ]]; then
    rm -rf "$stage_dir"
    msg_error "Extracted ${APP} ${version} archive is missing public/index.php or admin/cli/upgrade.php."
    exit 1
  fi
  moodle_write_config_stub "$stage_dir"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP} and swapping application tree"
  systemctl stop moodle || true
  rm -rf "${MOODLE_APP_DIR}.bak"
  mv "$MOODLE_APP_DIR" "${MOODLE_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    moodle_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$MOODLE_APP_DIR" || {
    moodle_rollback_and_probe
    exit 1
  }
  if [[ -x /usr/local/bin/moodle ]]; then
    sed -i -E "s|^MOODLE_VERSION=\"[^\"]*\"|MOODLE_VERSION=\"${version}\"|" /usr/local/bin/moodle || true
  fi
  msg_ok "Swapped ${APP} application tree"

  msg_info "Running Moodle database upgrade (admin/cli/upgrade.php)"
  if ! MOODLE_ENV_FILE="$MOODLE_ENV_FILE" /usr/local/bin/moodle upgrade --non-interactive; then
    msg_error "Moodle database upgrade failed on ${version}; rolling back code (database schema may remain upgraded)"
    moodle_rollback_and_probe
    exit 1
  fi
  msg_ok "Moodle database upgrade completed"

  msg_info "Purging Moodle caches"
  if ! MOODLE_ENV_FILE="$MOODLE_ENV_FILE" /usr/local/bin/moodle purge-caches; then
    msg_warn "Cache purge reported an error; continuing to restart and probe the updated service"
  fi
  msg_ok "Purged Moodle caches"

  msg_info "Restarting Service"
  if ! systemctl restart moodle; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    moodle_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if moodle_wait_for_health; then
    printf '%s\n' "$version" >"$MOODLE_VERSION_FILE"
    rm -rf "${MOODLE_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the login health probe on ${version}; rolling back"
  moodle_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Moodle LMS (plain HTTP on the container address through PHP built-in HTTP server; no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Runtime env and generated database secret: /opt/moodle/moodle.env (mode 0600); editable config: /opt/moodle/config.php (mode 0600); operator credential copy: /root/moodle-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Administrator username is admin; the generated password is only in /root/moodle-credentials.txt. Sign in and change it immediately.%s\n%s%s PostgreSQL 17 runs in this container (database and user moodle); the generated password lives only in the files above and is never regenerated over an existing env file.%s\n%s%s The service binds loopback 127.0.0.1:%s by default (MOODLE_HOST/MOODLE_PORT/MOODLE_WWWROOT in /opt/moodle/moodle.env). Front it with a TLS reverse proxy on your public hostname for LAN or public use; set MOODLE_WWWROOT to that public origin and restart: systemctl restart moodle.%s\n%s%s Moodle scheduled tasks run via moodle-cron.timer (moodle cron every minute); check journalctl -u moodle -u moodle-cron.service if tasks or backups stop.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${MOODLE_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${MOODLE_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
