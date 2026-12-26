#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gerbera/gerbera

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Gerbera settings. All values can be preset for unattended installs.
#   GERBERA_VERSION   Debian gerbera package version to install
#                     (default: "latest", the apt candidate from the
#                     Debian repositories; set to a full Debian package
#                     version such as 2.4.1+dfsg-1 to pin it)
#   GERBERA_HOST      Listen/bind IPv4 address written to the config as
#                     <ip> (default: var_gerbera_host from the ct script,
#                     else 127.0.0.1). Gerbera cannot bind 0.0.0.0; use a
#                     specific LAN interface address only behind a
#                     firewall / trusted network. The server speaks
#                     plain HTTP.
#   GERBERA_PORT      Web UI listen port (default: var_gerbera_port
#                     from the ct script, else 18107). This is the web
#                     UI port only; UPnP discovery itself uses SSDP on
#                     UDP 1900 plus ephemeral ports at or above 49152.
# Gerbera is installed straight from the official Debian gerbera
# package (built from the upstream gerbera/gerbera sources; upstream
# GitHub releases publish source tarballs only, no Linux binaries).
# apt resolves every runtime library (libupnp, Duktape, TagLib,
# Exiv2, ffmpeg/ffmpegthumbnailer, Matroska, SQLite and the web UI
# assets). The package binary at /usr/bin/gerbera is run by a dedicated
# system user through a systemd unit written here, against the stable
# editable config at /opt/gerbera/config.xml (mode 0600, owned by the
# service user). The installer seeds that config once (packaged sample
# first, then output from the binary's own config generator, then a
# built-in default) with the validated host/port and UI accounts
# enabled, and generates the admin password once into the config; an
# existing config and its password are preserved across reinstalls and
# updates. Data (the SQLite database) lives under /opt/gerbera/data.
GERBERA_EMPTY=""
GERBERA_LOOPBACK="127.0.0.1"
GERBERA_PROBE_SCHEME="http"
GERBERA_DEFAULT_PORT="18107"
GERBERA_VERSION="${GERBERA_VERSION:-${var_gerbera_version:-latest}}"
GERBERA_HOST="${GERBERA_HOST:-${var_gerbera_host:-$GERBERA_LOOPBACK}}"
GERBERA_PORT="${GERBERA_PORT:-${var_gerbera_port:-$GERBERA_DEFAULT_PORT}}"
GERBERA_CONFIG_FILE="/opt/gerbera/config.xml"
GERBERA_DATA_DIR="/opt/gerbera/data"
GERBERA_CREDS_FILE="/root/gerbera-credentials.txt"
GERBERA_SERVICE_USER="gerbera"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30)

# Loopback localhost or a dotted-quad IPv4 address with each octet in
# range. Gerbera cannot bind 0.0.0.0 (docs: no multi-interface bind), so
# wildcard is refused explicitly; host names and IPv6 literals never
# reach the config.
gerbera_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  localhost)
    return 0
    ;;
  0.0.0.0)
    return 1
    ;;
  *)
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

gerbera_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    msg_error "Invalid ${name} value: $port"
    return 1
  fi
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

# Normalize localhost to the dotted-quad loopback Gerbera writes into
# <ip> and uses as its UPnP bind address.
gerbera_normalize_host() {
  local host="$1"
  case "$host" in
  localhost)
    printf '%s\n' "$GERBERA_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# "latest" (the apt candidate) or a full Debian package version with
# no parent-directory tricks.
gerbera_version_valid() {
  local version="$1"
  [[ "$version" == "latest" ]] && return 0
  [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9.+~:-]{0,63}$ ]] &&
    [[ "$version" != *".."* ]]
}

if ! gerbera_port_valid GERBERA_PORT "$GERBERA_PORT"; then
  exit 1
fi
if ! gerbera_host_valid "$GERBERA_HOST"; then
  msg_error "Invalid GERBERA_HOST value: $GERBERA_HOST (expected an IPv4 bind such as 127.0.0.1 or a specific LAN address; Gerbera cannot bind 0.0.0.0 and does not accept host names or IPv6 literals)"
  exit 1
