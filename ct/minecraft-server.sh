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
# Optional bind overrides, honored the same way in the ct and install
# scripts: empty keeps loopback 127.0.0.1:18138 (plain TCP, upstream
# default 0.0.0.0:25565).
export var_minecraft_server_host="${var_minecraft_server_host:-}"
export var_minecraft_server_port="${var_minecraft_server_port:-}"
# EULA acceptance (default true so a fresh install starts the service
# and passes the TCP port probe): set to "false" to review
# https://aka.ms/MinecraftEULA before first start; the installer then
# seeds eula=false and leaves the unit stopped until you edit
# eula.txt, set eula=true, and start it yourself.
export var_minecraft_server_accept_eula="${var_minecraft_server_accept_eula:-true}"

header_info "$APP"
variables
# Guarantee the slug matches install/minecraft-server-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Minecraft Server" would derive minecraftserver and miss the hyphenated slug).
NSAPP="minecraft-server"
var_install="${NSAPP}-install"
color
catch_errors

MINECRAFT_SERVER_VAR_DIR="/opt/minecraft-server/var/minecraft-server"
MINECRAFT_SERVER_CONFIG_FILE="/opt/minecraft-server/var/minecraft-server/server.properties"
MINECRAFT_SERVER_EULA_FILE="/opt/minecraft-server/var/minecraft-server/eula.txt"
MINECRAFT_SERVER_JAR="/opt/minecraft-server/share/minecraft-server/server.jar"
MINECRAFT_SERVER_VERSION_FILE="/opt/minecraft-server/.version"
MINECRAFT_SERVER_MANIFEST_URL="https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"
MINECRAFT_SERVER_DEFAULT_PORT="18138"
MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS="180"
MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT="3"
MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR="25"
MINECRAFT_SERVER_EMPTY=""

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
  local host="${MINECRAFT_SERVER_EMPTY}"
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

