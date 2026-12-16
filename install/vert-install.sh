#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/VERT-sh/VERT

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# VERT settings. Values can be preset for unattended installs.
#   VERT_VERSION  Tap package version (default:
#                 0.0.1.20261126202441-git5f014fb, the exact version
#                 pinned by the homebrew-tap formula and
#                 pkg/packages.json). The installer rejects "latest"
#                 deliberately; see the releases-shaped manifest note
#                 at tap_pkg_install below.
#   VERT_HOST     Listen address written to the env file as VERT_HOST
#                 (default: var_vert_host from the ct script, else
#                 127.0.0.1, the tap formula service bind. Set 0.0.0.0
#                 or a LAN address only behind a TLS reverse proxy:
#                 nginx serves plain HTTP here.)
#   VERT_PORT     Listen port (default: var_vert_port from the ct
#                 script, else 18127, the tap registry port; upstream's
#                 Docker nginx listens on port 80, published as 3000)
#   TAP_ARCH      Tap package arch (default: linux-x86_64, the only
#                 arch the standalone pipeline publishes for this
#                 package)
#   TAP_RELEASE_BASE
#                 Tap release base override (default: the per-package
#                 vert-latest rolling release)
# VERT is a browser-based file converter: image, audio, document, and
# supported video conversions run entirely in the browser using bundled
# WebAssembly libraries, with no database, account system, or
# server-side data store. The tap package is a text-only keg: a
# self-locating launcher plus the built static SvelteKit site and an
# nginx mime-types copy; it renders an nginx config (loopback bind,
# upstream try_files fallback, 10M body limit, security headers) under
# the var run tree at every launch and execs nginx in the foreground.
# Bun is build-only in the formula and is NOT needed at runtime here;
# nginx is the sole runtime dependency. The standalone relocation
# rewrites the baked nginx path to the name nginx resolved from PATH,
# so this installer provisions nginx on the host via apt (the same
# contract phanpy and mermaid-live-editor use). Build-time baked
# configuration cannot be changed at runtime without rebuilding the
# tap package: analytics and Stripe donations are disabled; some
# server-side video conversions use upstream's official vertd at
# vertd.vert.sh by default (the browser can point Settings > VERTD
# instance URL at a self-hosted vertd instead); and the About page may
# fetch contributor data from api.github.com.
VERT_VERSION="${VERT_VERSION:-0.0.1.20261126202441-git5f014fb}"
VERT_HOST="${VERT_HOST:-${var_vert_host:-127.0.0.1}}"
VERT_PORT="${VERT_PORT:-${var_vert_port:-18127}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The launcher
# default var tree is <package>/var/vert inside the version directory,
# which a tap update would orphan; VERT_VAR in the env file pins this
# stable path instead (the launcher renders its nginx runtime tree
# under $VERT_VAR/run/nginx at every launch).
VERT_VAR_DIR="/opt/vert/var/vert"
VERT_ENV_FILE="/opt/vert/vert.env"
readonly VERT_DEFAULT_HOST="127.0.0.1"
readonly VERT_DEFAULT_PORT="18127"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
vert_host_valid() {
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

vert_port_valid() {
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

if ! vert_port_valid VERT_PORT "$VERT_PORT"; then
  exit 1
fi
if ! vert_host_valid VERT_HOST; then
  msg_error "Invalid VERT_HOST value: $VERT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$VERT_VERSION" == "latest" || ! "$VERT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$VERT_VERSION" == *".."* ]]; then
  msg_error "Invalid VERT_VERSION value: $VERT_VERSION (expected an exact version such as 0.0.1.20261126202441-git5f014fb)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
vert_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$VERT_ENV_FILE" 2>/dev/null | tail -n 1
}

vert_env_port() {
  local port=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    port="$(vert_env_value VERT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$VERT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$VERT_PORT"
  fi
  printf '%s\n' "$port"
}

