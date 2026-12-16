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
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18157 (plain HTTP).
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

# Stable service environment outside the versioned tap keg (mirrors the
# formula's brew-service environment file, but survives 'current' swaps).
# It holds the generated MariaDB password and install-wizard password, so
# it is mode 0600. Operator-editable LIBREBOOKING_HOST/LIBREBOOKING_PORT
# are read back for the probe.
LIBREBOOKING_ENV_FILE="/opt/librebooking/librebooking.env"
LIBREBOOKING_VAR_DIR="/opt/librebooking/var/librebooking"

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
librebooking_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$LIBREBOOKING_ENV_FILE" 2>/dev/null | tail -n 1
}

# LIBREBOOKING_HOST/PORT from the env file (operator-editable after
# install), falling back to the formula loopback bind 127.0.0.1:18157
# when unset or malformed.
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

# Copy the new package's pristine app tree into the stable var location,
# preserving operator-readable mutable files (config.php, .env, compiled
# templates, cache, configs and uploads). The previous tree is kept at
# app.rollback until the post-update probe succeeds so a failed update
# can restore both the old keg and the old code. Caller stops the service
# before invoking.
librebooking_refresh_app_tree() {
  local app="$LIBREBOOKING_VAR_DIR/app"
  local staging="$LIBREBOOKING_VAR_DIR/app.new"
  local backup="$LIBREBOOKING_VAR_DIR/app.rollback"
  local src="/opt/librebooking/current/libexec/app"
  local rel
  if [[ ! -f "$src/Web/index.php" ]]; then
    msg_error "New tap package is missing ${src}/Web/index.php; refusing to update app tree."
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

# Roll the tap package back, restore the previous app tree if it was
# swapped, relink the launcher, restart the previous version, and probe
# it. Used when an update fails after the current swap or refresh.
librebooking_rollback_and_probe() {
  local app="$LIBREBOOKING_VAR_DIR/app"
  local backup="$LIBREBOOKING_VAR_DIR/app.rollback"
  if tap_pkg_rollback librebooking; then
    if [[ -d "$backup" ]]; then
      rm -rf "$app"
      mv "$backup" "$app" || true
      chown -R librebooking:librebooking "$app" 2>/dev/null || true
    fi
    ln -sf /opt/librebooking/current/bin/librebooking /usr/local/bin/librebooking
    systemctl restart librebooking || true
    if librebooking_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /Web/favicon.ico probe; check journalctl -u librebooking"
    fi
  else
    msg_error "Rollback failed; check journalctl -u librebooking"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/librebooking/current && ! -x /opt/librebooking/current/bin/librebooking ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$LIBREBOOKING_ENV_FILE" ]]; then
    msg_error "LibreBooking env file ${LIBREBOOKING_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (librebooking-latest / librebooking-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/librebooking-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"8.0.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="8.0.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/librebooking/current 2>/dev/null || true)
  if ! tap_pkg_update librebooking "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/librebooking/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      librebooking_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/librebooking/current/bin/librebooking /usr/local/bin/librebooking
  msg_ok "Updated ${APP} package"

  msg_info "Refreshing LibreBooking application tree (preserving config, .env, templates, cache and uploads)"
  systemctl stop librebooking || true
  if ! librebooking_refresh_app_tree; then
    msg_error "Refreshing the app tree from the updated package failed; rolling back"
    librebooking_rollback_and_probe
    exit 1
  fi
  msg_ok "Refreshed application tree"

  msg_info "Restarting Service"
  if ! systemctl restart librebooking; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    librebooking_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe the packaged static asset before reporting success; on
  # failure restore the previous package and app tree, restart, and
  # probe that too.
  if librebooking_wait_for_health; then
    rm -rf "$LIBREBOOKING_VAR_DIR/app.rollback"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /Web/favicon.ico probe on the updated package; rolling back"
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
msg_info "Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback librebooking && systemctl restart librebooking"
