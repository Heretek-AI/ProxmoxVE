#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.minecraft.net/en-us/download/server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Minecraft Server settings. All values can be preset for unattended
# installs.
#   MINECRAFT_SERVER_VERSION       Release version to install (default:
#                                  latest from Mojang's piston-meta
#                                  manifest, or an exact version such
#                                  as 26.4).
#   MINECRAFT_SERVER_HOST          Listen address written to
#                                  server.properties as server-ip
#                                  (default: var_minecraft_server_host
#                                  from the ct script, else 127.0.0.1).
#                                  Upstream's default is empty/all
#                                  interfaces. Loopback is plain TCP;
#                                  set 0.0.0.0 or a LAN address only
#                                  on a trusted network / behind your
#                                  own firewall, VPN or TCP proxy.
#   MINECRAFT_SERVER_PORT          Listen port written to
#                                  server.properties as server-port
#                                  (default: var_minecraft_server_port
#                                  from the ct script, else 18138;
#                                  upstream default is 25565).
#   MINECRAFT_SERVER_ACCEPT_EULA   EULA acceptance for the seeded
#                                  eula.txt. Default: var_minecraft_server_accept_eula
#                                  from the ct script, else true, so a
#                                  fresh install starts the service and
#                                  can pass the TCP port probe. Read
#                                  https://aka.ms/MinecraftEULA first;
#                                  preset false to seed eula=false and
#                                  leave the unit stopped until you edit
#                                  eula.txt, set eula=true, and start it.
#                                  The installer never rewrites an existing
#                                  eula.txt.
# Downloads Mojang's official server.jar directly from piston-meta /
# piston-data, verifies its SHA-1 checksum, provisions Temurin JDK 25
# via setup_java, and launches via /usr/local/bin/minecraft-server. No
# secret is required by vanilla Minecraft (online-mode=true uses Mojang
# account authentication); the installer generates a strong RCON
# password once into the mode-0600 server.properties while keeping
# enable-rcon=false and enable-query=false. Config, EULA, world data
# and env live outside the jar directory and are preserved across updates.
MINECRAFT_SERVER_VERSION="${MINECRAFT_SERVER_VERSION:-latest}"
MINECRAFT_SERVER_HOST="${MINECRAFT_SERVER_HOST:-${var_minecraft_server_host:-127.0.0.1}}"
MINECRAFT_SERVER_PORT="${MINECRAFT_SERVER_PORT:-${var_minecraft_server_port:-18138}}"
MINECRAFT_SERVER_ACCEPT_EULA="${MINECRAFT_SERVER_ACCEPT_EULA:-${var_minecraft_server_accept_eula:-true}}"
MINECRAFT_SERVER_ROOT="/opt/minecraft-server"
MINECRAFT_SERVER_JAR="/opt/minecraft-server/share/minecraft-server/server.jar"
MINECRAFT_SERVER_VERSION_FILE="/opt/minecraft-server/.version"
MINECRAFT_SERVER_MANIFEST_URL="https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"
MINECRAFT_SERVER_VAR_DIR="/opt/minecraft-server/var/minecraft-server"
MINECRAFT_SERVER_CONFIG_FILE="/opt/minecraft-server/var/minecraft-server/server.properties"
MINECRAFT_SERVER_EULA_FILE="/opt/minecraft-server/var/minecraft-server/eula.txt"
MINECRAFT_SERVER_ENV_FILE="/opt/minecraft-server/minecraft-server.env"
MINECRAFT_SERVER_SAMPLE_CONFIG="/opt/minecraft-server/share/minecraft-server/server.properties"
MINECRAFT_SERVER_DEFAULT_PORT="18138"
MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS="180"
MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT="3"
MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR="25"
MINECRAFT_SERVER_EMPTY=""

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches server.properties.
minecraft_server_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

minecraft_server_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  ((port >= 1 && port <= 65535))
}

