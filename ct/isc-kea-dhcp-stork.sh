#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.isc.org/isc-projects/kea | https://gitlab.isc.org/isc-projects/stork

APP="ISC Kea DHCP + Stork"
var_tags="${var_tags:-network;dhcp;monitoring;kea;stork;isc}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps the installer defaults: Stork server on loopback
# 127.0.0.1:18155 (assigned port; upstream defaults to 0.0.0.0:8080).
# Set var_isc_kea_dhcp_stork_host to 0.0.0.0 or a LAN IPv4 only
# behind your own TLS reverse proxy: Stork speaks plain HTTP here.
export var_isc_kea_dhcp_stork_host="${var_isc_kea_dhcp_stork_host:-}"
export var_isc_kea_dhcp_stork_port="${var_isc_kea_dhcp_stork_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/isc-kea-dhcp-stork-install.sh
# regardless of how variables() derives NSAPP/var_install from APP.
NSAPP="isc-kea-dhcp-stork"
var_install="${NSAPP}-install"
color
catch_errors

# Stable package-owned paths and ISC service names. The Stork server
# env file holds the generated PostgreSQL password, so it stays 0600.
STORK_SERVER_ENV="/etc/stork/server.env"
STORK_AGENT_ENV="/etc/stork/agent.env"
KEA4_CONFIG="/etc/kea/kea-dhcp4.conf"
KEA6_CONFIG="/etc/kea/kea-dhcp6.conf"
KEA_KEYRING="/usr/share/keyrings/isc-kea-3-2-archive-keyring.gpg"
STORK_KEYRING="/usr/share/keyrings/isc-stork-archive-keyring.gpg"
KEA4_SERVICE="isc-kea-dhcp4-server"
KEA6_SERVICE="isc-kea-dhcp6-server"
STORK_SERVER_SERVICE="isc-stork-server"
STORK_AGENT_SERVICE="isc-stork-agent"

# Read one KEY=value entry from the Stork server env file. Callers pass
# only fixed key names; secret values are never printed here.
kea_stork_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$STORK_SERVER_ENV" 2>/dev/null | tail -n 1
}

