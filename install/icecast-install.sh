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
#   ICECAST_VERSION    Tap package version (default: 2.5.0, the
#                      version pinned by homebrew-tap pkg/packages.json
#                      and its formula; see the releases-shaped manifest
#                      note at tap_pkg_install below)
#   ICECAST_HOST       Listen address written to <bind-address>
#                      (default: var_icecast_host from the ct script,
#                      else 127.0.0.1, the tap formula service bind.
#                      Set 0.0.0.0 or a LAN IP only behind a TLS reverse
#                      proxy / trusted network: Icecast speaks plain
#                      HTTP and has no TLS listener of its own.)
#   ICECAST_PORT       Listen port (default: var_icecast_port from the
#                      ct script, else 18034, the tap registry port;
#                      upstream's default is 8000)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the
#                      only arch the standalone pipeline publishes for
#                      this package)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package icecast-latest rolling release)
# The tap package is a self-locating launcher plus the upstream 2.5.0
# server binary, bundled runtime libraries (libigloo, librhash,
# libtheora, libspeex, libcrypt and the openssl@4 closure) and the
# password-free packaged sample config. Host libraries libxml2,
# libxslt, libvorbis, libogg, libtheora and libcurl are installed via
# apt. Upstream icecast2 refuses to run as root (unless PID 1), so the
# service runs as an unprivileged 'icecast' system user owning the
# config and log trees. The editable config lives at
# /opt/icecast/etc/icecast.xml (outside the versioned tap keg, mode
# 0600): it is seeded once from the packaged sample with freshly
# generated source/relay/admin passwords and is never overwritten on
# upgrades. Logs live at /opt/icecast/var/log/icecast.
ICECAST_VERSION="${ICECAST_VERSION:-2.5.0}"
ICECAST_HOST="${ICECAST_HOST:-${var_icecast_host:-127.0.0.1}}"
ICECAST_PORT="${ICECAST_PORT:-${var_icecast_port:-18034}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
ICECAST_CONFIG_FILE="/opt/icecast/etc/icecast.xml"
ICECAST_STATE_DIR="/opt/icecast/var/icecast"
ICECAST_LOG_DIR="/opt/icecast/var/log/icecast"
ICECAST_SAMPLE_CONFIGS=("/opt/icecast/current/share/icecast/icecast.xml")

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (paths, whitespace, IPv6 literals)
# never reaches the config file.
icecast_host_valid() {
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

icecast_port_valid() {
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

if ! icecast_port_valid ICECAST_PORT "$ICECAST_PORT"; then
  exit 1
fi
if ! icecast_host_valid "$ICECAST_HOST"; then
  msg_error "Invalid ICECAST_HOST value: $ICECAST_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ICECAST_VERSION" == "latest" || ! "$ICECAST_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ICECAST_VERSION" == *".."* ]]; then
  msg_error "Invalid ICECAST_VERSION value: $ICECAST_VERSION (expected an exact version such as 2.5.0)"
  exit 1
fi

# Read one XML leaf value from the editable config without printing
# secrets to the terminal. Callers pass only the fixed tag names
# bind-address/port here; passwords are never read back this way.
icecast_config_bind() {
  local bind=""
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    bind="$(sed -n 's|.*<bind-address>\([^<]*\)</bind-address>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

icecast_config_port() {
  local port=""
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    port="$(sed -n 's|.*<port>\([0-9][0-9]*\)</port>.*|\1|p' "$ICECAST_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18034"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18034"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
icecast_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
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
# once it is serving (plain HTTP on its loopback bind).
icecast_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"icestats"* ]]
}