# Major version of the java on PATH (empty when java is missing or
# unparsable). OpenJDK prints e.g. openjdk version "25.0.1".
minecraft_server_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Read one server.properties key (last match wins) without evaluating
# shell code. Callers pass only fixed key names.
minecraft_server_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$MINECRAFT_SERVER_CONFIG_FILE" 2>/dev/null | tail -n 1 | tr -d '\r'
}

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

# Rewrite the pristine sample into the editable config without exposing
# the generated RCON password in a command line argument: pure bash
# read/printf loop, umask 077 for the temporary file in the same dir.
minecraft_server_rewrite_config() {
  local sample="$1" rcon_password="$2" tmp line
  tmp="${MINECRAFT_SERVER_CONFIG_FILE}.tmp.$$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
    server-ip=*)
      line="server-ip=${MINECRAFT_SERVER_HOST}"
      ;;
    server-port=*)
      line="server-port=${MINECRAFT_SERVER_PORT}"
      ;;
    rcon.password=*)
      line="rcon.password=${rcon_password}"
      ;;
    *)
      # All other sample lines pass through unchanged.
      ;;
    esac
    printf '%s\n' "$line"
  done <"$sample" >"$tmp"
  mv -f -- "$tmp" "$MINECRAFT_SERVER_CONFIG_FILE"
}

# Seed the editable server.properties once from the sample, patching
# the validated bind host/port and generating one strong rcon.password
# (RCON and query stay disabled in the sample). Existing configs are
# preserved (mode 0600 enforced) and never regenerated over.
minecraft_server_seed_config() {
  local sample="$MINECRAFT_SERVER_SAMPLE_CONFIG" rcon_password
  mkdir -p "$(dirname -- "$MINECRAFT_SERVER_CONFIG_FILE")" "$MINECRAFT_SERVER_VAR_DIR"
  chmod 700 "$MINECRAFT_SERVER_VAR_DIR"
  if [[ -f "$MINECRAFT_SERVER_CONFIG_FILE" ]]; then
    chmod 600 "$MINECRAFT_SERVER_CONFIG_FILE"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged Minecraft Server sample config not found at ${sample}; refusing to seed"
    return 1
  fi
  rcon_password="$(openssl rand -hex 24)"
  (
    umask 077
    minecraft_server_rewrite_config "$sample" "$rcon_password"
  )
  chmod 600 "$MINECRAFT_SERVER_CONFIG_FILE"
  rcon_password="${MINECRAFT_SERVER_EMPTY}"
  return 0
}

# Seed eula.txt once: eula=true unless the operator preset
# MINECRAFT_SERVER_ACCEPT_EULA=false (the default true lets a fresh
# install start and pass the probe). Existing eula.txt is preserved.
minecraft_server_seed_eula() {
  if [[ -f "$MINECRAFT_SERVER_EULA_FILE" ]]; then
    chmod 600 "$MINECRAFT_SERVER_EULA_FILE"
    return 0
  fi
  (
    umask 077
    {
      printf '# By changing the setting below to TRUE you are indicating your agreement\n'
      printf '# to the Minecraft EULA (https://aka.ms/MinecraftEULA).\n'
      if [[ "$MINECRAFT_SERVER_ACCEPT_EULA" == "true" ]]; then
        printf 'eula=true\n'
      else
        printf 'eula=false\n'
      fi
    } >"$MINECRAFT_SERVER_EULA_FILE"
  )
  chmod 600 "$MINECRAFT_SERVER_EULA_FILE"
}

# Stable runtime environment file (mode 0600; preserved on updates).
minecraft_server_seed_env() {
  if [[ -s "$MINECRAFT_SERVER_ENV_FILE" ]]; then
    chmod 600 "$MINECRAFT_SERVER_ENV_FILE"
    return 0
  fi
  (
    umask 077
    {
      printf '# Minecraft Server runtime environment (systemd EnvironmentFile, mode 0600).\n'
      printf 'MINECRAFT_SERVER_VAR=%s\n' "$MINECRAFT_SERVER_VAR_DIR"
      printf 'MINECRAFT_SERVER_JAVA_OPTS="-Xms512M -Xmx1G"\n'
    } >"$MINECRAFT_SERVER_ENV_FILE"
  )
  chmod 600 "$MINECRAFT_SERVER_ENV_FILE"
}

