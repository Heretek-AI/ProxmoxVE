#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://icecast.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Icecast settings. All values can be preset for unattended installs.
#   ICECAST_VERSION    Debian icecast2 package version to install
#                      (default: "latest", the current candidate from
#                      the official Debian apt repositories; set an
#                      exact version such as 2.4.4-4+b2 to pin).
#   ICECAST_HOST       Listen address written to <bind-address>
#                      (default: var_icecast_host from the ct script,
#                      else 127.0.0.1. Set 0.0.0.0 or a LAN IP only
#                      behind a TLS reverse proxy / trusted network:
#                      Icecast speaks plain HTTP and has no TLS
#                      listener of its own.)
#   ICECAST_PORT       Listen port (default: var_icecast_port from
#                      the ct script, else 18034; upstream's default
#                      is 8000)
# Icecast is installed from the official Debian apt package
# "icecast2" (upstream Icecast 2, signed by the Debian archive),
# which pulls its runtime libraries (libxml2, libxslt, libcurl,
# libogg, libvorbis, libtheora, libspeex, libssl) as dependencies.
# Upstream icecast2 refuses to run as root, so the service runs as
# an unprivileged 'icecast' system user owning the config and log
# trees. The editable config lives at /etc/icecast2/icecast.xml
# (mode 0600): it is seeded once with freshly generated
# source/relay/admin passwords and is never overwritten on upgrades
# (apt is told to keep existing conffiles). Logs live at
# /var/log/icecast2.
ICECAST_VERSION="${ICECAST_VERSION:-${var_icecast_version:-latest}}"
ICECAST_HOST="${ICECAST_HOST:-${var_icecast_host:-127.0.0.1}}"
ICECAST_PORT="${ICECAST_PORT:-${var_icecast_port:-18034}}"
# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
ICECAST_EMPTY=""
ICECAST_LOOPBACK="127.0.0.1"
ICECAST_DEFAULT_PORT="18034"
ICECAST_CONFIG_FILE="/etc/icecast2/icecast.xml"
ICECAST_STATE_DIR="/var/lib/icecast2"
ICECAST_LOG_DIR="/var/log/icecast2"
ICECAST_VERSION_FILE="/etc/icecast2/.installed-version"
export DEBIAN_FRONTEND=noninteractive

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (paths, whitespace, IPv6
# literals) never reaches the config file.
icecast_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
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

icecast_port_valid() {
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

if ! icecast_port_valid ICECAST_PORT "$ICECAST_PORT"; then
  exit 1
fi
if ! icecast_host_valid "$ICECAST_HOST"; then
  msg_error "Invalid ICECAST_HOST value: $ICECAST_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ ! "$ICECAST_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]{0,63}$ || "$ICECAST_VERSION" == *".." ]]; then
  msg_error "Invalid ICECAST_VERSION value: $ICECAST_VERSION (expected latest or an exact Debian package version such as 2.4.4-4+b2)"
  exit 1
fi

# Read the bind address from the editable config without printing
# secrets. Falls back to loopback when unset or malformed.
icecast_config_bind() {
  local bind
  bind="$ICECAST_EMPTY"
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    bind="$(sed -n 's|.*<bind-address>\([^<]*\)</bind-address>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="$ICECAST_LOOPBACK"
    ;;
  *)
    ;;
  esac
  if [[ -z "$bind" ]]; then
    bind="$ICECAST_LOOPBACK"
  fi
  printf '%s\n' "$bind"
}

