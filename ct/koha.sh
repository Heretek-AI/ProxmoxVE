#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://koha-community.org/

APP="Koha"
var_tags="${var_tags:-library;ils;education}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18118 (plain HTTP through starman).
export var_koha_host="${var_koha_host:-}"
export var_koha_port="${var_koha_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/koha-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="koha"
var_install="${NSAPP}-install"
color
catch_errors

# KOHA_HOST/KOHA_PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback 127.0.0.1:18118
# when unset or malformed.
KOHA_ENV_FILE="/opt/koha/koha.env"
KOHA_VAR_DIR="/opt/koha/var/koha"

koha_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOHA_ENV_FILE" 2>/dev/null | tail -n 1
}

koha_config_host() {
  local host=""
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    host="$(koha_env_value KOHA_HOST)"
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

koha_config_port() {
  local port=""
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    port="$(koha_env_value KOHA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18118"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18118"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
koha_probe_host() {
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

# One bounded probe of the Koha OPAC entry script. Once starman/Koha
# accepts requests, GET /opac/opac-main.pl answers 200 (or a 301/302/
# 303 redirect on a fresh/redirected OPAC path); 500 or a connection
# failure keeps the updater waiting until the deadline.
koha_health_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  200 | 301 | 302 | 303) return 0 ;;
  *) return 1 ;;
  esac
}

koha_wait_for_health() {
  local probe_host port timeout deadline probe_url
  probe_host="$(koha_probe_host "$(koha_config_host)")"
  port="$(koha_config_port)"
  probe_url="http://${probe_host}:${port}/opac/opac-main.pl"
  timeout="${KOHA_PROBE_TIMEOUT:-180}"
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if koha_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the swap,
# config refresh, restart or probe.
koha_rollback_and_probe() {
  if tap_pkg_rollback koha; then
    ln -sf /opt/koha/current/bin/koha /usr/local/bin/koha
    systemctl restart koha || true
    if koha_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /opac/opac-main.pl probe; check journalctl -u koha"
    fi
  else
    msg_error "Rollback failed; check journalctl -u koha"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/koha/current && ! -x /opt/koha/current/bin/koha ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$KOHA_ENV_FILE" ]]; then
    msg_error "Koha env file ${KOHA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (koha-latest / koha-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/koha-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"26.11.00":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="26.11.00"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/koha/current 2>/dev/null || true)
  if ! tap_pkg_update koha "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/koha/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      koha_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/koha/current/bin/koha /usr/local/bin/koha
  msg_ok "Updated ${APP} package"

  msg_info "Refreshing Koha runtime configuration"
  # The launcher seeds only missing derived files and preserves the
  # operator's existing koha-conf.xml/log4perl/Zebra configs and the
  # mode-0600 env file outside the versioned keg.
  if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /opt/koha/current/bin/koha setup; then
    msg_error "Koha config refresh failed on the updated package; rolling back"
    koha_rollback_and_probe
    exit 1
  fi
  msg_ok "Refreshed Koha configuration"

  msg_info "Restarting Service"
  if ! systemctl restart koha; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    koha_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing Perl module or bad template). Probe the
  # OPAC entry script before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if koha_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /opac/opac-main.pl probe on the updated package; rolling back"
  koha_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192). The
# dashboard address is printed scheme-less; the preceding line tells
# clients it is plain HTTP through the starman/Plack launcher.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Koha staff and OPAC (plain HTTP on the container address; the packaged starman/plack launcher has no TLS listener configured):%s\n%s%s%s%s:18118%s\n%s%s Service secrets and settings: /opt/koha/koha.env (mode 0600); operator copy with the generated admin password: /root/koha-credentials.txt (mode 0600, root only, never printed here); database credentials: /root/koha-db-credentials.txt.%s\n%s%s First staff login is the generated superlibrarian from /root/koha-credentials.txt (use /intranet/mainpage.pl; OPAC is /opac/opac-main.pl). Change that password immediately and protect the copy. The database schema and mandatory English/marc21 data were initialized idempotently and preserved across reinstalls.%s\n%s%s The service binds loopback 127.0.0.1:18118 by default (the tap formula service bind; KOHA_HOST/KOHA_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Koha Perl modules (koha-perldeps), starman, MariaDB and idzebra-2.0 are installed; the Zebra search daemon, SIP, RabbitMQ workers and cronjobs are not supervised by this installer. Catalogue search needs a running Zebra (zebrasrv against /opt/koha/var/koha/etc/koha-conf.xml) or Elasticsearch configured in that file.%s\n%s%s Updates via /usr/bin/update swap the tap package only after checksum verification, preserve the env and rendered config outside the keg, refresh missing derived files, restart the service and roll back if the OPAC probe fails. Until the standalone koha artifact is published to Heretek-AI/homebrew-tap both install and update fail closed with no version activated.%s\n%s%s Licence: Koha is GPL-3.0-or-later; review upstream terms before distribution. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback koha && systemctl restart koha%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