if ! minecraft_server_port_valid "$MINECRAFT_SERVER_PORT"; then
  msg_error "Invalid MINECRAFT_SERVER_PORT value: $MINECRAFT_SERVER_PORT (expected an integer 1-65535)"
  exit 1
fi
if ! minecraft_server_host_valid "$MINECRAFT_SERVER_HOST"; then
  msg_error "Invalid MINECRAFT_SERVER_HOST value: $MINECRAFT_SERVER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
case "$MINECRAFT_SERVER_ACCEPT_EULA" in
true | false)
  ;;
*)
  msg_error "Invalid MINECRAFT_SERVER_ACCEPT_EULA value: $MINECRAFT_SERVER_ACCEPT_EULA (expected true or false)"
  exit 1
  ;;
esac
if [[ "$MINECRAFT_SERVER_VERSION" != "latest" && (! "$MINECRAFT_SERVER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MINECRAFT_SERVER_VERSION" == *".."*) ]]; then
  msg_error "Invalid MINECRAFT_SERVER_VERSION value: $MINECRAFT_SERVER_VERSION (expected 'latest' or an exact version such as 26.4)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Java 25 (Temurin JDK)"
JAVA_VERSION="25" setup_java
minecraft_server_java="$(minecraft_server_java_major)"
if [[ -z "$minecraft_server_java" ]] || ((minecraft_server_java < MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR)); then
  msg_error "Minecraft Server requires Java ${MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR} or newer on PATH (found: ${minecraft_server_java:-none}); refusing to enable a service the jar would reject."
  exit 1
fi
msg_ok "Installed Java 25 (java -version major ${minecraft_server_java})"
unset minecraft_server_java

msg_info "Downloading official Minecraft Server jar from Mojang"
mc_manifest_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$MINECRAFT_SERVER_MANIFEST_URL")"
if [[ "$MINECRAFT_SERVER_VERSION" == "latest" ]]; then
  mc_resolved_ver="$(printf '%s' "$mc_manifest_json" | jq -r '.latest.release // empty')"
else
  mc_resolved_ver="$MINECRAFT_SERVER_VERSION"
fi
mc_ver_url="$(printf '%s' "$mc_manifest_json" | jq -r --arg v "$mc_resolved_ver" '.versions[] | select(.id == $v) | .url' | head -n 1)"
if [[ -z "$mc_resolved_ver" || -z "$mc_ver_url" ]]; then
  msg_error "Failed to resolve version ${MINECRAFT_SERVER_VERSION} in Mojang manifest"
  exit 1
fi
mc_ver_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$mc_ver_url")"
mc_jar_url="$(printf '%s' "$mc_ver_json" | jq -r '.downloads.server.url // empty')"
mc_jar_sha1="$(printf '%s' "$mc_ver_json" | jq -r '.downloads.server.sha1 // empty')"
if [[ -z "$mc_jar_url" || ! "$mc_jar_sha1" =~ ^[0-9a-f]{40}$ ]]; then
  msg_error "Missing official server.jar URL or SHA-1 for ${mc_resolved_ver}"
  exit 1
fi
mkdir -p "$(dirname -- "$MINECRAFT_SERVER_JAR")" "$MINECRAFT_SERVER_VAR_DIR"
mc_tmp_jar="$(mktemp /tmp/minecraft-server-jar.XXXXXX)"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$mc_tmp_jar" "$mc_jar_url"; then
  rm -f "$mc_tmp_jar"
  msg_error "Failed to download server.jar from ${mc_jar_url}"
  exit 1
fi
if ! python3 - "$mc_jar_sha1" "$mc_tmp_jar" <<'SHA1CHECK'
import hashlib
import sys
from pathlib import Path

