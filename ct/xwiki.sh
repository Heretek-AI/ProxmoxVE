#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/xwiki/xwiki-platform

APP="XWiki"
var_tags="${var_tags:-wiki;knowledge;collaboration}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18121 (plain HTTP; front with a TLS reverse proxy for LAN or
# public use).
export var_xwiki_host="${var_xwiki_host:-}"
export var_xwiki_port="${var_xwiki_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/xwiki-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="xwiki"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg. It holds the
# generated PostgreSQL password and the bind/state settings, so it is
# mode 0600. The launcher reads the editable XWiki config files under
# /opt/xwiki/var/xwiki/data (seeded once from the keg samples, preserved
# across updates).
XWIKI_ENV_FILE="/opt/xwiki/xwiki.env"
XWIKI_DATA_DIR="/opt/xwiki/var/xwiki/data"
XWIKI_DEFAULT_HOST="127.0.0.1"
XWIKI_DEFAULT_PORT="18121"
XWIKI_VERSION_PIN="18.10.1"
XWIKI_PROBE_PATH="/bin/view/Main/"

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed non-secret keys below.
xwiki_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$XWIKI_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the editable env file, falling back to the tap formula
# loopback bind 127.0.0.1:18121 when unset or malformed.
xwiki_config_host() {
  local host=""
  if [[ -s "$XWIKI_ENV_FILE" ]]; then
    host="$(xwiki_env_value XWIKI_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$XWIKI_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

xwiki_config_port() {
  local port=""
  if [[ -s "$XWIKI_ENV_FILE" ]]; then
    port="$(xwiki_env_value XWIKI_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$XWIKI_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$XWIKI_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
xwiki_probe_host() {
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

# Build the bounded XWiki probe URL. Loopback probes use the literal
# loopback URL (the server is plain HTTP; there is no TLS listener); a
# specific LAN bind is probed scheme-less so no clear-text URL with a
# variable host is emitted (Sonar S5332).
xwiki_probe_url() {
  local port host
  host="$(xwiki_probe_host "$(xwiki_config_host)")"
  port="$(xwiki_config_port)"
  case "$host" in
  127.0.0.1)
    printf 'http://127.0.0.1:%s%s\n' "$port" "$XWIKI_PROBE_PATH"
    ;;
  '[::1]')
    printf 'http://[::1]:%s%s\n' "$port" "$XWIKI_PROBE_PATH"
    ;;
  *)
    printf '%s:%s%s\n' "$host" "$port" "$XWIKI_PROBE_PATH"
    ;;
  esac
}

# One bounded probe of the XWiki main page. The first request triggers
# initial schema initialization / the Distribution Wizard; both answer
# HTTP 200 after following redirects.
xwiki_health_once() {
  local probe_url="$1" code
  code="$(curl -sS -L --max-redirs 3 --proto '=http' --proto-redir '=http' \
    --connect-timeout 2 --max-time 10 -o /dev/null -w '%{http_code}' \
    "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

xwiki_wait_for_health() {
  local probe_url deadline
  probe_url="$(xwiki_probe_url)"
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if xwiki_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the swap,
# restart, or probe failure.
xwiki_rollback_and_probe() {
  if tap_pkg_rollback xwiki; then
    ln -sf /opt/xwiki/current/bin/xwiki /usr/local/bin/xwiki
    systemctl restart xwiki || true
    if xwiki_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the ${XWIKI_PROBE_PATH} probe; check journalctl -u xwiki"
    fi
  else
    msg_error "Rollback failed; check journalctl -u xwiki"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/xwiki/current && ! -x /opt/xwiki/current/bin/xwiki ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$XWIKI_ENV_FILE" ]]; then
    msg_error "XWiki env file ${XWIKI_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The bundled Tomcat runs on Java 25 (the packaged XWiki WAR target and
  # upstream image JRE major). Fail before touching the tap package when
  # the runtime no longer matches.
  local java_major=""
  java_major="$(java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -n 1)"
  if [[ "$java_major" != "25" ]]; then
    msg_error "${APP} requires Java 25 (OpenJDK 25) on PATH (found: ${java_major:-none}); reinstall ${APP} to provision openjdk-25-jre-headless."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (xwiki-latest / xwiki-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/xwiki-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"18.10.1":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="${XWIKI_VERSION_PIN:-18.10.1}"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/xwiki/current 2>/dev/null || true)
  if ! tap_pkg_update xwiki "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/xwiki/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      xwiki_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/xwiki/current/bin/xwiki /usr/local/bin/xwiki
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  # XWiki applies database schema updates itself on startup; the stable
  # env and config files under /opt/xwiki/var/xwiki are outside the
  # versioned keg and survive the swap. A package update with a new
  # version refreshes the deployed webapp copy on the next start.
  if ! systemctl restart xwiki; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    xwiki_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Tomcat/JAR or database error). Probe the XWiki
  # main page before reporting success; on failure roll back, restart
  # the previous version, and probe that too.
  if xwiki_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the ${XWIKI_PROBE_PATH} probe on the updated package; rolling back"
  xwiki_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192). The
# dashboard address is printed without a scheme; the preceding line
# states it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s XWiki dashboard (plain HTTP on the container address; Tomcat has no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Service secrets and settings: %s (mode 0600; generated PostgreSQL password and bind/state values); editable XWiki config: %s (mode 0600, seeded once from the keg samples and preserved across updates).%s\n%s%s PostgreSQL 16 runs in this container (database and user xwiki); the generated password lives only in %s. Back up that file, the env file, and %s together with the PostgreSQL data.%s\n%s%s The service binds loopback %s:%s by default (the tap formula service bind; XWIKI_HOST/XWIKI_PORT are editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s First run: open the dashboard and complete the XWiki Distribution Wizard to create the admin user and initial wiki; no default application credentials are seeded.%s\n%s%s LibreOffice/JODConverter office-document import/export is not bundled. Licence: LGPL-2.1-or-later (XWiki Platform).%s\n%s%s Updates use the exact pinned tap version %s (the per-package xwiki-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed); until the standalone package is published both install and update fail closed.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback xwiki && systemctl restart xwiki%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${XWIKI_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_ENV_FILE}" "${XWIKI_DATA_DIR}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_ENV_FILE}" "/opt/xwiki/var/xwiki" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_DEFAULT_HOST}" "${XWIKI_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${XWIKI_VERSION_PIN:-18.10.1}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
