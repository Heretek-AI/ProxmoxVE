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
#   GERBERA_VERSION   Tap package version (default: 3.3.0, the
#                     version pinned by homebrew-tap pkg/packages.json
#                     and its formula; "latest" is rejected because the
#                     per-package release ships a releases-shaped manifest
#                     and the updater pins exact versions)
#   GERBERA_HOST      Listen/bind IPv4 address written to the config as
#                     <ip> (default: var_gerbera_host from the ct script,
#                     else 127.0.0.1, the tap formula service bind).
#                     Gerbera cannot bind 0.0.0.0; use a specific LAN
#                     interface address only behind a firewall / trusted
#                     network. The server speaks plain HTTP.
#   GERBERA_PORT      Listen port (default: var_gerbera_port from the ct
#                     script, else 18107, the tap registry port; upstream
#                     docs mention >=49152 but libupnp 22.4.1 accepts 18107
#                     and the pinned build was verified on it)
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the only
#                     arch the standalone pipeline publishes for this
#                     package)
#   TAP_RELEASE_BASE  Tap release base override (default: the per-package
#                     gerbera-latest rolling release)
# The tap package is a self-locating launcher plus the Gerbera 3.3.0 ELF
# and bundled shared-library closure (libupnp/ixml, spdlog, fmt, jsoncpp,
# pugixml, duktape, taglib, libmagic, libexif, libebml, libmatroska, ICU
# 79). State uses SQLite only (compiled without MySQL/PostgreSQL, EXIV2,
# ffmpeg/avcodec, wavpack, ZIP download, LastFM, libsystemd). The installer
# seeds the editable config once from the package sample with the
# validated host/port, enables UI accounts, and generates the admin
# password once into the mode-0600 config; an existing config and its
# password are preserved across reinstalls and updates. Data lives under
# /opt/gerbera/data outside the versioned keg.
GERBERA_VERSION="${GERBERA_VERSION:-3.3.0}"
GERBERA_HOST="${GERBERA_HOST:-${var_gerbera_host:-127.0.0.1}}"
GERBERA_PORT="${GERBERA_PORT:-${var_gerbera_port:-18107}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
GERBERA_CONFIG_FILE="/opt/gerbera/config.xml"
GERBERA_ENV_FILE="/opt/gerbera/gerbera.env"
GERBERA_DATA_DIR="/opt/gerbera/data"
GERBERA_CREDS_FILE="/root/gerbera-credentials.txt"
GERBERA_SAMPLE_CONFIG="/opt/gerbera/current/share/gerbera/config.xml"
GERBERA_PACKAGE_VERSION="3.3.0"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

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

gerbera_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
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
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

if ! gerbera_port_valid GERBERA_PORT "$GERBERA_PORT"; then
  exit 1
fi
if ! gerbera_host_valid "$GERBERA_HOST"; then
  msg_error "Invalid GERBERA_HOST value: $GERBERA_HOST (expected an IPv4 bind such as 127.0.0.1 or a specific LAN address; Gerbera cannot bind 0.0.0.0 and does not accept host names or IPv6 literals)"
  exit 1
fi
GERBERA_HOST="$(gerbera_normalize_host "$GERBERA_HOST")"
if [[ "$GERBERA_VERSION" == "latest" || ! "$GERBERA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GERBERA_VERSION" == *".."* ]]; then
  msg_error "Invalid GERBERA_VERSION value: $GERBERA_VERSION (expected an exact version such as 3.3.0)"
  exit 1
fi

# Read one XML element value from the editable config without printing
# secrets to the terminal. Callers pass only the fixed ip/port tags.
gerbera_config_value() {
  local tag="$1"
  sed -n "s|.*<${tag}>\([^<]*\)</${tag}>.*|\1|p" "$GERBERA_CONFIG_FILE" 2>/dev/null | head -n 1
}

