#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jellyfin/jellyfin-vue

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Jellyfin Vue settings. All values can be preset for unattended installs.
#   JELLYFIN_VUE_VERSION  Tap package version (default:
#                         0.3.1.20261202000227-git112c143, the version
#                         pinned by the homebrew-tap formula and
#                         pkg/packages.json). "latest" is rejected
#                         because the per-package release ships a
#                         releases-shaped manifest that tap-pkg cannot
#                         resolve by "latest"; bump this pin in step
#                         with the tap package.
#   JELLYFIN_VUE_HOST     Listen address written to the env file
#                         (default: var_jellyfin_vue_host from the ct
#                         script, else 127.0.0.1, the tap formula
#                         service bind. Set 0.0.0.0 or a LAN IPv4
#                         address only behind a TLS reverse proxy: the
#                         packaged nginx serves plain HTTP and the
#                         launcher only accepts plain host characters,
#                         no IPv6 literal colons.)
#   JELLYFIN_VUE_PORT     Listen port (default: var_jellyfin_vue_port
#                         from the ct script, else 18114, the tap
#                         registry port; upstream's Docker nginx
#                         listens on port 80)
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package jellyfin-vue-latest rolling
#                         release)
# Jellyfin Vue is an experimental, browser-only Vue 3 static SPA (upstream
# packages/frontend/dist served by nginx): no server process of its own,
# no database, no account system, and no server-side state. The tap
# package is a self-locating launcher plus the built static site and a
# pristine share/jellyfin-vue/config.json sample; the host must provide
# nginx on PATH (apt, below), which the standalone relocation makes the
# launcher resolve. Node/pnpm are build-only upstream and are NOT needed
# at runtime here. The browser connects directly to the user's Jellyfin
# server; accounts and preferences live in browser storage. There are no
# secrets or default credentials to generate: the installer seeds a
# mode-0600 env file once (preserved across reinstalls) and seeds the
# editable browser config /opt/jellyfin-vue/config.json from the
# packaged sample only if absent (mode 0644 because the browser fetches
# it), then systemd supervises the launcher.
JELLYFIN_VUE_VERSION="${JELLYFIN_VUE_VERSION:-0.3.1.20261202000227-git112c143}"
JELLYFIN_VUE_HOST="${JELLYFIN_VUE_HOST:-${var_jellyfin_vue_host:-127.0.0.1}}"
JELLYFIN_VUE_PORT="${JELLYFIN_VUE_PORT:-${var_jellyfin_vue_port:-18114}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state/config outside the versioned tap keg: a tap update swaps
# /opt/jellyfin-vue/current, which would orphan anything kept inside the
# versioned payload. The env file holds bind/config paths (no secrets)
# but follows the tap mode-0600 per-service convention; config.json is
# public browser config and must be readable by the nginx worker.
JELLYFIN_VUE_VAR_DIR="/opt/jellyfin-vue/var/jellyfin-vue"
JELLYFIN_VUE_ENV_FILE="/opt/jellyfin-vue/jellyfin-vue.env"
JELLYFIN_VUE_CONFIG_FILE="/opt/jellyfin-vue/config.json"
JELLYFIN_VUE_SAMPLE_CONFIG="/opt/jellyfin-vue/current/share/jellyfin-vue/config.json"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
jellyfin_vue_host_valid() {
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

jellyfin_vue_port_valid() {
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

if ! jellyfin_vue_port_valid JELLYFIN_VUE_PORT "$JELLYFIN_VUE_PORT"; then
  exit 1
fi
if ! jellyfin_vue_host_valid "$JELLYFIN_VUE_HOST"; then
  msg_error "Invalid JELLYFIN_VUE_HOST value: $JELLYFIN_VUE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$JELLYFIN_VUE_VERSION" == "latest" || ! "$JELLYFIN_VUE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$JELLYFIN_VUE_VERSION" == *".."* ]]; then
  msg_error "Invalid JELLYFIN_VUE_VERSION value: $JELLYFIN_VUE_VERSION (expected an exact version such as 0.3.1.20261202000227-git112c143; latest is rejected because the per-package release manifest is releases-shaped)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
