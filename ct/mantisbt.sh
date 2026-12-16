#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mantisbt/mantisbt

APP="MantisBT"
var_tags="${var_tags:-development;issue-tracker;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18059 (plain HTTP; front it with a TLS reverse proxy).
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

# Stable runtime env file and editable site config live outside the
# versioned tap keg so 'current' swaps never orphan them. The env file
# is mode 0600 and carries MANTISBT_HOST/MANTISBT_PORT/MANTISBT_VAR;
# config_inc.php (also mode 0600) holds the database credentials and
# crypto salt and is never rewritten by the updater.
MANTISBT_ENV_FILE="/opt/mantisbt/mantisbt.env"
MANTISBT_DEFAULT_HOST="127.0.0.1"
MANTISBT_DEFAULT_PORT="18059"

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed non-secret key names below.
mantisbt_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MANTISBT_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback
# 127.0.0.1:18059 when unset or malformed.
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

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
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

# One bounded probe of the PHP/nginx frontend. Before the one-time web
# installer has created the schema, MantisBT answers with a redirect to
# /admin/install.php, so any normal HTTP response (2xx/3xx) proves the
# launcher, nginx and php-fpm are serving; a 4xx/5xx or transport error
# fails the probe.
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

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
mantisbt_rollback_and_probe() {
  if tap_pkg_rollback mantisbt; then
    ln -sf /opt/mantisbt/current/bin/mantisbt /usr/local/bin/mantisbt
    systemctl restart mantisbt || true
    if mantisbt_wait_for_probe; then
      msg_error "Rolled back to the previous ${APP} version (responding again); the update itself failed"
    else
      msg_error "Rollback version also failed the frontend probe; check journalctl -u mantisbt"
    fi
  else
    msg_error "Rollback failed; check journalctl -u mantisbt"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/mantisbt/current && ! -x /opt/mantisbt/current/bin/mantisbt ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$MANTISBT_ENV_FILE" ]]; then
    msg_error "MantisBT env file ${MANTISBT_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (mantisbt-latest / mantisbt-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the mantisbt
  # standalone artifact is published this fails closed and activates
  # nothing.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mantisbt-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"2.29.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="2.29.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/mantisbt/current 2>/dev/null || true)
  if ! tap_pkg_update mantisbt "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/mantisbt/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      mantisbt_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/mantisbt/current/bin/mantisbt /usr/local/bin/mantisbt
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart mantisbt; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    mantisbt_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a PHP extension or php-fpm startup error). Probe
  # the frontend before reporting success; on failure roll back, restart
  # the previous version, and probe that too.
  if mantisbt_wait_for_probe; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the frontend probe on the updated package; rolling back"
  mantisbt_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is a literal loopback URL (exempt from Sonar
# S5332); the preceding line tells clients it is plain HTTP with no TLS
# listener configured and that public use needs a TLS reverse proxy.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
# shellcheck disable=SC2016 # $g_path is MantisBT config syntax printed literally
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s MantisBT web UI (plain HTTP; the packaged nginx/php-fpm launcher has no TLS listener configured):%s\n%s%shttp://127.0.0.1:18059/%s\n%s%s Runtime env file: /opt/mantisbt/mantisbt.env (mode 0600; MANTISBT_HOST/MANTISBT_PORT/MANTISBT_VAR). Site config: /opt/mantisbt/var/mantisbt/config/config_inc.php (mode 0600; generated database password and crypto master salt, never printed).%s\n%s%s Database: MariaDB runs in this container (database and user mantisbt); the generated password lives only in config_inc.php and /root/mantisbt-db-credentials.txt (both mode 0600, root only).%s\n%s%s One-time setup: open /admin/check/index.php, then run the web installer at /admin/install.php and click Install/Upgrade to create the schema. It creates the default administrator account with password root -- change it immediately. Afterwards remove /opt/mantisbt/current/libexec/app/admin (or block /admin/ at your reverse proxy); a tap update restores it, so repeat after every upgrade.%s\n%s%s The service binds loopback 127.0.0.1:18059 by default (the tap formula service bind; MANTISBT_HOST/MANTISBT_PORT are operator-editable in the env file) and speaks plain HTTP. Front the port with a TLS reverse proxy on your public hostname and set $g_path in config_inc.php to the public URL for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update swap the exact pinned tap version 2.29.0 (the per-package mantisbt-latest release ships a releases-shaped manifest, so latest resolution fails closed; the pin is kept in step with homebrew-tap pkg/packages.json) and gate on a bounded frontend probe, rolling back on restart or probe failure. Release mantisbt-latest must be published first or install/update fail closed.%s\n%s%s Licence: GPL-2.0-or-later (upstream mantisbt/mantisbt).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback mantisbt && systemctl restart mantisbt%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${BGN}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
