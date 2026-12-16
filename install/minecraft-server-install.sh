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
#   MINECRAFT_SERVER_VERSION       Tap package version (default: 26.4,
#                                  the version pinned by the
#                                  homebrew-tap formula and
#                                  pkg/packages.json). Keep the pin in
#                                  step with the tap; see the update
#                                  note about the releases-shaped
#                                  manifest below.
#   MINECRAFT_SERVER_HOST          Listen address written to
#                                  server.properties as server-ip
#                                  (default: var_minecraft_server_host
#                                  from the ct script, else 127.0.0.1,
#                                  the tap formula service bind).
#                                  Upstream's default is empty/all
#                                  interfaces. Loopback is plain TCP;
#                                  set 0.0.0.0 or a LAN address only
#                                  on a trusted network / behind your
#                                  own firewall, VPN or TCP proxy.
#   MINECRAFT_SERVER_PORT          Listen port written to
#                                  server.properties as server-port
#                                  (default: var_minecraft_server_port
#                                  from the ct script, else 18138, the
#                                  tap registry port; upstream default
#                                  is 25565).
#   MINECRAFT_SERVER_ACCEPT_EULA   Set to "true" ONLY if you have read
#                                  and accept the Minecraft EULA
#                                  (https://aka.ms/MinecraftEULA).
#                                  Default: var_minecraft_server_accept_eula
#                                  from the ct script, else false. The
#                                  installer never accepts the EULA for
#                                  you; with false it installs/enables
#                                  the unit but does not start it until
#                                  you edit eula.txt and set eula=true.
#   TAP_ARCH                       Tap package arch (default:
#                                  linux-x86_64, the only arch the
#                                  standalone pipeline publishes for
#                                  this package).
#   TAP_RELEASE_BASE               Tap release base override (default:
#                                  the per-package minecraft-server-latest
#                                  rolling release).
# The tap package is the pinned official Mojang server.jar plus a
# self-locating launcher (text keg, no ELF, no JRE bundled). Java 25
# (upstream 26.4 java-runtime-epsilon requires Java 25) is provisioned
# in this container via the core setup_java helper (Temurin from the
# Adoptium repo) and verified before the service is enabled. No secret
# is required by vanilla Minecraft (online-mode=true uses Mojang account
# authentication); the installer generates a strong RCON password once
# into the mode-0600 server.properties for later optional RCON use, while
# keeping enable-rcon=false and enable-query=false as the tap sample
# does. Config, EULA, world data and env live outside the versioned tap
# keg and are preserved across updates (existing files are never
# overwritten and the RCON password is never regenerated).
MINECRAFT_SERVER_VERSION="${MINECRAFT_SERVER_VERSION:-26.4}"
MINECRAFT_SERVER_HOST="${MINECRAFT_SERVER_HOST:-${var_minecraft_server_host:-127.0.0.1}}"
MINECRAFT_SERVER_PORT="${MINECRAFT_SERVER_PORT:-${var_minecraft_server_port:-18138}}"
MINECRAFT_SERVER_ACCEPT_EULA="${MINECRAFT_SERVER_ACCEPT_EULA:-${var_minecraft_server_accept_eula:-false}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
MINECRAFT_SERVER_ROOT="/opt/minecraft-server"
MINECRAFT_SERVER_VAR_DIR="/opt/minecraft-server/var/minecraft-server"
MINECRAFT_SERVER_CONFIG_FILE="/opt/minecraft-server/var/minecraft-server/server.properties"
MINECRAFT_SERVER_EULA_FILE="/opt/minecraft-server/var/minecraft-server/eula.txt"
MINECRAFT_SERVER_ENV_FILE="/opt/minecraft-server/minecraft-server.env"
MINECRAFT_SERVER_SAMPLE_CONFIG="/opt/minecraft-server/current/share/minecraft-server/server.properties"
MINECRAFT_SERVER_DEFAULT_PORT="18138"
MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS="120"
MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT="3"
MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR="25"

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
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1".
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

# Seed the editable server.properties once from the keg sample, patching
# the validated bind host/port and generating one strong rcon.password
# (RCON and query stay disabled in the sample). Existing configs are
# preserved (mode 0600 enforced) and never get a regenerated password.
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
  rcon_password=""
  return 0
}

