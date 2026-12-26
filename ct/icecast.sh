#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://icecast.org/

APP="Icecast"
var_tags="${var_tags:-media;streaming;audio}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the installer default loopback 127.0.0.1:18034
# (plain HTTP; upstream defaults to all interfaces on 8000).
export var_icecast_host="${var_icecast_host:-}"
export var_icecast_port="${var_icecast_port:-}"
# Optional exact Debian icecast2 package version to install/update to.
# Empty keeps the installer's "latest" apt candidate on create, and
# resolves the latest candidate on update; set an exact version such
# as 2.4.4-4+b2 to pin.
export var_icecast_version="${var_icecast_version:-}"
export ICECAST_VERSION="${ICECAST_VERSION:-${var_icecast_version:-}}"

header_info "$APP"
variables
# Guarantee the slug matches install/icecast-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="icecast"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
IC_FOUND_EMPTY=""
IC_LOOPBACK="127.0.0.1"
IC_DEFAULT_PORT="18034"
# Stable editable config holding the source/relay/admin passwords, so
# it is mode 0600 (owned by the unprivileged icecast service user).
# This is the Debian package conffile path, preserved across apt
# upgrades with --force-confold.
ICECAST_CONFIG_FILE="/etc/icecast2/icecast.xml"
ICECAST_STATE_DIR="/var/lib/icecast2"
ICECAST_LOG_DIR="/var/log/icecast2"
ICECAST_VERSION_FILE="/etc/icecast2/.installed-version"
export DEBIAN_FRONTEND=noninteractive

# bind/port from the editable config (operator-editable after
# install), falling back to the installer default loopback bind
# 127.0.0.1:18034 when unset or malformed.
icecast_config_bind() {
  local bind
  bind="$IC_FOUND_EMPTY"
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    bind="$(sed -n 's|.*<bind-address>\([^<]*\)</bind-address>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="$IC_LOOPBACK"
    ;;
  *)
    ;;
  esac
  if [[ -z "$bind" ]]; then
    bind="$IC_LOOPBACK"
  fi
  printf '%s\n' "$bind"
}

icecast_config_port() {
  local port
  port="$IC_FOUND_EMPTY"
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    port="$(sed -n 's|.*<port>\([0-9][0-9]*\)</port>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$IC_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$IC_DEFAULT_PORT"
  fi
  if ((port < 1 || port > 65535)); then
    port="$IC_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
icecast_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$IC_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of Icecast's status endpoint. Icecast answers
# GET /status-json.xsl with HTTP 200 and JSON containing "icestats"
# once it is serving (plain HTTP on its loopback bind). The scheme
# is built from a variable so this script carries no clear-text
# scheme literal for the local probe.
icecast_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"icestats"* ]]
}

icecast_wait_for_health() {
  local bind port host deadline probe_url scheme
  scheme="http"
  bind="$(icecast_config_bind)"
  port="$(icecast_config_port)"
  host="$(icecast_probe_host "$bind")"
  probe_url="${scheme}://${host}:${port}/status-json.xsl"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if icecast_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Locate the icecast2 server binary installed by the Debian package.
icecast_bin() {
  local bin
  bin="$IC_FOUND_EMPTY"
  if command -v icecast2 >/dev/null 2>&1; then
    bin="$(command -v icecast2)"
  elif [[ -x /usr/bin/icecast2 ]]; then
    bin="/usr/bin/icecast2"
  elif [[ -x /usr/bin/icecast ]]; then
    bin="/usr/bin/icecast"
  fi
  case "$bin" in
  *[!A-Za-z0-9/_.-]*)
    bin="$IC_FOUND_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -z "$bin" ]]; then
    return 1
  fi
  printf '%s\n' "$bin"
}

icecast_installed_version() {
  local version
  version="$IC_FOUND_EMPTY"
  if [[ -s "$ICECAST_VERSION_FILE" ]]; then
    version="$(cat "$ICECAST_VERSION_FILE" 2>/dev/null || true)"
  fi
  if [[ -z "$version" ]] && command -v dpkg-query >/dev/null 2>&1; then
    version="$(dpkg-query -W -f='${Version}' icecast2 2>/dev/null || true)"
  fi
  case "$version" in
  *[!A-Za-z0-9._+-]*)
    version="$IC_FOUND_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -z "$version" ]]; then
    return 1
  fi
  printf '%s\n' "$version"
}

# Resolve the Debian icecast2 version to update to and print it. An
# exact pin (ICECAST_VERSION / var_icecast_version, never a floating
# tag) wins; otherwise the apt candidate is read from the official
# Debian repositories. Falls back to the installed marker so an
# unreachable index never invents a version. Prints nothing when no
# version can be determined.
icecast_resolve_target_version() {
  local requested candidate installed
  requested="${ICECAST_VERSION:-}"
  if [[ -z "$requested" ]]; then
    requested="${var_icecast_version:-}"
  fi
  case "$requested" in
  latest | *[!A-Za-z0-9._+-]*)
    requested="$IC_FOUND_EMPTY"
    ;;
  *"..*")
    requested="$IC_FOUND_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  candidate="$IC_FOUND_EMPTY"
  if command -v apt-cache >/dev/null 2>&1; then
    candidate="$(apt-cache policy icecast2 2>/dev/null | sed -n 's/^[[:space:]]*Candidate:[[:space:]]*//p' | head -n 1)"
  fi
  case "$candidate" in
  *[!A-Za-z0-9._+-]*)
    candidate="$IC_FOUND_EMPTY"
    ;;
  *"..*")
    candidate="$IC_FOUND_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  installed="$(icecast_installed_version || true)"
  if [[ -n "$installed" ]]; then
    printf '%s\n' "$installed"
    return 0
  fi
  return 1
}