jellyfin_vue_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$JELLYFIN_VUE_ENV_FILE" 2>/dev/null | tail -n 1
}

jellyfin_vue_env_host() {
  local host=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    host="$(jellyfin_vue_env_value JELLYFIN_VUE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$JELLYFIN_VUE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

jellyfin_vue_env_port() {
  local port=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    port="$(jellyfin_vue_env_value JELLYFIN_VUE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$JELLYFIN_VUE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$JELLYFIN_VUE_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
jellyfin_vue_probe_host() {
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

# One bounded health check: GET / must answer 200 with the built client
# index (title Jellyfin Vue) and GET /config.json must answer 200 with
# the service JSON config carrying routerMode. The config.json check
# catches a missing editable seed or a broken nginx alias. Both curls
# use explicit plain-HTTP proto restriction and tight timeouts.
jellyfin_vue_health_once() {
  local probe_url="$1" config_url="$2" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  if [[ "$code" != "200" || "$body" != *"<title>Jellyfin Vue</title>"* ]]; then
    return 1
  fi
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$config_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"routerMode"'* ]]
}

jellyfin_vue_wait_for_health() {
  local probe_host port deadline probe_url config_url
  probe_host="$(jellyfin_vue_probe_host "$(jellyfin_vue_env_host)")"
  port="$(jellyfin_vue_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    config_url="http://127.0.0.1:${port}/config.json"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to plain
    # HTTP); no literal clear-text URL with a variable remote host.
    probe_url="${probe_host}:${port}/"
    config_url="${probe_host}:${port}/config.json"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if jellyfin_vue_health_once "$probe_url" "$config_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  zstd
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install; the standalone launcher resolves it from PATH."
  exit 1
fi
msg_ok "Installed Dependencies (nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (jellyfin-vue-latest / jellyfin-vue-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# jellyfin-vue standalone artifact is published this fails closed and
# activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyfin-vue-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Jellyfin Vue from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"..."}}), so resolving "latest" finds no entry and fails
# closed. Keep the pin in step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install jellyfin-vue "$JELLYFIN_VUE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of jellyfin-vue failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=jellyfin-vue); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/jellyfin-vue/current/bin/jellyfin-vue ]]; then
  msg_error "Tap package activated but /opt/jellyfin-vue/current/bin/jellyfin-vue is missing or not executable."
  exit 1
fi
ln -sf /opt/jellyfin-vue/current/bin/jellyfin-vue /usr/local/bin/jellyfin-vue
msg_ok "Installed Jellyfin Vue from the tap ($(jellyfin-vue --version 2>/dev/null || printf 'version probe failed'))"

# The standalone relocation rewrites the launcher's baked brew nginx
# path to "nginx" from PATH. Refuse to enable a service whose launcher
# still embeds an unusable path or lost the nginx line; nginx was
# installed above and verified on PATH.
jellyfin_vue_launcher="$(readlink -f /opt/jellyfin-vue/current/bin/jellyfin-vue)"
if ! grep -q '^JELLYFIN_VUE_NGINX="nginx"$' "$jellyfin_vue_launcher"; then
  msg_error "Jellyfin Vue launcher does not resolve nginx from PATH (${jellyfin_vue_launcher}); the standalone package is not relocated for this host yet. Refusing to enable a dead service."
  exit 1
fi
unset jellyfin_vue_launcher

msg_info "Creating Jellyfin Vue state directory"
mkdir -p "$JELLYFIN_VUE_VAR_DIR"
chmod 755 "$JELLYFIN_VUE_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Jellyfin Vue service environment"
if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
  # Preserve operator edits to bind/port/var/config paths across
  # reinstalls; the file holds no secrets, so there is nothing to
  # regenerate. The launcher keeps its nginx run tree under
  # $JELLYFIN_VUE_VAR/run/nginx (stable outside the versioned keg).
  msg_info "Existing ${JELLYFIN_VUE_ENV_FILE} preserved; settings not regenerated"
else
  (
    umask 077
    {
      printf '# Jellyfin Vue service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart jellyfin-vue\n'
      printf '# This file holds no secrets; it is kept mode 0600 per the tap\n'
      printf '# per-service env convention and preserved across reinstalls.\n'
      printf 'JELLYFIN_VUE_HOST=%s\n' "$JELLYFIN_VUE_HOST"
      printf 'JELLYFIN_VUE_PORT=%s\n' "$JELLYFIN_VUE_PORT"
      printf 'JELLYFIN_VUE_VAR=%s\n' "$JELLYFIN_VUE_VAR_DIR"
      printf 'JELLYFIN_VUE_CONFIG_FILE=%s\n' "$JELLYFIN_VUE_CONFIG_FILE"
    } >"$JELLYFIN_VUE_ENV_FILE"
  )
  msg_ok "Seeded ${JELLYFIN_VUE_ENV_FILE} (mode 0600)"
fi
chmod 600 "$JELLYFIN_VUE_ENV_FILE"

msg_info "Seeding editable Jellyfin Vue config"
if [[ -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then
  # Never overwrite operator edits to defaultServerURLs,
  # allowServerSelection or routerMode.
  msg_info "Existing ${JELLYFIN_VUE_CONFIG_FILE} preserved; editable config not overwritten"
else
  if [[ ! -s "$JELLYFIN_VUE_SAMPLE_CONFIG" ]]; then
    msg_error "Packaged upstream sample config not found at ${JELLYFIN_VUE_SAMPLE_CONFIG}; cannot seed ${JELLYFIN_VUE_CONFIG_FILE}."
    exit 1
  fi
  install -m 0644 "$JELLYFIN_VUE_SAMPLE_CONFIG" "$JELLYFIN_VUE_CONFIG_FILE"
  msg_ok "Seeded ${JELLYFIN_VUE_CONFIG_FILE} from the packaged upstream sample (mode 0644)"
fi
chmod 644 "$JELLYFIN_VUE_CONFIG_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/jellyfin-vue.service
[Unit]
Description=Jellyfin Vue static web client (served by nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${JELLYFIN_VUE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/jellyfin-vue
WorkingDirectory=/opt/jellyfin-vue
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q jellyfin-vue
systemctl restart jellyfin-vue
msg_ok "Created Service"

msg_info "Waiting for Jellyfin Vue health probe"
if ! jellyfin_vue_wait_for_health; then
  msg_error "Jellyfin Vue did not pass the / and /config.json probe within 120 seconds on $(jellyfin_vue_env_host):$(jellyfin_vue_env_port). Check: journalctl -u jellyfin-vue"
  exit 1
fi
msg_ok "Jellyfin Vue health probe passed"

case "$(jellyfin_vue_env_host)" in
127.* | localhost)
  msg_info "Note: Jellyfin Vue binds loopback ($(jellyfin_vue_env_host):$(jellyfin_vue_env_port)) in plain HTTP. For LAN or public use set JELLYFIN_VUE_HOST/JELLYFIN_VUE_PORT in ${JELLYFIN_VUE_ENV_FILE}, put a TLS reverse proxy in front (nginx here has no TLS listener configured), and restart: systemctl restart jellyfin-vue."
  ;;
*)
  msg_info "Warning: Jellyfin Vue binds $(jellyfin_vue_env_host):$(jellyfin_vue_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no server account, database, or server-side state is provisioned and there are no default credentials; open the client in a browser and point it at your own Jellyfin server (accounts/preferences live in browser storage). Serve the client over HTTPS only with an HTTPS Jellyfin server and CORS permitting the client origin (or both behind the same reverse proxy). Editable browser config lives at ${JELLYFIN_VUE_CONFIG_FILE} (seeded once from the packaged upstream sample; holds defaultServerURLs, allowServerSelection and routerMode); apply edits with systemctl restart jellyfin-vue. Upstream is experimental and GPL-3.0-only licensed."

motd_ssh
customize
cleanup_lxc
