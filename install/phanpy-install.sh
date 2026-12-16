#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cheeaun/phanpy

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Phanpy settings. All values can be preset for unattended installs.
#   PHANPY_VERSION      Tap package version (default:
#                       2026.11.30.d173716, the version pinned by the
#                       homebrew-tap formula and pkg/packages.json;
#                       "latest" resolves from the tap manifest)
#   PHANPY_HOST         Listen address written to the env file
#                       (default: var_phanpy_host from the ct script,
#                       else 127.0.0.1, the tap formula service bind.
#                       Set 0.0.0.0 or a LAN address only behind a TLS
#                       reverse proxy: nginx serves plain HTTP here.)
#   PHANPY_PORT         Listen port (default: var_phanpy_port from the
#                       ct script, else 18032, the tap registry port;
#                       upstream is a static site with no server port)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package phanpy-latest rolling release, or
#                       phanpy-<version> when a version is pinned)
# Phanpy is a pure static Mastodon web client (PWA): hash-based URLs,
# no server process of its own, no database, and no server-side state.
# The tap package is a self-locating launcher plus the built static
# site; it renders an nginx config (loopback bind, index fallback for
# the compose and share entries, service-worker no-cache) and execs
# nginx in the foreground. Node is build-only in the formula and is
# NOT needed at runtime here; the host must provide nginx on PATH
# (apt, below), which the standalone relocation points the launcher
# at. Accounts, drafts, and timelines live in the browser against
# the Mastodon instance the user logs into; nothing is stored on
# this host. Build-time baked configuration (client name, canonical
# website URL, the default translang service, optional integrations)
# cannot be changed at runtime without rebuilding the tap package.
PHANPY_VERSION="${PHANPY_VERSION:-2026.11.30.d173716}"
PHANPY_HOST="${PHANPY_HOST:-${var_phanpy_host:-127.0.0.1}}"
PHANPY_PORT="${PHANPY_PORT:-${var_phanpy_port:-18032}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The launcher
# default var tree is <package>/var/phanpy inside the version
# directory, which a tap update would orphan; PHANPY_VAR in the env
# file pins this stable path instead (the launcher renders its nginx
# runtime tree under $PHANPY_VAR/run/nginx at every launch).
PHANPY_VAR_DIR="/opt/phanpy/var/phanpy"
PHANPY_ENV_FILE="/opt/phanpy/phanpy.env"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
phanpy_host_valid() {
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

phanpy_port_valid() {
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

if ! phanpy_port_valid PHANPY_PORT "$PHANPY_PORT"; then
  exit 1
fi
if ! phanpy_host_valid "$PHANPY_HOST"; then
  msg_error "Invalid PHANPY_HOST value: $PHANPY_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PHANPY_VERSION" != "latest" ]]; then
  if [[ ! "$PHANPY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PHANPY_VERSION" == *".."* ]]; then
    msg_error "Invalid PHANPY_VERSION value: $PHANPY_VERSION"
    exit 1
  fi
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
phanpy_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PHANPY_ENV_FILE" 2>/dev/null | tail -n 1
}

phanpy_env_port() {
  local port=""
  if [[ -s "$PHANPY_ENV_FILE" ]]; then
    port="$(phanpy_env_value PHANPY_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PHANPY_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PHANPY_PORT"
  fi
  printf '%s\n' "$port"
}

phanpy_env_host() {
  local host=""
  if [[ -s "$PHANPY_ENV_FILE" ]]; then
    host="$(phanpy_env_value PHANPY_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PHANPY_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
phanpy_probe_host() {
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

# Bounded probe: GET / must answer with a 2xx or 3xx status once
# nginx is serving the static site (the formula caveat check). Any
# other result keeps the loop going until the deadline.
phanpy_wait_for_site() {
  local probe_host port deadline code probe_url
  probe_host="$(phanpy_probe_host "$(phanpy_env_host)")"
  port="$(phanpy_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or nginx failed); keep probing.
      ;;
    esac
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
# releases (phanpy-latest / phanpy-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in
# tap-pkg.func never resolves to this package. Point the helper at
# the per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$PHANPY_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/phanpy-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/phanpy-${PHANPY_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Phanpy from the homebrew-tap standalone release"
if ! tap_pkg_install phanpy "$PHANPY_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of phanpy failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=phanpy); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/phanpy/current/bin/phanpy ]]; then
  msg_error "Tap package activated but /opt/phanpy/current/bin/phanpy is missing or not executable."
  exit 1
fi
ln -sf /opt/phanpy/current/bin/phanpy /usr/local/bin/phanpy
msg_ok "Installed Phanpy from the tap ($(phanpy --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Phanpy state directory"
mkdir -p "$PHANPY_VAR_DIR"
chmod 700 "$PHANPY_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Phanpy service environment"
if [[ -s "$PHANPY_ENV_FILE" ]]; then
  # Preserve operator edits to bind/port/var across reinstalls; the
  # file holds no secrets, so there is nothing to regenerate.
  msg_info "Existing ${PHANPY_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'PHANPY_HOST=%s\n' "$PHANPY_HOST"
      printf 'PHANPY_PORT=%s\n' "$PHANPY_PORT"
      printf 'PHANPY_VAR=%s\n' "$PHANPY_VAR_DIR"
    } >"$PHANPY_ENV_FILE"
  )
  msg_ok "Seeded ${PHANPY_ENV_FILE} (mode 0600)"
fi
chmod 600 "$PHANPY_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/phanpy.service
[Unit]
Description=Phanpy static Mastodon web client (PWA, served by nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${PHANPY_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/phanpy
WorkingDirectory=/opt/phanpy
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q phanpy
systemctl restart phanpy
msg_ok "Created Service"

msg_info "Waiting for Phanpy site probe"
if ! phanpy_wait_for_site; then
  msg_error "Phanpy did not pass the GET / probe within 120 seconds on $(phanpy_env_host):$(phanpy_env_port). Check: journalctl -u phanpy"
  exit 1
fi
msg_ok "Phanpy site probe passed"

case "$(phanpy_env_host)" in
127.* | localhost)
  msg_info "Note: Phanpy binds loopback ($(phanpy_env_host):$(phanpy_env_port)) in plain HTTP. For LAN or public use set PHANPY_HOST/PHANPY_PORT in ${PHANPY_ENV_FILE}, put a TLS reverse proxy in front (nginx here has no TLS listener configured), and restart: systemctl restart phanpy."
  ;;
*)
  msg_info "Warning: Phanpy binds $(phanpy_env_host):$(phanpy_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. The PWA service worker and install prompts only appear over HTTPS."
  ;;
esac
msg_info "Note: there is no server account system, database, or server-side state: users log into their own Mastodon instance from the browser, and accounts and drafts live in the browser on each device. Post translations contact the translang service baked into the package at build time (translang.phanpy.social) only when a user translates a post; changing baked build-time configuration requires rebuilding the tap package."

motd_ssh
customize
cleanup_lxc
