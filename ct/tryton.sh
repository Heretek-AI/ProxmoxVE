#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.tryton.org/

APP="Tryton"
var_tags="${var_tags:-erp;business;postgresql}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18062 (plain HTTP).
export var_tryton_host="${var_tryton_host:-}"
export var_tryton_port="${var_tryton_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/tryton-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="tryton"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config and runtime env outside the versioned tap keg
# (mirrors the formula etc/trytond/trytond.conf path, but survives
# 'current' swaps). Both are mode 0600 because the config holds the
# generated PostgreSQL password.
readonly TRYTON_CONFIG_FILE="/opt/tryton/etc/trytond/trytond.conf"
readonly TRYTON_ENV_FILE="/opt/tryton/tryton.env"
readonly TRYTON_DEFAULT_HOST="127.0.0.1"
readonly TRYTON_DEFAULT_PORT="18062"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) is refused before it can reach the config file.
tryton_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

# Read the [web] listen value from the editable config. Callers pass no
# secrets through here; only the bind/port is read back.
tryton_config_listen() {
  [[ -s "$TRYTON_CONFIG_FILE" ]] || return 0
  awk '
    /^\[[[:space:]]*web[[:space:]]*\]/ { in_web = 1; next }
    /^\[/ { in_web = 0; next }
    in_web && $0 ~ /^[[:space:]]*listen[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      print
      exit
    }
  ' "$TRYTON_CONFIG_FILE" 2>/dev/null || true
}

tryton_config_bind() {
  local listen host=""
  listen="$(tryton_config_listen)"
  if [[ "$listen" == *:* ]]; then
    host="${listen%:*}"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$TRYTON_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through to the range check below.
    ;;
  esac
  if ! tryton_bind_valid "$host"; then
    host="$TRYTON_DEFAULT_HOST"
  fi
  printf '%s\n' "$host"
}

tryton_config_port() {
  local listen port=""
  listen="$(tryton_config_listen)"
  if [[ "$listen" == *:* ]]; then
    port="${listen##*:}"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$TRYTON_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((${#port} > 5)); then
    port="$TRYTON_DEFAULT_PORT"
  elif ((10#$port < 1 || 10#$port > 65535)); then
    port="$TRYTON_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
tryton_probe_host() {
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

# One bounded probe of the Sao root route. trytond serves the bundled
# Sao web client from [web] root at / and answers with a 2xx (static
# index) or 3xx (redirect to the login page) once it is listening. Any
# other result keeps the caller's loop going until its deadline.
tryton_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2?? | 3??)
    return 0
    ;;
  *)
    # Not serving yet (still starting, or the service failed).
    return 1
    ;;
  esac
}

tryton_wait_for_web() {
  local probe_host port deadline probe_url
  probe_host="$(tryton_probe_host "$(tryton_config_bind)")"
  port="$(tryton_config_port)"
  # The server speaks plain HTTP only (no TLS listener), so the probe
  # is plain HTTP to the configured bind and sends no credentials. The
  # loopback branch carries the explicit loopback URL; every other bind
  # stays scheme-less host:port (curl defaults to HTTP) with no
  # clear-text scheme literal on a non-loopback host. curl pins the
  # protocol to HTTP in both cases.
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if tryton_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Link every packaged trytond command into /usr/local/bin. All commands
# are symlinks to the same self-locating libexec launcher, which
# dispatches on the invoked name.
tryton_link_commands() {
  local cmd
  for cmd in trytond trytond-admin trytond-console trytond-cron trytond-stat trytond-worker; do
    ln -sf "/opt/tryton/current/bin/${cmd}" "/usr/local/bin/${cmd}"
  done
}

# Roll the tap package back, relink the commands, restart the previous
# version, and probe it. Used when an update fails after activation.
tryton_rollback_and_probe() {
  if tap_pkg_rollback tryton; then
    tryton_link_commands
    systemctl restart tryton || true
    if tryton_wait_for_web; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web probe; check journalctl -u tryton"
    fi
  else
    msg_error "Rollback failed; check journalctl -u tryton"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/tryton/current && ! -x /opt/tryton/current/bin/trytond ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$TRYTON_CONFIG_FILE" ]]; then
    msg_error "Tryton config ${TRYTON_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$TRYTON_ENV_FILE" ]]; then
    msg_error "Tryton env file ${TRYTON_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (tryton-latest / tryton-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE. Until the tryton standalone artifact is
  # published the update fails closed and leaves the running version
  # alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/tryton-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"8.2.5":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json and the formula.
  local version="8.2.5"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/tryton/current 2>/dev/null || true)
  if ! tap_pkg_update tryton "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/tryton/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tryton_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  tryton_link_commands
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart tryton; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    tryton_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host CPython 3.13/libpq or an
  # unrelocated launcher). Probe the Sao root route before reporting
  # success; on failure roll back, restart the previous version, and
  # probe that too.
  if tryton_wait_for_web; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web probe on the updated package; rolling back"
  tryton_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192). The
# dashboard address is printed as the explicit loopback URL; the
# preceding line tells clients it is plain HTTP with no TLS listener.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Tryton ERP server (plain HTTP on its bind/port inside the container; the packaged server has no TLS listener of its own):%s\n%s%s%shttp://127.0.0.1:%s/%s\n%s%s The installer binds loopback 127.0.0.1:18062 by default (the tap formula service bind). For LAN or public use, set listen in /opt/tryton/etc/trytond/trytond.conf (mode 0600), put a TLS reverse proxy in front of the bind, and restart: systemctl restart tryton.%s\n%s%s PostgreSQL 16 runs in this container (database and user tryton); the generated password lives only in /opt/tryton/etc/trytond/trytond.conf and /root/tryton-db-credentials.txt (both mode 0600, root only) and is never printed. Log in to the tryton database as admin@example.com with the generated password in /opt/tryton/tryton-admin.pass (mode 0600, root only).%s\n%s%s Only the ir/res core modules are active initially. Activate business modules you need, for example: TRYTONPASSFILE=/opt/tryton/tryton-admin.pass trytond-admin -c /opt/tryton/etc/trytond/trytond.conf -d tryton -u sale purchase stock account production project --activate-dependencies%s\n%s%s trytond-cron and trytond-worker are not registered as services; run them under your own supervision if you enable queued work. trytond-account-statement-ofx is not bundled (its ofxparse dependency has no wheel).%s\n%s%s Config and runtime env: /opt/tryton/etc/trytond/trytond.conf and /opt/tryton/tryton.env (both mode 0600; seeded from the tap sample once and preserved across reinstall/update). Updates via /usr/bin/update pin version 8.2.5 from the per-package tryton-latest release (releases-shaped manifest makes tap_pkg_update latest fail closed), restart the service, and roll back on probe failure. Until the tryton standalone package is published and relocated, install and update fail closed with nothing activated.%s\n%s%s Licence: GPL-3.0-or-later. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback tryton && systemctl restart tryton%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${TRYTON_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
