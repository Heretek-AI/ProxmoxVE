#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.minecraft.net/en-us/download/server

APP="Minecraft Server"
var_tags="${var_tags:-gaming;minecraft;games}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18138 (plain TCP, upstream default 0.0.0.0:25565).
export var_minecraft_server_host="${var_minecraft_server_host:-}"
export var_minecraft_server_port="${var_minecraft_server_port:-}"
# Explicit EULA opt-in (default empty/false): the installer never
# accepts the Minecraft EULA on the operator's behalf. Set to "true"
# only when you have read and accept https://aka.ms/MinecraftEULA.
export var_minecraft_server_accept_eula="${var_minecraft_server_accept_eula:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/minecraft-server-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Minecraft Server" would derive minecraftserver and miss the hyphenated slug).
NSAPP="minecraft-server"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config/EULA outside the versioned tap keg (mirrors
# the formula's var/minecraft-server layout; survives current swaps).
MINECRAFT_SERVER_VAR_DIR="/opt/minecraft-server/var/minecraft-server"
MINECRAFT_SERVER_CONFIG_FILE="/opt/minecraft-server/var/minecraft-server/server.properties"
MINECRAFT_SERVER_EULA_FILE="/opt/minecraft-server/var/minecraft-server/eula.txt"
MINECRAFT_SERVER_DEFAULT_PORT="18138"
MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS="120"
MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT="3"
MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR="25"
MINECRAFT_SERVER_VERSION_PIN="26.4"

# server.properties parser: last key=value wins (sed strips whitespace).
minecraft_server_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$MINECRAFT_SERVER_CONFIG_FILE" 2>/dev/null | tail -n 1 | tr -d '\r'
}