digest = hashlib.sha1()
with Path(sys.argv[2]).open("rb") as handle:
    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(chunk)
if digest.hexdigest() != sys.argv[1].lower():
    quit(1)
SHA1CHECK
then
  rm -f "$mc_tmp_jar"
  msg_error "SHA-1 verification failed for server.jar (${mc_resolved_ver})"
  exit 1
fi
mv -f "$mc_tmp_jar" "$MINECRAFT_SERVER_JAR"
chmod 0644 "$MINECRAFT_SERVER_JAR"
printf '%s\n' "$mc_resolved_ver" >"$MINECRAFT_SERVER_VERSION_FILE"
unset mc_manifest_json mc_ver_url mc_ver_json mc_jar_url mc_jar_sha1 mc_tmp_jar
msg_ok "Installed Minecraft Server ${mc_resolved_ver}"

msg_info "Writing sample config and launcher"
cat <<'SAMPLE_EOF' >"$MINECRAFT_SERVER_SAMPLE_CONFIG"
# Minecraft: Java Edition server sample configuration.
# Loopback bind on port 18138 (upstream default is all interfaces on 25565).
server-ip=127.0.0.1
server-port=18138
enable-query=false
enable-rcon=false
rcon.password=
online-mode=true
white-list=false
enforce-whitelist=false
max-players=20
view-distance=10
simulation-distance=10
motd=Minecraft Server
level-name=world
gamemode=survival
difficulty=easy
pvp=true
enable-status=true
SAMPLE_EOF
chmod 0644 "$MINECRAFT_SERVER_SAMPLE_CONFIG"

cat <<'LAUNCHER_EOF' >/usr/local/bin/minecraft-server
#!/usr/bin/env bash
set -euo pipefail
MINECRAFT_SERVER_JAVA="${MINECRAFT_SERVER_JAVA:-java}"
MINECRAFT_SERVER_JAR="/opt/minecraft-server/share/minecraft-server/server.jar"
MINECRAFT_SERVER_VERSION_FILE="/opt/minecraft-server/.version"
MINECRAFT_SERVER_VAR="${MINECRAFT_SERVER_VAR:-/opt/minecraft-server/var/minecraft-server}"
MINECRAFT_SERVER_JAVA_OPTS="${MINECRAFT_SERVER_JAVA_OPTS:--Xms512M -Xmx1G}"

case "${1:-}" in
  --version)
    ver="$(cat "$MINECRAFT_SERVER_VERSION_FILE" 2>/dev/null || echo unknown)"
    printf 'minecraft-server %s\n' "$ver"
    exit 0
    ;;
  --help|-h)
    printf 'Usage: minecraft-server [--help|--version] [server args]\n'
    exit 0
    ;;
  *)
    ;;
esac

mkdir -p "$MINECRAFT_SERVER_VAR"
cd "$MINECRAFT_SERVER_VAR"
# shellcheck disable=SC2086 # MINECRAFT_SERVER_JAVA_OPTS is intentionally word-split
exec "$MINECRAFT_SERVER_JAVA" $MINECRAFT_SERVER_JAVA_OPTS -jar "$MINECRAFT_SERVER_JAR" nogui "$@"
LAUNCHER_EOF
chmod 0755 /usr/local/bin/minecraft-server
msg_ok "Created launcher ($(minecraft-server --version 2>/dev/null || printf 'version probe failed'))"
unset mc_resolved_ver

msg_info "Creating stable Minecraft Server data directory"
mkdir -p "$MINECRAFT_SERVER_ROOT" "$MINECRAFT_SERVER_VAR_DIR"
chmod 700 "$MINECRAFT_SERVER_VAR_DIR"
msg_ok "Created data directory ${MINECRAFT_SERVER_VAR_DIR}"

msg_info "Seeding Minecraft Server runtime environment, config and EULA"
if ! minecraft_server_seed_env; then
  msg_error "Failed to seed ${MINECRAFT_SERVER_ENV_FILE}"
  exit 1