# Seed eula.txt once: eula=true only when the operator explicitly preset
# MINECRAFT_SERVER_ACCEPT_EULA=true, otherwise eula=false. Existing
# eula.txt is always preserved (operator's own acceptance/edit).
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

# Stable runtime environment file outside the versioned keg (mode 0600;
# preserved on updates). It pins MINECRAFT_SERVER_VAR so world/config
# state never lives inside the swapped tap version directory and sets
# the default JVM heap.
minecraft_server_seed_env() {
  if [[ -s "$MINECRAFT_SERVER_ENV_FILE" ]]; then
    chmod 600 "$MINECRAFT_SERVER_ENV_FILE"
    return 0
  fi
  (
    umask 077
    {
      printf '# Minecraft Server runtime environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# MINECRAFT_SERVER_VAR pins config/EULA/world state outside the versioned tap keg.\n'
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
  msg_error "Invalid MINECRAFT_SERVER_VERSION value: $MINECRAFT_SERVER_VERSION (expected an exact version such as 26.4)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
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

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (minecraft-server-latest / minecraft-server-<version>, both
# with --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# minecraft-server standalone artifact is published this fails closed
# and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/minecraft-server-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Minecraft Server from the homebrew-tap standalone release"
# Exact version pin deliberately: the per-package release manifest is
# releases-shaped ({"releases":{...}}), so "latest" resolution in
# tap_pkg_install fails closed; keep the pin in step with homebrew-tap
# pkg/packages.json and the ct updater.
if ! tap_pkg_install minecraft-server "$MINECRAFT_SERVER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of minecraft-server failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=minecraft-server); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/minecraft-server/current/bin/minecraft-server ]]; then
  msg_error "Tap package activated but /opt/minecraft-server/current/bin/minecraft-server is missing or not executable."
  exit 1
fi
ln -sf /opt/minecraft-server/current/bin/minecraft-server /usr/local/bin/minecraft-server
msg_ok "Installed Minecraft Server from the tap ($(minecraft-server --version 2>/dev/null || printf 'version probe failed'))"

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
  msg_info "Minecraft EULA not accepted yet: ${MINECRAFT_SERVER_EULA_FILE} has eula=false. The unit is installed and enabled but NOT started. Read https://aka.ms/MinecraftEULA, edit eula.txt and set eula=true yourself, then run: systemctl start minecraft-server"
fi

if [[ "$MINECRAFT_SERVER_HOST" == "127."* || "$MINECRAFT_SERVER_HOST" == "localhost" ]]; then
  msg_info "Note: the service binds loopback ${MINECRAFT_SERVER_HOST} port ${MINECRAFT_SERVER_PORT} (upstream default is all interfaces on 25565). For LAN or internet play edit server-ip/server-port in ${MINECRAFT_SERVER_CONFIG_FILE}, open the port deliberately on your host firewall, and remember the vanilla Java Edition protocol has no TLS listener: expose only to trusted networks or use a VPN or a TCP proxy you control."
else
  msg_info "Warning: the service binds ${MINECRAFT_SERVER_HOST} port ${MINECRAFT_SERVER_PORT} (plain TCP, no TLS listener). Do not expose it raw to the internet; restrict it with a host firewall or a trusted network, and never set online-mode=false on an untrusted network."
fi
msg_info "Note: config, EULA, world data and logs live under ${MINECRAFT_SERVER_VAR_DIR} (mode 0700; MINECRAFT_SERVER_VAR in ${MINECRAFT_SERVER_ENV_FILE}). Back up the whole directory. The generated RCON password lives only in ${MINECRAFT_SERVER_CONFIG_FILE} (mode 0600) and is never printed; RCON/query remain disabled in the sample -- enable RCON deliberately and restrict rcon.port if you need it. online-mode=true uses Mojang account authentication. License: Minecraft: Java Edition server is proprietary Mojang software under the Minecraft EULA, not open source; Java 25 is provisioned via setup_java."
msg_info "Note: updates via /usr/bin/update run tap_pkg_update minecraft-server ${MINECRAFT_SERVER_VERSION:-26.4} from the minecraft-server-latest release (exact pin because the per-package manifest is releases-shaped), re-probe the TCP port, and roll back on failure. Until the standalone artifact is published, install and update fail closed with no version activated."

motd_ssh
customize
cleanup_lxc
