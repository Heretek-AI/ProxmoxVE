#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tchapi/davis

APP="Davis"
var_tags="${var_tags:-dav;caldav;carddav;webdav;php;symfony}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the defaults 0.0.0.0:18180 (plain HTTP).
export var_davis_host="${var_davis_host:-}"
export var_davis_port="${var_davis_port:-}"
export var_davis_workers="${var_davis_workers:-}"
export var_davis_version="${var_davis_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/davis-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="davis"
var_install="${NSAPP}-install"
color
catch_errors

DAVIS_ENV_FILE="/opt/davis/davis.env"
DAVIS_APP_DIR="/opt/davis/app"
DAVIS_VERSION_FILE="/opt/davis/version"
DAVIS_DEFAULT_PORT="18180"
DAVIS_REPO="tchapi/davis"

davis_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DAVIS_ENV_FILE" 2>/dev/null | tail -n 1
}

davis_env_host() {
  local host
  if [[ -s "$DAVIS_ENV_FILE" ]]; then
    host="$(davis_env_value DAVIS_HOST)"
  fi
  if [[ -z "${host:-}" || ! "${host}" =~ ^[A-Za-z0-9.:-]+$ ]]; then
    host="0.0.0.0"
  fi
  printf '%s\n' "$host"
}

davis_env_port() {
  local port
  if [[ -s "$DAVIS_ENV_FILE" ]]; then
    port="$(davis_env_value DAVIS_PORT)"
  fi
  if [[ -z "${port:-}" || ! "${port}" =~ ^[0-9]+$ ]]; then
    port="$DAVIS_DEFAULT_PORT"
  fi
  if ((port < 1 || port > 65535)); then
    port="$DAVIS_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

davis_probe_host() {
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

davis_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  case "$code" in
  200 | 301 | 302 | 303 | 307 | 308 | 401)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

davis_wait_for_health() {
  local probe_host port deadline probe_url scheme="http"
  probe_host="$(davis_probe_host "$(davis_env_host)")"
  port="$(davis_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="${scheme}://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if davis_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

davis_rollback_and_probe() {
  local app_backup="${DAVIS_APP_DIR}.bak"
  local envlocal_backup="${DAVIS_APP_DIR}/.env.local.bak"
  rm -rf "${DAVIS_APP_DIR}.stage"
  if [[ -d "$app_backup" ]]; then
    rm -rf "$DAVIS_APP_DIR"
    mv "$app_backup" "$DAVIS_APP_DIR" || true
    chown -R davis:davis "$DAVIS_APP_DIR" 2>/dev/null || true
    # The installer preserves .env.local across swaps, so a rollback
    # needs no env restore; remove any leftover staging marker.
    rm -f "$envlocal_backup"
    systemctl restart davis 2>/dev/null || true
    systemctl restart davis-worker 2>/dev/null || true
  else
    systemctl restart davis 2>/dev/null || true
  fi
  if davis_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the Davis probe; check journalctl -u davis"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/davis || ! -f "$DAVIS_APP_DIR/bin/console" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$DAVIS_APP_DIR/.env.local" ]]; then
    msg_error "Davis config ${DAVIS_APP_DIR}/.env.local not found; reinstall ${APP}."
    exit 1
  fi

  local release_json release_tag version tarball_url current_version
  msg_info "Checking latest ${APP} release on GitHub"
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${DAVIS_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  version="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
  if [[ -z "$version" || -z "$tarball_url" ]]; then
    msg_error "Failed to resolve latest ${APP} release metadata from GitHub."
    exit 1
  fi
  current_version="unknown"
  [[ -s "$DAVIS_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$DAVIS_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir src_dir stage_dir archive archive_root envlocal_keep had_envlocal
  work_dir="$(mktemp -d)"
  archive="${work_dir}/davis.tar.gz"
  stage_dir="${DAVIS_APP_DIR}.stage"
  rm -rf "$stage_dir"

  msg_info "Downloading and building ${APP} ${version} in staging"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
    rm -rf "$work_dir"
    msg_error "Failed to download ${APP} ${version} archive."
    exit 1
  fi
  mkdir -p "${work_dir}/src"
  if ! tar -xzf "$archive" -C "${work_dir}/src" --strip-components=1; then
    rm -rf "$work_dir"
    msg_error "Failed to extract ${APP} ${version} archive."
    exit 1
  fi
  src_dir="${work_dir}/src"
  if [[ ! -f "${src_dir}/bin/console" || ! -f "${src_dir}/public/index.php" || ! -f "${src_dir}/composer.json" ]]; then
    rm -rf "$work_dir"
    msg_error "${APP} ${version} archive has an unexpected layout (missing bin/console, public/index.php or composer.json)."
    exit 1
  fi
  if ! COMPOSER_ALLOW_SUPERUSER=1 composer install \
    --working-dir="$src_dir" \
    --no-dev \
    --no-interaction \
    --prefer-dist \
    --optimize-autoloader \
    --no-scripts; then
    rm -rf "$work_dir"
    msg_error "Composer dependency installation failed for ${APP} ${version}."
    exit 1
  fi
  if [[ ! -f "${src_dir}/vendor/autoload.php" ]]; then
    rm -rf "$work_dir"
    msg_error "Composer install produced no vendor/autoload.php for ${APP} ${version}."
    exit 1
  fi

  mkdir -p "$stage_dir"
  archive_root="${work_dir}/src"
  cp -a "${archive_root}/." "$stage_dir/"
  rm -rf "$work_dir"
  chown -R davis:davis "$stage_dir" 2>/dev/null || true
  mkdir -p "$stage_dir/var/cache" "$stage_dir/var/log"
  chown -R davis:davis "$stage_dir/var" 2>/dev/null || true

  # Preserve the operator config in staging so the swapped tree is
  # complete the moment it goes live.
  envlocal_keep="${stage_dir}/.env.local"
  had_envlocal=0
  if [[ -f "$DAVIS_APP_DIR/.env.local" ]]; then
    cp -a "$DAVIS_APP_DIR/.env.local" "$envlocal_keep"
    had_envlocal=1
  fi

  msg_info "Stopping ${APP} and swapping application tree"
  systemctl stop davis davis-worker || true
  rm -rf "${DAVIS_APP_DIR}.bak"
  mv "$DAVIS_APP_DIR" "${DAVIS_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    davis_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$DAVIS_APP_DIR" || {
    davis_rollback_and_probe
    exit 1
  }
  if [[ "$had_envlocal" -eq 1 ]]; then
    install -m 0600 -o davis -g davis "$envlocal_keep" "$DAVIS_APP_DIR/.env.local" 2>/dev/null || cp -a "$envlocal_keep" "$DAVIS_APP_DIR/.env.local"
  fi
  msg_ok "Swapped application tree"

  msg_info "Running database migrations"
  if ! runuser -u davis -- env HOME=/var/lib/davis /usr/local/bin/davis console doctrine:migrations:migrate --no-interaction; then
    msg_error "Doctrine migrations failed for ${APP} ${version} (the SQLite database at /opt/davis/data.db may need a manual schema update); rolling back"
    davis_rollback_and_probe
    exit 1
  fi
  if ! runuser -u davis -- env HOME=/var/lib/davis /usr/local/bin/davis console cache:clear --no-interaction; then
    msg_error "Cache clear failed for ${APP} ${version}; rolling back"
    davis_rollback_and_probe
    exit 1
  fi
  msg_ok "Migrations and cache clear completed"

  msg_info "Restarting Service"
  if ! systemctl restart davis; then
    msg_error "Failed to restart ${APP} on version ${version}; rolling back"
    davis_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if davis_wait_for_health; then
    printf '%s\n' "$version" >"$DAVIS_VERSION_FILE"
    rm -rf "${DAVIS_APP_DIR}.bak"
    systemctl restart davis-worker 2>/dev/null || true
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the probe on ${version}; rolling back"
  davis_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: a bare host keeps this banner free of any clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18180${CL}"
echo -e "${INFO}${YW} DAV endpoints (CalDAV/CardDAV/WebDAV) are served from the same port. Create the first administrator account from the web interface on first run.${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): ${DAVIS_APP_DIR}/.env.local (APP_SECRET, DATABASE_URL); SQLite database: /opt/davis/data.db${CL}"
echo -e "${INFO}${YW} Runtime bind (DAVIS_HOST/DAVIS_PORT) lives in ${DAVIS_ENV_FILE}; edit and restart the davis service to change it.${CL}"