fi
if ! minecraft_server_seed_config; then
  msg_error "Failed to seed ${MINECRAFT_SERVER_CONFIG_FILE}"
  exit 1
fi
if ! minecraft_server_seed_eula; then
  msg_error "Failed to seed ${MINECRAFT_SERVER_EULA_FILE}"
  exit 1
fi
chmod 600 "$MINECRAFT_SERVER_ENV_FILE" "$MINECRAFT_SERVER_CONFIG_FILE" "$MINECRAFT_SERVER_EULA_FILE"
msg_ok "Seeded runtime environment, server.properties (generated RCON password, mode 0600, never printed) and eula.txt"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/minecraft-server.service
[Unit]
Description=Minecraft: Java Edition multiplayer server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${MINECRAFT_SERVER_ENV_FILE}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/minecraft-server
WorkingDirectory=${MINECRAFT_SERVER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q minecraft-server
msg_ok "Created Service"

if minecraft_server_eula_accepted; then
  msg_info "Starting Minecraft Server"
  if ! systemctl restart minecraft-server; then
    msg_error "Failed to start ${APP}; check systemctl status minecraft-server and journalctl -u minecraft-server"
    exit 1
  fi
  msg_ok "Started Service"

  msg_info "Waiting for Minecraft Server TCP probe"
  if ! minecraft_server_wait_for_port; then
    msg_error "${APP} did not pass the TCP port probe within ${MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS} seconds on $(minecraft_server_config_host) port $(minecraft_server_config_port). Check: journalctl -u minecraft-server"
    exit 1
  fi
  msg_ok "TCP port probe passed"
else
  msg_info "Minecraft EULA not accepted yet: ${MINECRAFT_SERVER_EULA_FILE} has eula=false. The unit is installed and enabled but NOT started. Read https://aka.ms/MinecraftEULA, edit eula.txt and set eula=true yourself, then run: systemctl start minecraft-server. Presetting MINECRAFT_SERVER_ACCEPT_EULA=true (or var_minecraft_server_accept_eula=true) seeds eula=true on a fresh install."
fi

if [[ "$MINECRAFT_SERVER_HOST" == "127."* || "$MINECRAFT_SERVER_HOST" == "localhost" ]]; then
  msg_info "Note: the service binds loopback ${MINECRAFT_SERVER_HOST} port ${MINECRAFT_SERVER_PORT} (upstream default is all interfaces on 25565). For LAN or internet play edit server-ip/server-port in ${MINECRAFT_SERVER_CONFIG_FILE}, open the port deliberately on your host firewall, and remember the vanilla Java Edition protocol has no TLS listener: expose only to trusted networks or use a VPN or a TCP proxy you control."
else
  msg_info "Warning: the service binds ${MINECRAFT_SERVER_HOST} port ${MINECRAFT_SERVER_PORT} (plain TCP, no TLS listener). Do not expose it raw to the internet; restrict it with a host firewall or a trusted network, and never set online-mode=false on an untrusted network."
fi
msg_info "Note: config, EULA, world data and logs live under ${MINECRAFT_SERVER_VAR_DIR} (mode 0700; MINECRAFT_SERVER_VAR in ${MINECRAFT_SERVER_ENV_FILE}). Back up the whole directory. The generated RCON password lives only in ${MINECRAFT_SERVER_CONFIG_FILE} (mode 0600) and is never printed; RCON/query remain disabled in the sample -- enable RCON deliberately and restrict rcon.port if you need it. online-mode=true uses Mojang account authentication. License: Minecraft: Java Edition server is proprietary Mojang software under the Minecraft EULA, not open source; Java 25 is provisioned via setup_java."
msg_info "Note: updates via /usr/bin/update fetch the latest official server.jar from Mojang's piston-meta manifest, verify its SHA-1, back up the existing jar, re-probe the TCP port, and roll back on failure."

motd_ssh
customize
cleanup_lxc