# server-ip from the editable config, falling back to loopback 127.0.0.1
# when unset or malformed. An empty server-ip in upstream means all
# interfaces; the installer seeds 127.0.0.1 and this parser uses loopback
# for diagnostics when the file has no usable value.
minecraft_server_config_host() {
  local host=""
  if [[ -s "$MINECRAFT_SERVER_CONFIG_FILE" ]]; then
    host="$(minecraft_server_config_value server-ip)"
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

# server-port from the editable config, falling back to the tap
# registry port 18138 when unset or out of range.
minecraft_server_config_port() {
  local port=""
  if [[ -s "$MINECRAFT_SERVER_CONFIG_FILE" ]]; then
    port="$(minecraft_server_config_value server-port)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$MINECRAFT_SERVER_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MINECRAFT_SERVER_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
minecraft_server_probe_host() {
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

minecraft_server_eula_accepted() {
  [[ -s "$MINECRAFT_SERVER_EULA_FILE" ]] &&
    grep -Eiq '^[[:space:]]*eula[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$MINECRAFT_SERVER_EULA_FILE"
}

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1".
minecraft_server_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Bounded TCP probe: the vanilla server listens on its game port and has
# no HTTP health endpoint. The /dev/tcp connect runs under timeout so a
# black-holed address cannot hang the probe loop.
minecraft_server_wait_for_port() {
  local host port deadline
  host="$(minecraft_server_probe_host "$(minecraft_server_config_host)")"
  port="$(minecraft_server_config_port)"
  deadline=$((SECONDS + MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS))
  while ((SECONDS < deadline)); do
    if timeout "$MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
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

  if [[ ! -L /opt/minecraft-server/current && ! -x /opt/minecraft-server/current/bin/minecraft-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone package is the pinned Minecraft server.jar plus its
  # launcher; it bundles no JRE and the launcher resolves java from PATH.
  # Upstream 26.4 requires Java 25 (java-runtime-epsilon). Fail before
  # touching the tap package when the runtime no longer matches.
  local java_major=""
  java_major="$(minecraft_server_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR)); then
    msg_error "${APP} requires Java ${MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR} or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (minecraft-server-latest / minecraft-server-<version>),
  # never the repository-wide latest, so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/minecraft-server-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # Exact version pin deliberately: the per-package tap release manifest
  # is releases-shaped ({"releases":{...}}), while tap_pkg_update's
  # "latest" resolution expects a top-level packages/artifacts array and
  # fails closed. Keep the pin in step with homebrew-tap pkg/packages.json
  # and the installer; a newer tap build is picked up when this script's
  # pin is bumped.
  local version="$MINECRAFT_SERVER_VERSION_PIN"
  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/minecraft-server/current 2>/dev/null || true)
  if ! tap_pkg_update minecraft-server "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/minecraft-server/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback minecraft-server || msg_error "Rollback failed"
      ln -sf /opt/minecraft-server/current/bin/minecraft-server /usr/local/bin/minecraft-server 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/minecraft-server/current/bin/minecraft-server /usr/local/bin/minecraft-server
  msg_ok "Updated ${APP} package"

  if ! minecraft_server_eula_accepted; then
    msg_info "Minecraft EULA not accepted yet (${MINECRAFT_SERVER_EULA_FILE} lacks eula=true): package updated, service left stopped. Read https://aka.ms/MinecraftEULA, set eula=true, then run: systemctl start minecraft-server"
    exit 0
  fi

  msg_info "Restarting Service"
  if ! systemctl restart minecraft-server; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback minecraft-server; then
      ln -sf /opt/minecraft-server/current/bin/minecraft-server /usr/local/bin/minecraft-server
      systemctl restart minecraft-server || true
    else
      msg_error "Rollback failed; check journalctl -u minecraft-server"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to bind
  # its port (for example a Java runtime edge the version check does not
  # catch). Probe the TCP game port before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if minecraft_server_wait_for_port; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the TCP port probe on the updated package; rolling back"
  if tap_pkg_rollback minecraft-server; then
    ln -sf /opt/minecraft-server/current/bin/minecraft-server /usr/local/bin/minecraft-server
    systemctl restart minecraft-server || true
    if minecraft_server_wait_for_port; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the TCP port probe; check journalctl -u minecraft-server"
    fi
  else
    msg_error "Rollback failed; check journalctl -u minecraft-server"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Minecraft: Java Edition server endpoint (plain TCP, no TLS listener; loopback 127.0.0.1:${MINECRAFT_SERVER_DEFAULT_PORT} by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}127.0.0.1:${MINECRAFT_SERVER_DEFAULT_PORT}${CL}"
echo -e "${INFO}${YW} EULA: the installer never accepts the Minecraft EULA for you. With the default MINECRAFT_SERVER_ACCEPT_EULA=false the service is installed and enabled but NOT started until you edit ${MINECRAFT_SERVER_EULA_FILE}, set eula=true (https://aka.ms/MinecraftEULA), and run: systemctl start minecraft-server${CL}"
echo -e "${INFO}${YW} Config/state lives under ${MINECRAFT_SERVER_VAR_DIR} (mode 0700; server.properties, eula.txt, world/). Back up the whole directory. The installer generated a strong rcon.password into ${MINECRAFT_SERVER_CONFIG_FILE} once (mode 0600, never printed, preserved across updates); RCON and query remain disabled in the sample.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:${MINECRAFT_SERVER_DEFAULT_PORT} by default (upstream default is 0.0.0.0:25565). For LAN or public play change server-ip/server-port in ${MINECRAFT_SERVER_CONFIG_FILE}, open the port deliberately in your firewall, and note the vanilla Java Edition protocol has NO TLS listener: use a VPN or a TCP proxy you control, never online-mode=false on an untrusted network.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update run tap_pkg_update minecraft-server ${MINECRAFT_SERVER_VERSION_PIN} from the minecraft-server-latest release (exact pin because the per-package manifest is releases-shaped), re-probe the TCP port, and roll back on failure; the standalone artifact must be published first. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback minecraft-server && systemctl restart minecraft-server${CL}"
echo -e "${INFO}${YW} License: Minecraft: Java Edition server is proprietary Mojang software distributed under the Minecraft EULA, not open source; Java 25 (Temurin) is provisioned by the installer and is not bundled in the tap package.${CL}"