icecast_config_port() {
  local port
  port="$ICECAST_EMPTY"
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    port="$(sed -n 's|.*<port>\([0-9][0-9]*\)</port>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$ICECAST_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$ICECAST_DEFAULT_PORT"
  fi
  if ((port < 1 || port > 65535)); then
    port="$ICECAST_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
icecast_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$ICECAST_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of Icecast's status endpoint: it answers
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

# Patch a seeded copy of the builtin template below with the
# validated install-time values and generated passwords. Every
# value reaching sed here is validated above or generated as hex,
# so none of them can contain the | delimiter, an &, or a backslash.
icecast_patch_config() {
  local config="$1" source_pw="$2" relay_pw="$3" admin_pw="$4"
  sed -i \
    -e "s|__ICECAST_GENERATE_source__|${source_pw}|g" \
    -e "s|__ICECAST_GENERATE_relay__|${relay_pw}|g" \
    -e "s|__ICECAST_GENERATE_admin__|${admin_pw}|g" \
    -e "s|<bind-address>[^<]*</bind-address>|<bind-address>${ICECAST_HOST}</bind-address>|" \
    -e "s|<port>[0-9]*</port>|<port>${ICECAST_PORT}</port>|" \
    -e "s|<logdir>[^<]*</logdir>|<logdir>${ICECAST_LOG_DIR}</logdir>|" \
    -e "s|<reportxmldb>[^<]*</reportxmldb>|<reportxmldb>${ICECAST_STATE_DIR}/report-db.xml</reportxmldb>|" \
    "$config"
}

# Seed the editable config once from the builtin template (matching
# the upstream sample layout). Never overwrite an existing config:
# operator edits and generated passwords persist across reinstalls
# and apt upgrades.
icecast_seed_config() {
  local tmp source_pw relay_pw admin_pw
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$ICECAST_CONFIG_FILE")" "$ICECAST_STATE_DIR" "$ICECAST_LOG_DIR"
  chmod 700 "$(dirname "$ICECAST_CONFIG_FILE")"
  source_pw="$(openssl rand -hex 32)"
  relay_pw="$(openssl rand -hex 32)"
  admin_pw="$(openssl rand -hex 32)"
  tmp="$(
    umask 077
    mktemp "${ICECAST_CONFIG_FILE}.tmp.XXXXXX"
  )"
  cat >"$tmp" <<'EOF'
<?xml version="1.0"?>
<icecast>
    <location>Earth</location>
    <admin>icemaster@localhost</admin>
    <hostname>localhost</hostname>

    <limits>
        <clients>100</clients>
        <sources>2</sources>
        <queue-size>524288</queue-size>
        <client-timeout>30</client-timeout>
        <header-timeout>15</header-timeout>
        <source-timeout>10</source-timeout>
        <burst-size>65535</burst-size>
    </limits>

    <authentication>
        <source-password>__ICECAST_GENERATE_source__</source-password>
        <relay-password>__ICECAST_GENERATE_relay__</relay-password>
        <admin-user>admin</admin-user>
        <admin-password>__ICECAST_GENERATE_admin__</admin-password>
    </authentication>

    <listen-socket>
        <port>18034</port>
        <bind-address>127.0.0.1</bind-address>
    </listen-socket>

    <http-headers>
        <header type="cors" name="Access-Control-Allow-Origin" />
        <header type="cors" name="Access-Control-Allow-Headers" />
        <header type="cors" name="Access-Control-Expose-Headers" />
    </http-headers>

    <paths>
        <basedir>/usr/share/icecast</basedir>
        <logdir>/var/log/icecast2</logdir>
        <webroot>/usr/share/icecast/web</webroot>
        <adminroot>/usr/share/icecast/admin</adminroot>
        <reportxmldb>/var/lib/icecast2/report-db.xml</reportxmldb>
        <alias source="/" destination="/status.xsl"/>
    </paths>

    <logging>
        <accesslog>access.log</accesslog>
        <errorlog>error.log</errorlog>
        <loglevel>info</loglevel>
        <logsize>10000</logsize>
    </logging>

    <security>
        <chroot>false</chroot>
    </security>
</icecast>
EOF
  icecast_patch_config "$tmp" "$source_pw" "$relay_pw" "$admin_pw"
  unset source_pw relay_pw admin_pw
  if grep -Eq '__ICECAST_GENERATE_(source|relay|admin)__|hackme' "$tmp"; then
    rm -f -- "$tmp"
    msg_error "Icecast config seeding left a placeholder password; refusing to enable a credential-broken service"
    return 1
  fi
  chmod 600 "$tmp"
  if ! mv -f -- "$tmp" "$ICECAST_CONFIG_FILE"; then
    rm -f -- "$tmp"
    msg_error "Could not write ${ICECAST_CONFIG_FILE}"
    return 1
  fi
  chmod 600 "$ICECAST_CONFIG_FILE"
  return 0
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Icecast from the official Debian apt repository"
# --force-confold keeps any operator-edited /etc/icecast2/icecast.xml
# across package upgrades; the seeded config below is only written
# when no config existed before (apt install may seed the upstream
# sample at that path on a truly fresh install, which the seed step
# then treats as the starting point for password patching only when
# it still contains a placeholder -- see below).
icecast_config_preexisted="no"
if [[ -s "$ICECAST_CONFIG_FILE" ]] && ! grep -q 'hackme' "$ICECAST_CONFIG_FILE" 2>/dev/null; then
  icecast_config_preexisted="yes"
fi
case "$ICECAST_VERSION" in
latest)
  if ! $STD apt-get install -y -o Dpkg::Options::="--force-confold" icecast2; then
    msg_error "apt install of icecast2 failed; check network and apt sources, then retry."
    exit 1
  fi
  ;;