# server-port from the editable config, falling back to port 18138 when
# unset or out of range.
minecraft_server_config_port() {
  local port="${MINECRAFT_SERVER_EMPTY}"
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
# unparsable). OpenJDK prints e.g. openjdk version "25.0.1".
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

minecraft_server_record_version() {
  printf '%s\n' "$1" >"$MINECRAFT_SERVER_VERSION_FILE"
}

minecraft_server_rollback_and_probe() {
  local backup_jar="$1"
  if [[ -s "$backup_jar" ]]; then
    mv -f "$backup_jar" "$MINECRAFT_SERVER_JAR"
    systemctl restart minecraft-server || true
    if minecraft_server_wait_for_port; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the TCP port probe; check journalctl -u minecraft-server"
    fi
  else
    msg_error "Rollback backup jar missing; check journalctl -u minecraft-server"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -s "$MINECRAFT_SERVER_JAR" || ! -x /usr/local/bin/minecraft-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local java_major="${MINECRAFT_SERVER_EMPTY}"
  java_major="$(minecraft_server_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR)); then
    msg_error "${APP} requires Java ${MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR} or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  local manifest_json="${MINECRAFT_SERVER_EMPTY}" target_ver="${MINECRAFT_SERVER_EMPTY}" ver_url="${MINECRAFT_SERVER_EMPTY}" ver_json="${MINECRAFT_SERVER_EMPTY}" jar_url="${MINECRAFT_SERVER_EMPTY}" jar_sha1="${MINECRAFT_SERVER_EMPTY}" current_ver="${MINECRAFT_SERVER_EMPTY}"
  if ! manifest_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$MINECRAFT_SERVER_MANIFEST_URL")"; then
    msg_error "Failed to query Mojang version manifest"
    exit 1
  fi
  target_ver="$(printf '%s' "$manifest_json" | jq -r '.latest.release // empty')"
  ver_url="$(printf '%s' "$manifest_json" | jq -r --arg v "$target_ver" '.versions[] | select(.id == $v) | .url' | head -n 1)"
  if [[ -z "$target_ver" || -z "$ver_url" ]]; then
    msg_error "Could not resolve latest release metadata from Mojang manifest"
    exit 1
  fi
  current_ver="$(cat "$MINECRAFT_SERVER_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at ${current_ver}"
    exit 0
  fi

  if ! ver_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$ver_url")"; then
    msg_error "Failed to query Mojang release metadata for ${target_ver}"
    exit 1
  fi
  jar_url="$(printf '%s' "$ver_json" | jq -r '.downloads.server.url // empty')"
  jar_sha1="$(printf '%s' "$ver_json" | jq -r '.downloads.server.sha1 // empty')"
  if [[ -z "$jar_url" || ! "$jar_sha1" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Missing official server.jar URL or SHA-1 for ${target_ver}"
    exit 1
  fi

  local tmp_dir="${MINECRAFT_SERVER_EMPTY}" staged_jar="${MINECRAFT_SERVER_EMPTY}" backup_jar="${MINECRAFT_SERVER_JAR}.bak"
  tmp_dir="$(mktemp -d /tmp/minecraft-update.XXXXXX)"
  staged_jar="${tmp_dir}/server.jar"

  msg_info "Downloading ${APP} ${target_ver}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$staged_jar" "$jar_url"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to download server.jar for ${target_ver}; current version unchanged"
    exit 1
  fi
  if ! printf '%s  %s\n' "$jar_sha1" "$staged_jar" | sha1sum -c --status; then
    rm -rf "$tmp_dir"
    msg_error "SHA-1 verification failed for server.jar (${target_ver}); current version unchanged"
    exit 1
  fi
  msg_ok "Downloaded and verified ${APP} ${target_ver}"

  if ! minecraft_server_eula_accepted; then
    cp -a "$MINECRAFT_SERVER_JAR" "$backup_jar"
    mv -f "$staged_jar" "$MINECRAFT_SERVER_JAR"
    chmod 0644 "$MINECRAFT_SERVER_JAR"
    rm -rf "$tmp_dir"
    rm -f "$backup_jar"
    minecraft_server_record_version "$target_ver"
    msg_info "Minecraft EULA not accepted yet (${MINECRAFT_SERVER_EULA_FILE} lacks eula=true): server.jar updated to ${target_ver}, service left stopped. Read https://aka.ms/MinecraftEULA, set eula=true, then run: systemctl start minecraft-server"
    exit 0
  fi

  msg_info "Backing up existing ${APP} jar"
  if ! cp -a "$MINECRAFT_SERVER_JAR" "$backup_jar"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to back up ${APP} jar; running installation untouched"
    exit 1
  fi
  msg_info "Stopping Service"
  if ! systemctl stop minecraft-server; then
    rm -f "$backup_jar"
    rm -rf "$tmp_dir"
    msg_error "Failed to stop ${APP} service; running installation untouched"
    exit 1
  fi
  msg_ok "Stopped Service"
  if ! mv -f "$staged_jar" "$MINECRAFT_SERVER_JAR" || ! chmod 0644 "$MINECRAFT_SERVER_JAR"; then
    msg_error "Failed to install ${APP} ${target_ver}; rolling back"
    minecraft_server_rollback_and_probe "$backup_jar"
    exit 1
  fi
  rm -rf "$tmp_dir"

  msg_info "Starting Service"
  if ! systemctl start minecraft-server; then
    msg_error "Failed to start ${APP} ${target_ver}; rolling back"
    minecraft_server_rollback_and_probe "$backup_jar"
    exit 1
  fi
  msg_ok "Started Service"

  if minecraft_server_wait_for_port; then
    printf '%s\n' "$target_ver" >"$MINECRAFT_SERVER_VERSION_FILE"
    rm -f "$backup_jar"
    msg_ok "Updated ${APP} to ${target_ver} successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the TCP port probe on ${target_ver}; rolling back"
  minecraft_server_rollback_and_probe "$backup_jar"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Minecraft: Java Edition server endpoint (plain TCP, no TLS listener; loopback 127.0.0.1:${MINECRAFT_SERVER_DEFAULT_PORT} by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}127.0.0.1:${MINECRAFT_SERVER_DEFAULT_PORT}${CL}"
echo -e "${INFO}${YW} EULA: by default var_minecraft_server_accept_eula=true seeds eula=true and starts the service; read https://aka.ms/MinecraftEULA first, preset var_minecraft_server_accept_eula=false to review it before first start, or set eula=false in ${MINECRAFT_SERVER_EULA_FILE} and stop the service if you do not accept it${CL}"
echo -e "${INFO}${YW} Config/state lives under ${MINECRAFT_SERVER_VAR_DIR} (mode 0700; server.properties, eula.txt, world/). Back up the whole directory. The installer generated a strong rcon.password into ${MINECRAFT_SERVER_CONFIG_FILE} once (mode 0600, never printed, preserved across updates); RCON and query remain disabled in the sample.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:${MINECRAFT_SERVER_DEFAULT_PORT} by default (upstream default is 0.0.0.0:25565). For LAN or public play change server-ip/server-port in ${MINECRAFT_SERVER_CONFIG_FILE}, open the port deliberately in your firewall, and note the vanilla Java Edition protocol has NO TLS listener: use a VPN or a TCP proxy you control, never online-mode=false on an untrusted network.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update fetch the latest official server.jar from Mojang's piston-meta manifest, verify its SHA-1, back up the existing jar, re-probe the TCP port, and roll back automatically on failure.${CL}"
echo -e "${INFO}${YW} License: Minecraft: Java Edition server is proprietary Mojang software distributed under the Minecraft EULA, not open source; Java 25 (Temurin) is provisioned by the installer.${CL}"