vert_env_host() {
  local host=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    host="$(vert_env_value VERT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$VERT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
vert_probe_host() {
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
# nginx is serving the static VERT site. Any other result keeps the
# loop going until the deadline.
vert_wait_for_site() {
  local probe_host port deadline code probe_url
  probe_host="$(vert_probe_host "$(vert_env_host)")"
  port="$(vert_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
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
# releases (vert-latest / vert-<version>, both with --latest=false), so
# the repository-wide releases/latest/download default in tap-pkg.func
# never resolves to this package. Point the helper at the per-package
# rolling tag unless the operator preset TAP_RELEASE_BASE; tap-pkg.func
# keeps a preset value. The version passed below is the exact pin, not
# "latest" (the rolling release manifest is releases-shaped, so latest
# resolution would fail closed). Until the vert standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/vert-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Vert from the homebrew-tap standalone release"
if ! tap_pkg_install vert "$VERT_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of vert failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=vert); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/vert/current/bin/vert ]]; then
  msg_error "Tap package activated but /opt/vert/current/bin/vert is missing or not executable."
  exit 1
fi
ln -sf /opt/vert/current/bin/vert /usr/local/bin/vert
msg_ok "Installed Vert from the tap ($(vert --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its nginx binary path. In the standalone package
# that is relocated to "nginx" from PATH (the phanpy/mermaid pattern);
# an absolute path that does not exist here means the package was not
# relocated for standalone hosts. Fail closed instead of enabling a
# service that cannot start.
vert_launcher_nginx() {
  local launcher="${1:-/opt/vert/current/bin/vert}"
  sed -n 's/^VERT_NGINX="\(.*\)"$/\1/p' "$(readlink -f -- "$launcher")" | head -n 1
}

vert_launcher_nginx_path="$(vert_launcher_nginx)"
case "$vert_launcher_nginx_path" in
/*)
  if [[ ! -x "$vert_launcher_nginx_path" ]]; then
    msg_error "Vert launcher points at nonexistent nginx binary ${vert_launcher_nginx_path}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
nginx | "")
  if [[ -z "$vert_launcher_nginx_path" ]]; then
    msg_error "Vert launcher is missing VERT_NGINX; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    msg_error "Vert launcher nginx runtime 'nginx' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$vert_launcher_nginx_path" >/dev/null 2>&1; then
    msg_error "Vert launcher nginx runtime '${vert_launcher_nginx_path}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset vert_launcher_nginx_path

msg_info "Creating Vert state directory"
mkdir -p "$VERT_VAR_DIR"
chmod 700 "$VERT_VAR_DIR"
msg_ok "Created state directory"

# Seed the editable env file once (mode 0600) and never overwrite an
# existing one across reinstalls, so operator bind/port/var edits are
# preserved. The file holds no secrets, so there is nothing to
# regenerate.
vert_seed_env_file() {
  if [[ -s "$VERT_ENV_FILE" ]]; then
    msg_info "Existing ${VERT_ENV_FILE} preserved"
    return 0
  fi
  (
    umask 077
    {
      printf 'VERT_HOST=%s\n' "$VERT_HOST"
      printf 'VERT_PORT=%s\n' "$VERT_PORT"
      printf 'VERT_VAR=%s\n' "$VERT_VAR_DIR"
    } >"$VERT_ENV_FILE"
  )
  chmod 600 "$VERT_ENV_FILE"
  msg_ok "Seeded ${VERT_ENV_FILE} (mode 0600)"
}

msg_info "Seeding Vert service environment"
vert_seed_env_file

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/vert.service
[Unit]
Description=Vert browser-based file converter static site (served by nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${VERT_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/vert
WorkingDirectory=/opt/vert
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q vert
systemctl restart vert
msg_ok "Created Service"

msg_info "Waiting for Vert site probe"
if ! vert_wait_for_site; then
  msg_error "Vert did not pass the GET / probe within 120 seconds on $(vert_env_host):$(vert_env_port). Check: journalctl -u vert"
  exit 1
fi
msg_ok "Vert site probe passed"

case "$(vert_env_host)" in
127.* | localhost)
  msg_info "Note: Vert binds loopback ($(vert_env_host):$(vert_env_port)) in plain HTTP. For LAN or public use set VERT_HOST/VERT_PORT in ${VERT_ENV_FILE}, put a TLS reverse proxy in front (nginx here has no TLS listener configured), and restart: systemctl restart vert. The PWA service worker and cross-origin isolated conversion paths require HTTPS or a loopback origin."
  ;;
*)
  msg_info "Warning: Vert binds $(vert_env_host):$(vert_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. The PWA service worker and cross-origin isolated conversion paths require HTTPS or a loopback origin."
  ;;
esac
msg_info "Note: there is no database, account system, or server-side state: conversions run in the browser and settings/cache live in the browser. Build-time configuration is baked into the package: analytics and Stripe donations are disabled; server-side video conversion defaults to upstream's official vertd at vertd.vert.sh (Settings > VERTD instance URL can point at a self-hosted vertd instead), and the About page may fetch contributor data from api.github.com. Changing baked configuration requires rebuilding the tap package."

motd_ssh
customize
cleanup_lxc