gerbera_config_host() {
  local host=""
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    host="$(gerbera_config_value ip)"
  fi
  case "$host" in
  '' | *[!0-9.]*)
    host="$GERBERA_HOST"
    ;;
  *)
    # All-digits-and-dots passes through; invalid/out-of-range values
    # fall back below.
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
  local port=""
  if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
    port="$(gerbera_config_value port)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$GERBERA_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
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
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded health probe: Gerbera serves the web UI index (HTTP 200) on
# the configured loopback/LAN bind once UPnP and the web server start.
gerbera_wait_for_health() {
  local host port deadline code probe_url
  host="$(gerbera_probe_host "$(gerbera_config_host)")"
  port="$(gerbera_config_port)"
  probe_url="http://${host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the editable config once from the packaged sample. The standalone
# sample carries package-relative tokens and the admin password generate
# marker; replace them with stable LXC paths, the validated bind and the
# generated password, and patch the editable home/port/ip elements.
gerbera_seed_config() {
  local admin_password="$1" config_dir
  config_dir="$(dirname -- "$GERBERA_CONFIG_FILE")"
  mkdir -p "$config_dir" "$GERBERA_DATA_DIR"
  chmod 700 "$config_dir" "$GERBERA_DATA_DIR"
  if [[ ! -s "$GERBERA_SAMPLE_CONFIG" ]]; then
    msg_error "Packaged Gerbera config sample missing at ${GERBERA_SAMPLE_CONFIG}; the tap package did not stage it."
    return 1
  fi
  (
    umask 077
    cp -- "$GERBERA_SAMPLE_CONFIG" "$GERBERA_CONFIG_FILE"
    sed -i \
      -e "s|__GERBERA_PKG_ROOT__|/opt/gerbera/current|g" \
      -e "s|__GERBERA_VAR_DIR__|${GERBERA_DATA_DIR}|g" \
      -e "s|__GERBERA_GENERATE_admin__|${admin_password}|g" \
      -e "s|^[[:space:]]*<home[^>]*>.*</home>|    <home override=\"no\">${GERBERA_DATA_DIR}</home>|" \
      -e "s|^[[:space:]]*<port>.*</port>|    <port>${GERBERA_PORT}</port>|" \
      -e "s|^[[:space:]]*<ip>.*</ip>|    <ip>${GERBERA_HOST}</ip>|" \
      "$GERBERA_CONFIG_FILE"
  )
  if grep -q -- '__GERBERA_PKG_ROOT__\|__GERBERA_VAR_DIR__\|__GERBERA_GENERATE_admin__' "$GERBERA_CONFIG_FILE"; then
    msg_error "Seeded ${GERBERA_CONFIG_FILE} still contains unreplaced tokens; refusing to continue."
    return 1
  fi
  if ! grep -q -- "<port>${GERBERA_PORT}</port>" "$GERBERA_CONFIG_FILE" || ! grep -q -- "<ip>${GERBERA_HOST}</ip>" "$GERBERA_CONFIG_FILE"; then
    msg_error "Seeded ${GERBERA_CONFIG_FILE} did not receive host ${GERBERA_HOST}:${GERBERA_PORT}; refusing to continue."
    return 1
  fi
  chmod 600 "$GERBERA_CONFIG_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libcurl4 \
  libsqlite3-0 \
  libuuid1 \
  openssl \
  zlib1g \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (gerbera-latest / gerbera-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE. Until the gerbera standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/gerbera-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Gerbera from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"3.3.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install gerbera "$GERBERA_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of gerbera failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=gerbera); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/gerbera/current/bin/gerbera ]]; then
  msg_error "Tap package activated but /opt/gerbera/current/bin/gerbera is missing or not executable."
  exit 1
fi
ln -sf /opt/gerbera/current/bin/gerbera /usr/local/bin/gerbera
msg_ok "Installed Gerbera from the tap ($(gerbera --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Gerbera configuration"
if [[ -s "$GERBERA_CONFIG_FILE" ]]; then
  # Never regenerate the admin password over an existing config: the UI
  # account password is stored there and setup would also lose operator
  # edits to host, port, accounts and media settings.
  msg_info "Existing ${GERBERA_CONFIG_FILE} preserved; admin password not regenerated"
else
  gerbera_admin_password="$(openssl rand -hex 32)"
  if ! gerbera_seed_config "$gerbera_admin_password"; then
    exit 1
  fi
  (
    umask 077
    {
      printf '# Gerbera operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$GERBERA_CONFIG_FILE"
      printf 'GERBERA_UI_URL=http://%s:%s/\n' "$GERBERA_HOST" "$GERBERA_PORT"
      printf 'GERBERA_UI_USER=admin\n'
      printf 'GERBERA_UI_PASSWORD=%s\n' "$gerbera_admin_password"
    } >"$GERBERA_CREDS_FILE"
  )
  chmod 600 "$GERBERA_CREDS_FILE"
  unset gerbera_admin_password
  msg_ok "Generated Gerbera admin password into ${GERBERA_CONFIG_FILE} and ${GERBERA_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$GERBERA_CONFIG_FILE"
if [[ ! -s "$GERBERA_ENV_FILE" ]]; then
  (
    umask 077
    {
      printf '# Gerbera service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# GERBERA_CONFIG is the launcher config path (never the admin password).\n'
      printf 'GERBERA_CONFIG=%s\n' "$GERBERA_CONFIG_FILE"
    } >"$GERBERA_ENV_FILE"
  )
fi
chmod 600 "$GERBERA_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/gerbera.service
[Unit]
Description=Gerbera UPnP/DLNA media server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${GERBERA_ENV_FILE}
ExecStart=/usr/local/bin/gerbera
WorkingDirectory=${GERBERA_DATA_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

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
msg_info "Note: the admin account is admin with a generated password stored in ${GERBERA_CONFIG_FILE} (mode 0600) and ${GERBERA_CREDS_FILE} (mode 0600, root only); the installer never prints it. UI accounts are enabled because the web UI can browse and download files visible to the service user."
msg_info "Note: this tap build uses SQLite only (data under ${GERBERA_DATA_DIR}); MySQL/PostgreSQL storage, libexiv2, ffmpeg/avcodec, wavpack, ZIP package download and libsystemd integration are not compiled. Updates pin version ${GERBERA_PACKAGE_VERSION} via the gerbera-latest release and fail closed until the standalone artifact is published."

motd_ssh
customize
cleanup_lxc