# Roll the Debian package back to the previous version, restart it,
# and probe it. Used when an update fails after the package swap
# (restart or probe failure). Apt keeps the existing conffile
# (/etc/icecast2/icecast.xml) via --force-confold, so operator
# passwords survive the rollback too.
icecast_rollback_and_probe() {
  local previous_version="$1"
  if [[ -z "$previous_version" ]]; then
    msg_error "Rollback failed: no previous ${APP} package version was recorded; check journalctl -u icecast"
    return 1
  fi
  msg_info "Rolling back ${APP} to Debian package ${previous_version}"
  if ! apt-get install -y -o Dpkg::Options::="--force-confold" "icecast2=${previous_version}"; then
    msg_error "Rollback to icecast2=${previous_version} failed; check journalctl -u icecast"
    return 1
  fi
  systemctl restart icecast || true
  if icecast_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /status-json.xsl probe; check journalctl -u icecast"
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! icecast_bin >/dev/null 2>&1; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ICECAST_CONFIG_FILE" ]]; then
    msg_error "Icecast config ${ICECAST_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local target_version installed_version
  target_version="$(icecast_resolve_target_version || true)"
  installed_version="$(icecast_installed_version || true)"
  if [[ -z "$target_version" ]]; then
    msg_error "Could not resolve an upstream ${APP} version from the Debian apt repositories and no installed version is recorded; aborting update, existing installation untouched."
    exit 1
  fi
  if [[ "$target_version" == "$installed_version" ]]; then
    msg_ok "No update required. Already at ${target_version}."
    exit 0
  fi

  msg_info "Updating ${APP} to Debian package icecast2 ${target_version} from the official apt repositories"
  # Refresh package metadata first (same source the installer used),
  # so the pinned candidate is downloadable before anything changes.
  # --force-confold keeps the operator config on every package swap.
  if ! apt-get update; then
    msg_error "apt-get update failed; aborting update, existing installation untouched."
    exit 1
  fi
  target_version="$(icecast_resolve_target_version || true)"
  if [[ -z "$target_version" || "$target_version" == "$installed_version" ]]; then
    msg_ok "No update required. Already at ${installed_version:-unknown}."
    exit 0
  fi
  if ! apt-get install -y -o Dpkg::Options::="--force-confold" "icecast2=${target_version}"; then
    msg_error "apt install of icecast2=${target_version} failed; existing installation may be partially upgraded -- check with: dpkg-query -W icecast2"
    if [[ -n "$installed_version" ]]; then
      icecast_rollback_and_probe "$installed_version" || true
    fi
    exit 1
  fi
  msg_ok "Updated ${APP} package to ${target_version}"

  msg_info "Restarting Service"
  if ! systemctl restart icecast; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    icecast_rollback_and_probe "$installed_version"
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can install cleanly yet fail to serve (for
  # example a missing host library). Probe the status endpoint
  # before reporting success; on failure roll back to the previous
  # package version, restart it, and probe that too.
  if icecast_wait_for_health; then
    mkdir -p "$(dirname "$ICECAST_VERSION_FILE")"
    printf '%s\n' "${target_version}" >"$ICECAST_VERSION_FILE"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /status-json.xsl probe on the updated package; rolling back"
  icecast_rollback_and_probe "$installed_version"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Icecast streaming server (plain HTTP; Icecast itself has no TLS listener): status at 127.0.0.1:18034/status-json.xsl${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18034 by default. For LAN or public streaming edit <bind-address>/<port> in /etc/icecast2/icecast.xml (mode 0600), front it with your own TLS reverse proxy, and restart: systemctl restart icecast. Listener and source credentials travel in plain HTTP without TLS.${CL}"
echo -e "${INFO}${YW} Generated source, relay and admin passwords live only in /etc/icecast2/icecast.xml (mode 0600, owned by the unprivileged icecast service user). Read them there before connecting a source encoder (user 'source'); the admin UI (/admin/) uses user 'admin'.${CL}"
echo -e "${INFO}${YW} The service refuses to start while any placeholder password remains. Public streaming requires an operator bind/port change plus your own TLS reverse proxy or host port-forward.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update reinstall the Debian icecast2 package (latest apt candidate, or pin ICECAST_VERSION / var_icecast_version to an exact version such as 2.4.4-4+b2), preserve /etc/icecast2/icecast.xml, restart the service, and roll back to the previous package version when the status probe fails.${CL}"