icecast_wait_for_health() {
  local bind port host deadline probe_url
  bind="$(icecast_config_bind)"
  port="$(icecast_config_port)"
  host="$(icecast_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/status-json.xsl"
    ;;
  *)
    probe_url="${host}:${port}/status-json.xsl"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if icecast_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Patch a seeded copy of the packaged sample (or the builtin fallback
# below) with the validated install-time values and generated
# passwords. Every value reaching sed here is validated above or
# generated as hex, so none of them can contain the | delimiter, an &,
# or a backslash. The standalone sample carries __ICECAST_PKG_ROOT__
# tokens that resolve to /opt/icecast/current (so web/admin assets
# follow the active version); logs and the runtime db stay in the
# stable /opt/icecast/var tree outside the versioned keg.
icecast_patch_config() {
  local config="$1" source_pw="$2" relay_pw="$3" admin_pw="$4"
  sed -i \
    -e 's|__ICECAST_PKG_ROOT__|/opt/icecast/current|g' \
    -e "s|__ICECAST_GENERATE_source__|${source_pw}|g" \
    -e "s|__ICECAST_GENERATE_relay__|${relay_pw}|g" \
    -e "s|__ICECAST_GENERATE_admin__|${admin_pw}|g" \
    -e "s|<bind-address>[^<]*</bind-address>|<bind-address>${ICECAST_HOST}</bind-address>|" \
    -e "s|<port>[0-9]*</port>|<port>${ICECAST_PORT}</port>|" \
    -e "s|<logdir>[^<]*</logdir>|<logdir>${ICECAST_LOG_DIR}</logdir>|" \
    -e "s|<reportxmldb>[^<]*</reportxmldb>|<reportxmldb>${ICECAST_STATE_DIR}/report-db.xml</reportxmldb>|" \
    "$config"
}

# Seed the editable config once. Prefer the packaged sample from the
# tap keg (share/icecast/icecast.xml); fall back to a builtin template
# matching the formula sample when it is missing. Never overwrite an
# existing config: operator edits and generated passwords persist
# across updates.
icecast_seed_config() {
  local sample="" candidate tmp source_pw relay_pw admin_pw
  if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$ICECAST_CONFIG_FILE")" "$ICECAST_STATE_DIR" "$ICECAST_LOG_DIR"
  chmod 700 "$(dirname "$ICECAST_CONFIG_FILE")"
  for candidate in "${ICECAST_SAMPLE_CONFIGS[@]}"; do
    if [[ -s "$candidate" ]]; then
      sample="$candidate"
      break
    fi
  done
  source_pw="$(openssl rand -hex 32)"
  relay_pw="$(openssl rand -hex 32)"
  admin_pw="$(openssl rand -hex 32)"
  tmp="$(
    umask 077
    mktemp "${ICECAST_CONFIG_FILE}.tmp.XXXXXX"
  )"
  if [[ -n "$sample" ]]; then
    cp -- "$sample" "$tmp"
  else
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
        <basedir>__ICECAST_PKG_ROOT__/share/icecast</basedir>
        <logdir>__ICECAST_PKG_ROOT__/var/log/icecast</logdir>
        <webroot>__ICECAST_PKG_ROOT__/share/icecast/web</webroot>
        <adminroot>__ICECAST_PKG_ROOT__/share/icecast/admin</adminroot>
        <reportxmldb>__ICECAST_PKG_ROOT__/share/icecast/report-db.xml</reportxmldb>
        <alias source="/" destination="/status.xsl"/>
    </paths>

    <logging>
        <accesslog>access.log</accesslog>
        <errorlog>error.log</errorlog>
        <loglevel>information</loglevel>
        <logsize>10000</logsize>
    </logging>

    <security>
        <chroot>false</chroot>
    </security>
</icecast>
EOF
  fi
  icecast_patch_config "$tmp" "$source_pw" "$relay_pw" "$admin_pw"
  unset source_pw relay_pw admin_pw
  if grep -Eq '__ICECAST_GENERATE_(source|relay|admin)__|__ICECAST_PKG_ROOT__|hackme' "$tmp"; then
    rm -f -- "$tmp"
    msg_error "Icecast config seeding left a placeholder password or unresolvable path; refusing to enable a credential-broken service"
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
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libcurl4t64 \
  libogg0 \
  libtheora0 \
  libvorbis0a \
  libxml2 \
  libxslt1.1 \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (icecast-latest / icecast-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the icecast standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/icecast-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Icecast from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"2.5.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install icecast "$ICECAST_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of icecast failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=icecast); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/icecast/current/bin/icecast ]]; then
  msg_error "Tap package activated but /opt/icecast/current/bin/icecast is missing or not executable."
  exit 1
fi
ln -sf /opt/icecast/current/bin/icecast /usr/local/bin/icecast
msg_ok "Installed Icecast from the tap ($(icecast --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating unprivileged Icecast service user"
if ! id -u icecast >/dev/null 2>&1; then
  useradd --system --no-create-home --user-group --shell /usr/sbin/nologin icecast
fi
msg_ok "Created Icecast service user"

msg_info "Seeding Icecast configuration"
if [[ -s "$ICECAST_CONFIG_FILE" ]]; then
  # Never regenerate passwords over an existing config: the source,
  # relay and admin credentials already stored there are what operators
  # configured, and updates must preserve them across package swaps.
  msg_info "Existing ${ICECAST_CONFIG_FILE} preserved; passwords not regenerated"
else
  if ! icecast_seed_config; then
    exit 1
  fi
  msg_ok "Generated Icecast source/relay/admin passwords into ${ICECAST_CONFIG_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ICECAST_CONFIG_FILE"
mkdir -p "$ICECAST_STATE_DIR" "$ICECAST_LOG_DIR"
chmod 700 "$(dirname "$ICECAST_CONFIG_FILE")" "$ICECAST_STATE_DIR"
chown -R icecast:icecast "$(dirname "$ICECAST_CONFIG_FILE")" "$ICECAST_STATE_DIR" "$ICECAST_LOG_DIR"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/icecast.service
[Unit]
Description=Icecast streaming media server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=icecast
Group=icecast
Environment=ICECAST_CONFIG=${ICECAST_CONFIG_FILE}
ExecStart=/usr/local/bin/icecast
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
msg_info "Note: source/relay/admin passwords are generated once into ${ICECAST_CONFIG_FILE} (mode 0600, owned by the icecast service user); read them there before connecting a source encoder (user 'source'). The admin interface (/admin/) uses user 'admin'. The launcher refuses to start while any placeholder remains."
msg_info "Note: updates via /usr/bin/update are pinned to tap package version 2.5.0 (the per-package icecast-latest release ships a releases-shaped manifest, so resolving 'latest' fails closed; bump the pin with homebrew-tap pkg/packages.json) and roll back to the previous version when the /status-json.xsl probe fails."

motd_ssh
customize
cleanup_lxc