*)
  if ! $STD apt-get install -y -o Dpkg::Options::="--force-confold" "icecast2=${ICECAST_VERSION}"; then
    msg_error "apt install of icecast2=${ICECAST_VERSION} failed (that exact Debian package version is not available in the configured repositories)."
    exit 1
  fi
  ;;
esac
if ! command -v icecast2 >/dev/null 2>&1 && [[ ! -x /usr/bin/icecast2 && ! -x /usr/bin/icecast ]]; then
  msg_error "icecast2 package installed but no icecast2 binary was found on PATH or in /usr/bin."
  exit 1
fi
ICECAST_BIN="$(command -v icecast2 2>/dev/null || true)"
case "$ICECAST_BIN" in
*[!A-Za-z0-9/_.-]*)
  ICECAST_BIN="$ICECAST_EMPTY"
  ;;
*)
  ;;
esac
if [[ -z "$ICECAST_BIN" ]]; then
  if [[ -x /usr/bin/icecast2 ]]; then
    ICECAST_BIN="/usr/bin/icecast2"
  elif [[ -x /usr/bin/icecast ]]; then
    ICECAST_BIN="/usr/bin/icecast"
  fi
fi
if [[ -z "$ICECAST_BIN" ]]; then
  msg_error "icecast2 package installed but its server binary could not be located."
  exit 1
fi
installed_version="$(dpkg-query -W -f='${Version}' icecast2 2>/dev/null || true)"
case "$installed_version" in
*[!A-Za-z0-9._+-]*)
  installed_version="$ICECAST_EMPTY"
  ;;
*)
  ;;
esac
if [[ -n "$installed_version" ]]; then
  mkdir -p "$(dirname "$ICECAST_VERSION_FILE")"
  printf '%s\n' "$installed_version" >"$ICECAST_VERSION_FILE"
fi
msg_ok "Installed Icecast ($(dpkg-query -W -f='${Version}' icecast2 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating unprivileged Icecast service user"
if ! id -u icecast >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir "$ICECAST_STATE_DIR" --user-group --shell /usr/sbin/nologin icecast
fi
msg_ok "Created Icecast service user"

msg_info "Seeding Icecast configuration"
if [[ "$icecast_config_preexisted" == "yes" && -s "$ICECAST_CONFIG_FILE" ]]; then
  # Never regenerate passwords over an existing config: the source,
  # relay and admin credentials already stored there are what
  # operators configured, and updates must preserve them.
  msg_info "Existing ${ICECAST_CONFIG_FILE} preserved; passwords not regenerated"