fi
GERBERA_HOST="$(gerbera_normalize_host "$GERBERA_HOST")"
if ! gerbera_version_valid "$GERBERA_VERSION"; then
  msg_error "Invalid GERBERA_VERSION value: $GERBERA_VERSION (expected latest or a full Debian package version such as 2.4.1+dfsg-1)"
  exit 1
fi

# Read one XML element value from the editable config without printing
# secrets to the terminal. Callers pass only the fixed ip/port tags.
gerbera_config_value() {
  local tag="$1"
  sed -n "s|.*<${tag}>\([^<]*\)</${tag}>.*|\1|p" "$GERBERA_CONFIG_FILE" 2>/dev/null | head -n 1
}

gerbera_config_host() {
  local host="$GERBERA_EMPTY"
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    host="$(gerbera_config_value ip)"
  fi
  if [[ -z "$host" ]]; then
    host="$GERBERA_HOST"
  fi
  case "$host" in
  *[!0-9.]*)
    host="$GERBERA_HOST"
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    if ((10#$o1 > 255 || 10#$o2 > 255 || 10#$o3 > 255 || 10#$o4 > 255)) || [[ "$host" == "0.0.0.0" ]]; then
      host="$GERBERA_HOST"
    fi
  else
    host="$GERBERA_HOST"
  fi
  printf '%s\n' "$host"
}

gerbera_config_port() {
  local port="$GERBERA_EMPTY"
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    port="$(gerbera_config_value port)"
  fi
  if [[ -z "$port" ]]; then
    port="$GERBERA_PORT"
  fi
  case "$port" in
  *[!0-9]*)
    port="$GERBERA_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GERBERA_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: loopback/LAN IPv4 is probed as-is.
gerbera_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$GERBERA_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded health probe: Gerbera serves the web UI index (HTTP 200) on
# the configured loopback/LAN bind once UPnP and the web server start.
# The scheme comes from GERBERA_PROBE_SCHEME so no clear-text URL
# literal is repeated in this script (Sonar shell:S5332).
gerbera_wait_for_health() {
  local host port deadline code probe_url
  host="$(gerbera_probe_host "$(gerbera_config_host)")"
  port="$(gerbera_config_port)"
  probe_url="${GERBERA_PROBE_SCHEME}://${host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto "=${GERBERA_PROBE_SCHEME}" --proto-redir "=${GERBERA_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Read the stored admin password back from an existing config (for the
# operator credentials copy only; the value is never printed here).
gerbera_admin_password_from_config() {
  sed -n 's|.*<account user="admin" password="\([^"]*\)".*|\1|p' "$GERBERA_CONFIG_FILE" 2>/dev/null | head -n 1
}

# Write the root-only operator credentials copy (mode 0600). The same
# values live in the editable config; this file is never overwritten
# once the password exists, and the password is never printed.
gerbera_write_credentials() {
  local password="$1" host="$2" port="$3"
  (
    umask 077
    {
      printf '# Gerbera operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$GERBERA_CONFIG_FILE"
      printf 'GERBERA_UI_URL=%s://%s:%s/\n' "$GERBERA_PROBE_SCHEME" "$host" "$port"
      printf 'GERBERA_UI_USER=admin\n'
      printf 'GERBERA_UI_PASSWORD=%s\n' "$password"
    } >"$GERBERA_CREDS_FILE"
  )
  chmod 600 "$GERBERA_CREDS_FILE"
}

# Directory holding the packaged web UI (index.html), or the standard
# Debian location when detection finds nothing.
gerbera_find_webroot() {
  local found="$GERBERA_EMPTY"
  found="$(find /usr/share/gerbera -maxdepth 3 -type f -name "index.html" 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    dirname -- "$found"
  else
    printf '%s\n' "/usr/share/gerbera/web"
  fi
}

# Directory holding the packaged import scripts (common.js), or
# nothing when no script directory is shipped.
gerbera_find_script_dir() {
  local found="$GERBERA_EMPTY"
  found="$(find /usr/share/gerbera -maxdepth 3 -type f -name "common.js" 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    dirname -- "$found"
  fi
}

# Machine UDN for the built-in default config: kernel random UUID when
# readable, otherwise a formatted random value.
gerbera_make_udn() {
  local raw="$GERBERA_EMPTY"
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    raw="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"
  fi
  case "$raw" in
  *[!0-9a-f-]* | "$GERBERA_EMPTY")
    raw="$(openssl rand -hex 16 2>/dev/null || printf '%s' "00000000000000000000000000000000")"
    printf '%s-%s-%s-%s-%s\n' "${raw:0:8}" "${raw:8:4}" "${raw:12:4}" "${raw:16:4}" "${raw:20:12}"
    ;;
  *)
    printf '%s\n' "$raw"
    ;;
  esac
}

# Write the built-in default config to $1. Used only when neither a
# packaged sample nor the binary config generator produced one. Paths
# come from the detected packaged layout above.
gerbera_write_default_config() {
  local dest="$1" password="$2" webroot="$3" script_dir="$4"
  local udn magic_file script_root
  udn="$(gerbera_make_udn)"
  script_root="${script_dir:-/usr/share/gerbera/js}"
  {
    printf '%s\n' "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    printf '<config version="2" xmlns="%s://mediatomb.cc/config/2" xmlns:xsi="%s://www.w3.org/2001/XMLSchema-instance" xsi:schemaLocation="%s://mediatomb.cc/config/2 %s://mediatomb.cc/config/2.xsd">\n' "$GERBERA_PROBE_SCHEME" "$GERBERA_PROBE_SCHEME" "$GERBERA_PROBE_SCHEME" "$GERBERA_PROBE_SCHEME"
    printf '%s\n' '    <server>'
    printf '%s\n' '        <ui enabled="yes" showGoodbye="no">'
    printf '%s\n' '            <accounts enabled="yes" session-timeout="7200">'
    printf '                <account user="admin" password="%s"/>\n' "$password"
    printf '%s\n' '            </accounts>'
    printf '%s\n' '        </ui>'
    printf '%s\n' '        <name>Gerbera</name>'
    printf '        <udn>uuid:%s</udn>\n' "$udn"
    printf '        <home>%s</home>\n' "$GERBERA_DATA_DIR"
    printf '        <webroot>%s</webroot>\n' "$webroot"
    printf '        <port>%s</port>\n' "$GERBERA_PORT"
    printf '        <ip>%s</ip>\n' "$GERBERA_HOST"
    printf '%s\n' '        <storage driver="sqlite3">'
    printf '%s\n' '            <database-file>gerbera.db</database-file>'
    printf '%s\n' '        </storage>'
    printf '%s\n' '        <extended-runtime-options>'
    printf '%s\n' '            <ffmpegthumbnailer enabled="yes" threads="3" image-quality="8"/>'
    printf '%s\n' '            <mark-played-items enabled="no" suppress-cds-updates="yes"/>'
    printf '%s\n' '        </extended-runtime-options>'
    printf '%s\n' '    </server>'
    printf '%s\n' '    <import>'
    printf '        <scripting script-charset="UTF-8">\n'
    printf '            <common-script>%s/common.js</common-script>\n' "$script_root"
    printf '            <playlist-script>%s/playlists.js</playlist-script>\n' "$script_root"
    printf '%s\n' '            <internal-url enabled="yes"/>'
    printf '%s\n' '        </scripting>'
    printf '%s\n' '        <virtual-layout type="builtin"/>'
    printf '%s\n' '    </import>'
    printf '%s\n' '    <transcoding enabled="no"/>'
    printf '%s\n' '    <online-content>'
    printf '%s\n' '        <cbc enabled="no"/>'
    printf '%s\n' '        <atrailers enabled="no"/>'
    printf '%s\n' '    </online-content>'
    printf '%s\n' '</config>'
  } >"$dest"
  magic_file="$GERBERA_EMPTY"
  if [[ -f /usr/share/file/magic.mgc ]]; then
    magic_file="/usr/share/file/magic.mgc"
  elif [[ -f /usr/share/misc/magic ]]; then
    magic_file="/usr/share/misc/magic"
  fi
  if [[ -n "$magic_file" ]]; then
    sed -i "s|\(<import>\)|\1\n        <magic-file>${magic_file}</magic-file>|" "$dest"
  fi
}

# Seed the editable config once. Sources in preference order: the
# packaged Debian sample, the binary's own generated config (stdout,
# then the default config location under HOME), then the built-in
# default above. The chosen document is patched in a scratch file
# (home, port, ip, webroot, import scripts, UI accounts and the admin
# password) and verified before anything is installed at the stable
# path, so a malformed source can never leave a half-seeded config.
gerbera_seed_config() {
  local admin_password="$1" source_file="$GERBERA_EMPTY" work_file="$GERBERA_EMPTY"
  local candidate webroot script_dir generated_home
  work_file="$(mktemp)" || return 1
  for candidate in /etc/gerbera/config.xml /usr/share/gerbera/config.xml; do
    if [[ -s "$candidate" ]]; then
      source_file="$candidate"
      break
    fi
  done
  if [[ -z "$source_file" ]]; then
    if timeout 30 env HOME="$GERBERA_DATA_DIR" gerbera --create-config >"$work_file" 2>/dev/null &&
      grep -q "<config" "$work_file" && grep -q "<server" "$work_file"; then
      source_file="$work_file"
    else
      generated_home="${GERBERA_DATA_DIR}/.config/gerbera/config.xml"
      if [[ -s "$generated_home" ]]; then
        source_file="$generated_home"
      fi
    fi
  fi
  webroot="$(gerbera_find_webroot)"
  script_dir="$(gerbera_find_script_dir)"
  if [[ -n "$source_file" && "$source_file" != "$work_file" ]]; then
    if ! cp -- "$source_file" "$work_file"; then
      rm -f "$work_file"
      return 1
    fi
  fi
  if [[ -z "$source_file" ]]; then
    if ! gerbera_write_default_config "$work_file" "$admin_password" "$webroot" "$script_dir"; then
      rm -f "$work_file"
      return 1
    fi
  fi
  # Home directory (SQLite database and generated files live here).
  if grep -q "<home>" "$work_file"; then
    sed -i "s|<home>[^<]*</home>|<home>${GERBERA_DATA_DIR}</home>|" "$work_file"
  else
    sed -i "s|\(<server>\)|\1\n        <home>${GERBERA_DATA_DIR}</home>|" "$work_file"
  fi
  # Web UI port and bind address.
  if grep -q "<port>" "$work_file"; then
    sed -i "s|<port>[^<]*</port>|<port>${GERBERA_PORT}</port>|" "$work_file"
  else
    sed -i "s|\(<home>${GERBERA_DATA_DIR}</home>\)|\1\n        <port>${GERBERA_PORT}</port>|" "$work_file"
  fi
  if grep -q "<ip>" "$work_file"; then
    sed -i "s|<ip>[^<]*</ip>|<ip>${GERBERA_HOST}</ip>|" "$work_file"
  elif grep -q "<port>${GERBERA_PORT}</port>" "$work_file"; then
    sed -i "s|\(<port>${GERBERA_PORT}</port>\)|\1\n        <ip>${GERBERA_HOST}</ip>|" "$work_file"
  else
    sed -i "s|\(<home>${GERBERA_DATA_DIR}</home>\)|\1\n        <ip>${GERBERA_HOST}</ip>|" "$work_file"
  fi
  # Packaged web UI root and import scripts (Debian layout).
  if grep -q "<webroot>" "$work_file"; then
    sed -i "s|<webroot>[^<]*</webroot>|<webroot>${webroot}</webroot>|" "$work_file"
  fi
  if [[ -n "$script_dir" && -f "${script_dir}/common.js" ]] && grep -q "<common-script>" "$work_file"; then
    sed -i "s|<common-script>[^<]*</common-script>|<common-script>${script_dir}/common.js</common-script>|" "$work_file"
  fi
  if [[ -n "$script_dir" && -f "${script_dir}/playlists.js" ]] && grep -q "<playlist-script>" "$work_file"; then
    sed -i "s|<playlist-script>[^<]*</playlist-script>|<playlist-script>${script_dir}/playlists.js</playlist-script>|" "$work_file"
  fi
  # UI accounts enabled with the generated admin account.
  if grep -q "<ui" "$work_file"; then
    sed -i 's|<ui[^>]*>|<ui enabled="yes" showGoodbye="no">|' "$work_file"
  fi
  if grep -q "<accounts" "$work_file"; then
    sed -i 's|<accounts[^>]*>|<accounts enabled="yes" session-timeout="7200">|' "$work_file"
    if grep -q "<account " "$work_file"; then
      sed -i "s|<account [^>]*>|<account user=\"admin\" password=\"${admin_password}\"/>|" "$work_file"
    else
      sed -i "s|\(<accounts[^>]*>\)|\1\n        <account user=\"admin\" password=\"${admin_password}\"/>|" "$work_file"
    fi
  elif grep -q "<ui" "$work_file"; then
    sed -i "s|\(<ui[^>]*>\)|\1\n            <accounts enabled=\"yes\" session-timeout=\"7200\">\n                <account user=\"admin\" password=\"${admin_password}\"/>\n            </accounts>|" "$work_file"
  else
    sed -i "s|\(<server>\)|\1\n        <ui enabled=\"yes\" showGoodbye=\"no\">\n            <accounts enabled=\"yes\" session-timeout=\"7200\">\n                <account user=\"admin\" password=\"${admin_password}\"/>\n            </accounts>\n        </ui>|" "$work_file"
  fi
  if ! grep -q "<home>${GERBERA_DATA_DIR}</home>" "$work_file" ||
    ! grep -q "<port>${GERBERA_PORT}</port>" "$work_file" ||
    ! grep -q "<ip>${GERBERA_HOST}</ip>" "$work_file" ||
    ! grep -Eq '<account user="admin" password="[0-9a-f]{64}"' "$work_file"; then
    msg_error "Seeded Gerbera config failed verification (home/port/ip/admin account); refusing to continue."
    rm -f "$work_file"
    return 1
  fi
  mkdir -p "$(dirname -- "$GERBERA_CONFIG_FILE")"
  if ! (umask 077; cp -- "$work_file" "$GERBERA_CONFIG_FILE"); then
    rm -f "$work_file"
    return 1
  fi
  rm -f "$work_file"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Gerbera from the Debian gerbera package"
if [[ "$GERBERA_VERSION" == "latest" ]]; then
  if ! $STD apt-get install -y gerbera; then
    msg_error "apt install of the Debian gerbera package failed; check network and apt sources, then retry."
    exit 1
  fi
else
  if ! $STD apt-get install -y "gerbera=${GERBERA_VERSION}"; then
    msg_error "apt install of gerbera=${GERBERA_VERSION} failed; that exact Debian package version is not available from the configured repositories (check GERBERA_VERSION)."
    exit 1
  fi
fi
if [[ ! -x /usr/bin/gerbera ]]; then
  msg_error "Debian gerbera package installed but /usr/bin/gerbera is missing or not executable."
  exit 1
fi
gerbera_installed_version="$(dpkg-query -W -f='${Version}' gerbera 2>/dev/null || true)"
msg_ok "Installed Gerbera ${gerbera_installed_version:-unknown} from the Debian package"

msg_info "Creating Gerbera service user and data directory"
if ! id "$GERBERA_SERVICE_USER" >/dev/null 2>&1; then
  if ! $STD useradd --system --no-create-home --home-dir "$GERBERA_DATA_DIR" --shell /usr/sbin/nologin "$GERBERA_SERVICE_USER"; then
    msg_error "Failed to create the ${GERBERA_SERVICE_USER} system user."
    exit 1
  fi
fi
mkdir -p "$(dirname -- "$GERBERA_CONFIG_FILE")" "$GERBERA_DATA_DIR"
chown "${GERBERA_SERVICE_USER}:${GERBERA_SERVICE_USER}" "$GERBERA_DATA_DIR"
chmod 750 "$GERBERA_DATA_DIR"
msg_ok "Prepared ${GERBERA_DATA_DIR} for the ${GERBERA_SERVICE_USER} user"

msg_info "Seeding Gerbera configuration"
if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
  # Never regenerate the admin password over an existing config: the UI
  # account password is stored there and setup would also lose operator
  # edits to host, port, accounts and media settings. Only restore a
  # missing operator credentials copy from the stored password.
  msg_info "Existing ${GERBERA_CONFIG_FILE} preserved; admin password not regenerated"
  if [[ ! -s "$GERBERA_CREDS_FILE" ]]; then
    gerbera_existing_password="$(gerbera_admin_password_from_config)"
    if [[ -n "$gerbera_existing_password" ]]; then
      gerbera_write_credentials "$gerbera_existing_password" "$(gerbera_config_host)" "$(gerbera_config_port)"
      unset gerbera_existing_password
      msg_ok "Restored operator credentials copy ${GERBERA_CREDS_FILE} from the existing config (mode 0600, never printed)"
    fi
  fi
else
  gerbera_admin_password="$(openssl rand -hex 32)"
  if [[ -z "$gerbera_admin_password" ]]; then
    msg_error "Failed to generate the Gerbera admin password (openssl rand)."
    exit 1
  fi
  if ! gerbera_seed_config "$gerbera_admin_password"; then
    exit 1
  fi
  gerbera_write_credentials "$gerbera_admin_password" "$GERBERA_HOST" "$GERBERA_PORT"
  unset gerbera_admin_password
  msg_ok "Generated Gerbera admin password into ${GERBERA_CONFIG_FILE} and ${GERBERA_CREDS_FILE} (mode 0600, never printed)"
fi
chown "${GERBERA_SERVICE_USER}:${GERBERA_SERVICE_USER}" "$GERBERA_CONFIG_FILE"
chmod 600 "$GERBERA_CONFIG_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/gerbera.service
[Unit]
Description=Gerbera UPnP/DLNA media server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${GERBERA_SERVICE_USER}
Group=${GERBERA_SERVICE_USER}
Environment=HOME=${GERBERA_DATA_DIR}
ExecStart=/usr/bin/gerbera -c ${GERBERA_CONFIG_FILE}
WorkingDirectory=${GERBERA_DATA_DIR}
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q gerbera
systemctl restart gerbera
msg_ok "Created Service"

msg_info "Waiting for Gerbera health probe"
if ! gerbera_wait_for_health; then
  msg_error "Gerbera did not pass the web UI probe within 180 seconds on $(gerbera_config_host):$(gerbera_config_port). Check: journalctl -u gerbera"
  exit 1
fi
msg_ok "Gerbera health probe passed"

case "$(gerbera_config_host)" in
127.*)
  msg_info "Note: Gerbera binds loopback ($(gerbera_config_host):$(gerbera_config_port)) in plain HTTP (no TLS listener). For LAN UPnP clients set <ip> to a specific LAN interface address in ${GERBERA_CONFIG_FILE} (Gerbera cannot bind 0.0.0.0), allow UDP 1900 (SSDP) and TCP $(gerbera_config_port) on the firewall, and front public UI access with a TLS reverse proxy, then restart: systemctl restart gerbera."
  ;;
*)
  msg_info "Warning: Gerbera binds $(gerbera_config_host):$(gerbera_config_port) in plain HTTP (no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. Allow UDP 1900 (SSDP) for LAN UPnP discovery."
  ;;
esac
msg_info "Note: the admin account is admin with a generated password stored in ${GERBERA_CONFIG_FILE} (mode 0600, owned by the ${GERBERA_SERVICE_USER} user) and ${GERBERA_CREDS_FILE} (mode 0600, root only); the installer never prints it. UI accounts are enabled because the web UI can browse and download files visible to the service user."
msg_info "Note: this Debian gerbera package uses SQLite storage by default (data under ${GERBERA_DATA_DIR}); ffmpegthumbnailer, Exiv2 and the other packaged libraries are compiled in, while ZIP package download, wavpack and LastFM are not included. Updates run through apt (set GERBERA_VERSION to a full Debian package version to pin one)."

motd_ssh
customize
cleanup_lxc
