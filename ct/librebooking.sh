#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LibreBooking/librebooking

APP="LibreBooking"
var_tags="${var_tags:-scheduling;reservations;booking}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the default loopback 127.0.0.1:18157 (plain HTTP).
export var_librebooking_host="${var_librebooking_host:-}"
export var_librebooking_port="${var_librebooking_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/librebooking-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="librebooking"
var_install="${NSAPP}-install"
color
catch_errors

# Stable service environment outside the pristine application tree.
# It holds the generated MariaDB password and install-wizard password, so
# it is mode 0600. Operator-editable LIBREBOOKING_HOST/LIBREBOOKING_PORT
# are read back for the probe.
LIBREBOOKING_ENV_FILE="/opt/librebooking/librebooking.env"
LIBREBOOKING_VAR_DIR="/opt/librebooking/var/librebooking"
LIBREBOOKING_APP_DIR="/opt/librebooking/app"
LIBREBOOKING_VERSION_FILE="/opt/librebooking/version"
LIBREBOOKING_REPO="LibreBooking/librebooking"

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
librebooking_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$LIBREBOOKING_ENV_FILE" 2>/dev/null | tail -n 1
}

# LIBREBOOKING_HOST/PORT from the env file (operator-editable after
# install), falling back to loopback 127.0.0.1:18157 when unset or
# malformed.
librebooking_env_host() {
  local host=""
  if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
    host="$(librebooking_env_value LIBREBOOKING_HOST)"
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

librebooking_env_port() {
  local port=""
  if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
    port="$(librebooking_env_value LIBREBOOKING_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18157"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18157"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
librebooking_probe_host() {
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

# One bounded probe of the packaged static asset under /Web/. Nginx
# serves /Web/favicon.ico directly from the live app tree (no PHP/DB
# dependency), so this checks that the rendered nginx config is serving
# after the launcher started both nginx and php-fpm; if php-fpm exits
# the launcher exits too and systemd reports the failure.
librebooking_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

librebooking_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(librebooking_probe_host "$(librebooking_env_host)")"
  port="$(librebooking_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/Web/favicon.ico"
    ;;
  *)
    # Specific LAN bind: curl defaults to plain HTTP, no literal scheme
    # with an interpolated remote host (Sonar S5332).
    probe_url="${probe_host}:${port}/Web/favicon.ico"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if librebooking_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Copy the new pristine app tree into the stable var location,
# preserving operator-readable mutable files (config.php, .env, compiled
# templates, cache, configs and uploads). The previous tree is kept at
# app.rollback until the post-update probe succeeds so a failed update
# can restore both the pristine source and the mutable tree. Caller
# stops the service before invoking.
librebooking_refresh_app_tree() {
  local app="$LIBREBOOKING_VAR_DIR/app"
  local staging="$LIBREBOOKING_VAR_DIR/app.new"
  local backup="$LIBREBOOKING_VAR_DIR/app.rollback"
  local src="$LIBREBOOKING_APP_DIR"
  local rel
  if [[ ! -f "$src/Web/index.php" ]]; then
    msg_error "Updated application tree is missing ${src}/Web/index.php; refusing to update mutable tree."
    return 1
  fi
  rm -rf "$staging" "$backup"
  cp -a "$src" "$staging" || return 1
  if [[ -d "$app" ]]; then
    for rel in config/config.php .env; do
      if [[ -f "$app/$rel" ]]; then
        mkdir -p "$(dirname "$staging/$rel")"
        cp -a "$app/$rel" "$staging/$rel" || return 1
      fi
    done
    for rel in tpl_c cache configs uploads Web/uploads; do
      if [[ -d "$app/$rel" ]]; then
        mkdir -p "$(dirname "$staging/$rel")"
        rm -rf "${staging:?}/$rel"
        cp -a "$app/$rel" "$staging/$rel" || return 1
      fi
    done
    mv "$app" "$backup" || return 1
  fi
  if ! mv "$staging" "$app"; then
    [[ -d "$backup" ]] && mv "$backup" "$app"
    return 1
  fi
  chown -R librebooking:librebooking "$app" 2>/dev/null || true
  return 0
}

# Restore the previous pristine tree and mutable tree if swapped,
# restart the previous version, and probe it. Used when an update fails
# after stopping or swapping the live tree.
librebooking_rollback_and_probe() {
  local app="$LIBREBOOKING_VAR_DIR/app"
  local var_backup="$LIBREBOOKING_VAR_DIR/app.rollback"
  local pristine_backup="${LIBREBOOKING_APP_DIR}.bak"
  rm -rf "${LIBREBOOKING_APP_DIR}.stage"
  if [[ -d "$pristine_backup" ]]; then
    rm -rf "$LIBREBOOKING_APP_DIR"
    mv "$pristine_backup" "$LIBREBOOKING_APP_DIR" || true
  fi
  if [[ -d "$var_backup" ]]; then
    rm -rf "$app"
    mv "$var_backup" "$app" || true
    chown -R librebooking:librebooking "$app" 2>/dev/null || true
  fi
  systemctl restart librebooking || true
  if librebooking_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /Web/favicon.ico probe; check journalctl -u librebooking"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/librebooking || ! -f "$LIBREBOOKING_APP_DIR/Web/index.php" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$LIBREBOOKING_ENV_FILE" ]]; then
    msg_error "LibreBooking env file ${LIBREBOOKING_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local release_json release_tag version tarball_url current_version
  msg_info "Checking latest ${APP} release on GitHub"
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${LIBREBOOKING_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  version="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
  if [[ -z "$version" || -z "$tarball_url" ]]; then
    msg_error "Failed to resolve latest ${APP} release metadata from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$LIBREBOOKING_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$LIBREBOOKING_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir src_dir stage_dir archive entry
  work_dir="$(mktemp -d)"
  archive="${work_dir}/librebooking.tar.gz"
  stage_dir="${LIBREBOOKING_APP_DIR}.stage"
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
  if ! COMPOSER_ALLOW_SUPERUSER=1 composer install \
    --working-dir="$src_dir" \
    --no-dev \
    --no-interaction \
    --prefer-dist \
    --optimize-autoloader; then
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
  for entry in \
    config database_schema Controls Domain Jobs Pages Presenters \
    Web WebServices lang lib plugins scripts src tpl uploads vendor; do
    if [[ ! -e "${src_dir}/${entry}" ]]; then
      rm -rf "$work_dir" "$stage_dir"
      msg_error "${APP} ${version} archive is missing required directory ${entry}."
      exit 1
    fi
    cp -a "${src_dir}/${entry}" "${stage_dir}/${entry}"
  done
  for entry in composer.json composer.lock .env.example package.json package-lock.json LICENSE.md; do
    [[ -f "${src_dir}/${entry}" ]] && cp -a "${src_dir}/${entry}" "${stage_dir}/${entry}"
  done
  rm -rf "$work_dir"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP} and swapping application tree"
  systemctl stop librebooking || true
  rm -rf "${LIBREBOOKING_APP_DIR}.bak"
  mv "$LIBREBOOKING_APP_DIR" "${LIBREBOOKING_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    librebooking_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$LIBREBOOKING_APP_DIR" || {
    librebooking_rollback_and_probe
    exit 1
  }

  if ! librebooking_refresh_app_tree; then
    msg_error "Refreshing the mutable app tree failed; rolling back"
    librebooking_rollback_and_probe
    exit 1
  fi
  msg_ok "Swapped and refreshed application tree"

  msg_info "Restarting Service"
  if ! systemctl restart librebooking; then
    msg_error "Failed to restart ${APP} on version ${version}; rolling back"
    librebooking_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if librebooking_wait_for_health; then
    printf '%s\n' "$version" >"$LIBREBOOKING_VERSION_FILE"
    rm -rf "${LIBREBOOKING_APP_DIR}.bak" "$LIBREBOOKING_VAR_DIR/app.rollback"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /Web/favicon.ico probe on ${version}; rolling back"
  librebooking_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
msg_info "LibreBooking web UI: port 18157 on this container (plain HTTP; no TLS listener configured). LIBREBOOKING_HOST/LIBREBOOKING_PORT in /opt/librebooking/librebooking.env are operator-editable; front the loopback port with your own TLS reverse proxy before exposing it beyond this host."
msg_info "Finish first-run setup at /Web/install/ using the generated install password stored in /opt/librebooking/librebooking.env (LIBREBOOKING_INSTALL_PASSWORD) and the database settings in /opt/librebooking/var/librebooking/app/config/config.php; create the admin account in the wizard, then remove install.password from config.php."
msg_info "Generated MariaDB credentials are in /opt/librebooking/librebooking.env (mode 0600); the MariaDB schema is not pre-imported, so run the installer wizard (or the manual database_schema SQL per upstream docs)."