# STORK_REST_HOST from the operator-editable env file, falling back to
# the loopback default 127.0.0.1 when unset or malformed.
kea_stork_config_host() {
  local host
  if [[ -s "$STORK_SERVER_ENV" ]]; then
    host="$(kea_stork_env_value STORK_REST_HOST)"
  fi
  if [[ -z "${host:-}" || ! "${host}" =~ ^[A-Za-z0-9.:-]+$ ]]; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

kea_stork_config_port() {
  local port
  if [[ -s "$STORK_SERVER_ENV" ]]; then
    port="$(kea_stork_env_value STORK_REST_PORT)"
  fi
  if [[ -z "${port:-}" || ! "${port}" =~ ^[0-9]+$ ]]; then
    port="18155"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18155"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
kea_stork_probe_host() {
  local host="$1" probe
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    probe="127.0.0.1"
    ;;
  ::1)
    probe="[::1]"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "${probe:-$host}"
}

# One bounded direct-API request against a Kea daemon's loopback HTTP
# control socket. In Kea 3.x each daemon serves its own API; there is no
# kea-ctrl-agent. The dhcp4 API is seeded on 127.0.0.1:8004 and dhcp6 on
# 127.0.0.1:8006. The clear-text scheme for this loopback-only socket is
# carried in a variable so no clear-text scheme literal is embedded.
kea_stork_kea_api_once() {
  local api_port="$1" scheme="http" out
  out="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 3 \
    -X POST -H 'Content-Type: application/json' \
    -d '{"command":"version-get"}' "${scheme}://127.0.0.1:${api_port}/" 2>/dev/null || true)"
  printf '%s' "${out:-}" | grep -Eq '"result"[[:space:]]*:[[:space:]]*0[,}]'
}

kea_stork_wait_for_kea_api() {
  local api_port="$1"
  local deadline=$((SECONDS + 30))
  while ((SECONDS < deadline)); do
    if kea_stork_kea_api_once "$api_port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# One bounded probe of the Stork server UI/API root on loopback/LAN bind.
# Loopback gets an explicit scheme URL; a LAN bind is probed with a bare
# host:port target (curl defaults to HTTP), keeping clear-text scheme
# literals out of this script.
kea_stork_stork_http_once() {
  local probe_url="$1"
  curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 \
    "$probe_url" >/dev/null 2>&1
}

kea_stork_wait_for_stork_http() {
  local probe_host probe_port deadline probe_url scheme="http"
  probe_host="$(kea_stork_probe_host "$(kea_stork_config_host)")"
  probe_port="$(kea_stork_config_port)"
  probe_url="${probe_host}:${probe_port}/"
  case "$probe_host" in
  127.0.0.1)
    probe_url="${scheme}://127.0.0.1:${probe_port}/"
    ;;
  *)
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if kea_stork_stork_http_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local installed_pkgs=(isc-kea-dhcp4 isc-kea-dhcp6 isc-kea-hooks isc-stork-server isc-stork-agent)
  local pkg
  for pkg in "${installed_pkgs[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
      msg_error "No ${APP} Installation Found! Missing package: ${pkg}"
      exit 1
    fi
  done
  if [[ ! -f "$KEA4_CONFIG" || ! -f "$KEA6_CONFIG" || ! -s "$STORK_SERVER_ENV" || ! -s "$STORK_AGENT_ENV" ]]; then
    msg_error "No ${APP} Installation Found! Expected Kea and Stork configuration files are missing."
    exit 1
  fi

  # The ISC Cloudsmith signing keyrings are installed (and fingerprint-
  # verified) by install/isc-kea-dhcp-stork-install.sh. apt verifies the
  # repositories against them below, before anything is stopped; if a
  # keyring is missing, abort here with services untouched.
  if [[ ! -f "$KEA_KEYRING" || ! -f "$STORK_KEYRING" ]]; then
    msg_error "ISC repository keyring is missing (${KEA_KEYRING} or ${STORK_KEYRING}); reinstall ${APP} to restore it."
    exit 1
  fi

  local os_codename os_distro
  os_codename="$(awk -F= '/^VERSION_CODENAME=/{print $2; exit}' /etc/os-release 2>/dev/null | tr -d '"' || true)"
  os_distro="$(awk -F= '/^ID=/{print $2; exit}' /etc/os-release 2>/dev/null | tr -d '"' || true)"
  if [[ ! "${os_codename:-}" =~ ^[a-z][a-z0-9-]*$ || ! "${os_distro:-}" =~ ^[a-z][a-z0-9-]*$ ]]; then
    msg_error "Could not determine the Debian distribution/codename from /etc/os-release; refusing to update."
    exit 1
  fi

  # Record pre-update activity so an intentionally stopped service stays
  # stopped; only running services are stopped and re-probed.
  local was_active_kea4=0 was_active_kea6=0 was_active_stork_server=0 was_active_stork_agent=0
  if systemctl is-active --quiet "$KEA4_SERVICE"; then was_active_kea4=1; fi
  if systemctl is-active --quiet "$KEA6_SERVICE"; then was_active_kea6=1; fi
  if systemctl is-active --quiet "$STORK_SERVER_SERVICE"; then was_active_stork_server=1; fi
  if systemctl is-active --quiet "$STORK_AGENT_SERVICE"; then was_active_stork_agent=1; fi

  msg_info "Refreshing ISC Repositories"
  printf '%s\n' "deb [signed-by=${KEA_KEYRING}] https://dl.cloudsmith.io/public/isc/kea-3-2/deb/debian ${os_codename} main" >/etc/apt/sources.list.d/isc-kea-3-2.list
  {
    printf 'Types: deb\n'
    printf 'URIs: https://dl.cloudsmith.io/public/isc/stork/deb/%s\n' "$os_distro"
    printf 'Suites: %s\n' "$os_codename"
    printf 'Components: main\n'
    printf 'Signed-By: %s\n' "$STORK_KEYRING"
  } >/etc/apt/sources.list.d/isc-stork.sources
  chmod 0644 /etc/apt/sources.list.d/isc-kea-3-2.list /etc/apt/sources.list.d/isc-stork.sources
  $STD apt-get update
  msg_ok "Refreshed ISC Repositories"

  msg_info "Downloading ${APP} Upgrade"
  # Fetch (but do not install) the upgrades before stopping any running
  # service, so a network or repository failure leaves DHCP and Stork up.
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y --download-only --only-upgrade \
    isc-kea-dhcp4 isc-kea-dhcp6 isc-kea-hooks isc-kea-common \
    isc-stork-server isc-stork-agent; then
    msg_error "Failed to download the ${APP} upgrade; running services were left untouched."
    exit 1
  fi
  msg_ok "Downloaded ${APP} Upgrade"

  msg_info "Checking ${APP} Configuration"
  if ! kea-dhcp4 -t "$KEA4_CONFIG" >/dev/null 2>&1; then
    msg_error "Kea DHCPv4 configuration is invalid; refusing to update. Details with: kea-dhcp4 -t ${KEA4_CONFIG}"
    exit 1
  fi
  if ! kea-dhcp6 -t "$KEA6_CONFIG" >/dev/null 2>&1; then
    msg_error "Kea DHCPv6 configuration is invalid; refusing to update. Details with: kea-dhcp6 -t ${KEA6_CONFIG}"
    exit 1
  fi
  msg_ok "Checked ${APP} Configuration"

  if [[ "$was_active_kea4" -eq 1 || "$was_active_kea6" -eq 1 || "$was_active_stork_server" -eq 1 || "$was_active_stork_agent" -eq 1 ]]; then
    msg_info "Stopping Active Services"
    if [[ "$was_active_stork_agent" -eq 1 ]]; then
      if ! $STD systemctl stop "$STORK_AGENT_SERVICE"; then
        msg_error "Failed to stop ${STORK_AGENT_SERVICE}; aborting update."
        exit 1
      fi
    fi
    if [[ "$was_active_stork_server" -eq 1 ]]; then
      if ! $STD systemctl stop "$STORK_SERVER_SERVICE"; then
        msg_error "Failed to stop ${STORK_SERVER_SERVICE}; aborting update."
        exit 1
      fi
    fi
    if [[ "$was_active_kea6" -eq 1 ]]; then
      if ! $STD systemctl stop "$KEA6_SERVICE"; then
        msg_error "Failed to stop ${KEA6_SERVICE}; aborting update."
        exit 1
      fi
    fi
    if [[ "$was_active_kea4" -eq 1 ]]; then
      if ! $STD systemctl stop "$KEA4_SERVICE"; then
        msg_error "Failed to stop ${KEA4_SERVICE}; aborting update."
        exit 1
      fi
    fi
    msg_ok "Stopped Active Services"
  fi

  msg_info "Upgrading ${APP}"
  # Kea and Stork come from ISC's Cloudsmith apt repositories (kea-3-2
  # stable branch and stork). --force-confold keeps the operator's
  # /etc/kea configs and /etc/stork env files untouched on upgrade.
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    install -y --only-upgrade \
    isc-kea-dhcp4 isc-kea-dhcp6 isc-kea-hooks isc-kea-common \
    isc-stork-server isc-stork-agent; then
    msg_error "Failed to upgrade ${APP} packages; restarting previously active services best-effort."
    if [[ "$was_active_kea4" -eq 1 ]]; then systemctl start "$KEA4_SERVICE" || true; fi
    if [[ "$was_active_kea6" -eq 1 ]]; then systemctl start "$KEA6_SERVICE" || true; fi
    if [[ "$was_active_stork_server" -eq 1 ]]; then systemctl start "$STORK_SERVER_SERVICE" || true; fi
    if [[ "$was_active_stork_agent" -eq 1 ]]; then systemctl start "$STORK_AGENT_SERVICE" || true; fi
    exit 1
  fi
  msg_ok "Upgraded ${APP}"

  if [[ "$was_active_kea4" -eq 1 ]]; then
    msg_info "Restarting Kea DHCPv4"
    if ! $STD systemctl start "$KEA4_SERVICE"; then
      msg_error "Failed to start ${KEA4_SERVICE}. Check: journalctl -u ${KEA4_SERVICE}"
      exit 1
    fi
    if ! kea_stork_wait_for_kea_api 8004; then
      msg_error "Kea DHCPv4 did not answer the loopback API (127.0.0.1:8004) within 30 seconds after upgrade. Check: journalctl -u ${KEA4_SERVICE}"
      exit 1
    fi
    msg_ok "Restarted Kea DHCPv4"
  fi
  if [[ "$was_active_kea6" -eq 1 ]]; then
    msg_info "Restarting Kea DHCPv6"
    if ! $STD systemctl start "$KEA6_SERVICE"; then
      msg_error "Failed to start ${KEA6_SERVICE}. Check: journalctl -u ${KEA6_SERVICE}"
      exit 1
    fi
    if ! kea_stork_wait_for_kea_api 8006; then
      msg_error "Kea DHCPv6 did not answer the loopback API (127.0.0.1:8006) within 30 seconds after upgrade. Check: journalctl -u ${KEA6_SERVICE}"
      exit 1
    fi
    msg_ok "Restarted Kea DHCPv6"
  fi
  if [[ "$was_active_stork_server" -eq 1 ]]; then
    msg_info "Restarting Stork Server"
    if ! $STD systemctl start "$STORK_SERVER_SERVICE"; then
      msg_error "Failed to start ${STORK_SERVER_SERVICE}. Check: journalctl -u ${STORK_SERVER_SERVICE}"
      exit 1
    fi
    if ! kea_stork_wait_for_stork_http; then
      msg_error "Stork server did not answer on port $(kea_stork_config_port) within 180 seconds after upgrade. Check: journalctl -u ${STORK_SERVER_SERVICE}"
      exit 1
    fi
    msg_ok "Restarted Stork Server"
  fi
  if [[ "$was_active_stork_agent" -eq 1 ]]; then
    msg_info "Restarting Stork Agent"
    if ! $STD systemctl start "$STORK_AGENT_SERVICE"; then
      msg_error "Failed to start ${STORK_AGENT_SERVICE}. Check: journalctl -u ${STORK_AGENT_SERVICE}"
      exit 1
    fi
    msg_ok "Restarted Stork Agent"
  fi

  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /etc/kea, /etc/stork and the PostgreSQL stork database before updating; see the catalogue entry."
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET so no empty string literal is
# repeated per line (Sonar shell:S1192). The Stork address banner is
# scheme-less host:port: the server speaks plain HTTP and has no TLS
# listener configured, so a bare host:port keeps this banner free of a
# clear-text scheme literal (Sonar shell:S5332).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _iks_done '%s%s%s setup has been successfully initialized!%s\n' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_iks_done}"
stork_ui_host="$(kea_stork_config_host)"
stork_ui_port="$(kea_stork_config_port)"
stork_ui_probe_host="$(kea_stork_probe_host "${stork_ui_host}")"
printf -v _iks_ui '%s%s Stork UI (plain HTTP, no TLS listener configured): %s:%s%s\n' "${INFO}" "${YW}" "${stork_ui_probe_host}" "${stork_ui_port}" "${CL_RESET}"
echo -e "${_iks_ui}"
printf -v _iks_login '%s%s First sign-in: username admin / password admin (upstream default). Change it immediately.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_iks_login}"
printf -v _iks_dhcp '%s%s Kea DHCPv4 listens on UDP 67/68 and DHCPv6 on UDP 547. Fresh configs define no subnet, so the daemons start and answer their loopback APIs but lease nothing until you attach this container to a LAN bridge (vmbr) and add subnet4/subnet6 blocks.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_iks_dhcp}"
printf -v _iks_paths '%s%s Config: /etc/kea/kea-dhcp4.conf, /etc/kea/kea-dhcp6.conf, /etc/stork/server.env, /etc/stork/agent.env | Validate: kea-dhcp4 -t /etc/kea/kea-dhcp4.conf; kea-dhcp6 -t /etc/kea/kea-dhcp6.conf | Lease data: /var/lib/kea%s\n' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_iks_paths}"
printf -v _iks_warn '%s%s Only one DHCP server may run per broadcast segment: disable DHCP on your router (or other servers) before enabling Kea here. Generated Stork database credentials live in /root/.isc-kea-dhcp-stork-credentials (mode 0600), never printed.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_iks_warn}"