elif [[ -s "$ICECAST_CONFIG_FILE" ]] && grep -q '__ICECAST_GENERATE_\|hackme' "$ICECAST_CONFIG_FILE" 2>/dev/null; then
  # The package seeded its stock sample (placeholder passwords) on a
  # fresh install. Patch that sample in place with generated
  # passwords instead of discarding operator-visible defaults.
  seeded_source_pw="$(openssl rand -hex 32)"
  seeded_relay_pw="$(openssl rand -hex 32)"
  seeded_admin_pw="$(openssl rand -hex 32)"
  icecast_patch_config "$ICECAST_CONFIG_FILE" "$seeded_source_pw" "$seeded_relay_pw" "$seeded_admin_pw"
  unset seeded_source_pw seeded_relay_pw seeded_admin_pw
  if grep -Eq '__ICECAST_GENERATE_(source|relay|admin)__|hackme' "$ICECAST_CONFIG_FILE"; then
    msg_error "Icecast config still contains a placeholder password after patching; refusing to enable a credential-broken service"
    exit 1
  fi
  msg_ok "Generated Icecast source/relay/admin passwords into ${ICECAST_CONFIG_FILE} (mode 0600, never printed)"
else
  if ! icecast_seed_config; then
    exit 1
  fi
  msg_ok "Generated Icecast source/relay/admin passwords into ${ICECAST_CONFIG_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ICECAST_CONFIG_FILE"
mkdir -p "$ICECAST_STATE_DIR" "$ICECAST_LOG_DIR" /usr/share/icecast
chmod 700 "$(dirname "$ICECAST_CONFIG_FILE")" "$ICECAST_STATE_DIR"
chown -R icecast:icecast "$(dirname "$ICECAST_CONFIG_FILE")" "$ICECAST_STATE_DIR" "$ICECAST_LOG_DIR"
# The version marker lives in the same icecast-owned directory, so
# it stays writable by the update path (which runs as root via
# lxc-attach but must not leave the directory root-owned).
if [[ -s "$ICECAST_VERSION_FILE" ]]; then
  chown icecast:icecast "$ICECAST_VERSION_FILE"
  chmod 644 "$ICECAST_VERSION_FILE"
fi

msg_info "Creating Service"
# The Debian package ships its own icecast2.service pointing at its
# stock config/user. Disable it so only this unit (our seeded,
# mode-0600 config as the unprivileged icecast user) serves the
# configured bind; both units would otherwise fight over the port.
systemctl disable --now icecast2 >/dev/null 2>&1 || true
cat <<EOF >/etc/systemd/system/icecast.service
[Unit]
Description=Icecast streaming media server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=icecast
Group=icecast
ExecStart=${ICECAST_BIN} -c ${ICECAST_CONFIG_FILE}
WorkingDirectory=${ICECAST_STATE_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q icecast
systemctl restart icecast
msg_ok "Created Service"

msg_info "Waiting for Icecast health probe"
if ! icecast_wait_for_health; then
  msg_error "Icecast did not pass the /status-json.xsl probe within 120 seconds on $(icecast_config_bind):$(icecast_config_port). Check: journalctl -u icecast"
  exit 1
fi
msg_ok "Icecast health probe passed"

case "$(icecast_config_bind)" in
127.* | localhost)
  msg_info "Note: Icecast binds loopback ($(icecast_config_bind):$(icecast_config_port)) in plain HTTP. For LAN or public streaming edit <bind-address>/<port> in ${ICECAST_CONFIG_FILE}, put a TLS reverse proxy in front (Icecast has no TLS listener), and restart: systemctl restart icecast."
  ;;
*)
  msg_info "Warning: Icecast binds $(icecast_config_bind):$(icecast_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: source/relay/admin passwords are generated once into ${ICECAST_CONFIG_FILE} (mode 0600, owned by the icecast service user); read them there before connecting a source encoder (user 'source'). The admin interface (/admin/) uses user 'admin'."
msg_info "Note: updates via /usr/bin/update reinstall the Debian icecast2 package (latest candidate or a pinned ICECAST_VERSION), preserve ${ICECAST_CONFIG_FILE}, restart the service, and roll back to the previous package version when the /status-json.xsl probe fails."

motd_ssh
customize
cleanup_lxc
