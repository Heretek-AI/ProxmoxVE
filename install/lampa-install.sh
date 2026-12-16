#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/yumata/lampa

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Lampa settings. All values can be preset for unattended installs.
#   LAMPA_VERSION  Tap package version (default:
#                  3.5.3.20261213070401-gita299315, the version pinned
#                  by the homebrew-tap formula and pkg/packages.json).
#                  Must be an exact version: "latest" is rejected because
#                  the per-package tap release ships a releases-shaped
#                  manifest and tap_pkg_install latest resolution expects
#                  a packages-shaped one and fails closed.
#   LAMPA_HOST     Listen address written to the env file (default:
#                  var_lampa_host from the ct script, else 127.0.0.1,
#                  the tap formula service bind. Set 0.0.0.0 or a LAN
#                  address only behind a TLS reverse proxy: nginx serves
#                  plain HTTP here.)
#   LAMPA_PORT     Listen port (default: var_lampa_port from the ct
#                  script, else 18064, the tap registry port; upstream's
#                  Docker image listens on all interfaces port 8080)
#   TAP_ARCH       Tap package arch (default: linux-x86_64, the only
#                  arch the standalone pipeline publishes for this
#                  package)
#   TAP_RELEASE_BASE  Tap release base override (default: the
#                  per-package lampa-latest rolling release)
# Lampa (yumata/lampa, sources in yumata/lampa-source) is a pure static
# web client: upstream publishes the built site in the yumata/lampa repo
# and its Docker image serves that tree with httpd on port 8080. The tap
# package is a text-only keg: a self-locating launcher plus the static
# site staged under libexec/site (index.html/app.min.js, nginx mime types);
# the launcher renders an nginx config (index.html fallback) under the var
# run tree at every launch and execs nginx in the foreground. The
# standalone relocation rewrites the baked nginx path to "nginx" from
# PATH, so this installer provisions nginx on the host via apt (phanpy/
# mermaid-live-editor precedent). Honest scope: there is no Lampa backend
# in this package. Catalog data and playback run in the browser against
# third-party sources (by default the public CUB API cub.best/cub.black)
# and any plugins or optional Lampac backend URL configured in the app
# (Lampac is a separate .NET app, yumata/lampac or lampac-nextgen/lampac,
# not packaged here). Serving the frontend locally does not make content
# available offline, does not turn this host into a media library, and
# does not stop the browser from contacting those external sources;
# settings, profile, and bookmarks live in browser localStorage on each
# device, and only nginx access/error logs render on this host.
LAMPA_VERSION="${LAMPA_VERSION:-3.5.3.20261213070401-gita299315}"
LAMPA_HOST="${LAMPA_HOST:-${var_lampa_host:-127.0.0.1}}"
LAMPA_PORT="${LAMPA_PORT:-${var_lampa_port:-18064}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The launcher
# default var tree is <package>/var/lampa inside the version directory,
# which a tap update would orphan; LAMPA_VAR in the env file pins this
# stable path instead (the launcher renders its nginx runtime tree under
# $LAMPA_VAR/run/nginx at every launch).
LAMPA_VAR_DIR="/opt/lampa/var/lampa"
LAMPA_ENV_FILE="/opt/lampa/lampa.env"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
lampa_host_valid() {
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

lampa_port_valid() {
  local name="$1" port="$2" digits=""
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    digits="${port#"${port%%[!0]*}"}"
    ;;
  esac
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! lampa_port_valid LAMPA_PORT "$LAMPA_PORT"; then
  exit 1
fi
# Normalize a validated port to canonical decimal before it is seeded.
LAMPA_PORT="${LAMPA_PORT#"${LAMPA_PORT%%[!0]*}"}"
if ! lampa_host_valid "$LAMPA_HOST"; then
  msg_error "Invalid LAMPA_HOST value: $LAMPA_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$LAMPA_VERSION" == "latest" || ! "$LAMPA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$LAMPA_VERSION" == *".."* ]]; then
  msg_error "Invalid LAMPA_VERSION value: $LAMPA_VERSION (expected an exact version such as 3.5.3.20261213070401-gita299315)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
lampa_env_value() {
  local key="$1" raw
  raw="$(sed -n "s/^${key}=//p" "$LAMPA_ENV_FILE" 2>/dev/null | tail -n 1)"
  case "$raw" in
  \"*\")
    raw="${raw#\"}"
    raw="${raw%\"}"
    ;;
  \'*\')
    raw="${raw#\'}"
    raw="${raw%\'}"
    ;;
  *) ;;
  esac
  printf '%s\n' "$raw"
}

lampa_env_port() {
  local port="" digits=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    port="$(lampa_env_value LAMPA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="" ;;
  *) ;;
  esac
  digits="${port#"${port%%[!0]*}"}"
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    printf '%s\n' "$LAMPA_PORT"
    return 0
  fi
  printf '%s\n' "$digits"
}

lampa_env_host() {
  local host=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    host="$(lampa_env_value LAMPA_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$LAMPA_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
lampa_probe_host() {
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

# One bounded probe of the static site. nginx answers GET / with HTTP
# 200 and the pinned index.html contains the Lampa title once serving.
# The probe checks both the status and the body token.
lampa_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"Lampa"* ]]
}

lampa_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(lampa_probe_host "$(lampa_env_host)")"
  port="$(lampa_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if lampa_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the per-service env file once (mode 0600). An existing file is
# preserved so operator bind/var edits survive reinstalls; the file
# holds no secrets, so there is nothing to regenerate.
lampa_seed_env() {
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    chmod 600 "$LAMPA_ENV_FILE"
    msg_info "Existing ${LAMPA_ENV_FILE} preserved"
    return 0
  fi
  mkdir -p "$(dirname -- "$LAMPA_ENV_FILE")"
  (
    umask 077
    {
      printf 'LAMPA_HOST=%s\n' "$LAMPA_HOST"
      printf 'LAMPA_PORT=%s\n' "$LAMPA_PORT"
      printf 'LAMPA_VAR=%s\n' "$LAMPA_VAR_DIR"
    } >"$LAMPA_ENV_FILE"
  )
  chmod 600 "$LAMPA_ENV_FILE"
  msg_ok "Seeded ${LAMPA_ENV_FILE} (mode 0600)"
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
# releases (lampa-latest / lampa-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in
# tap-pkg.func never resolves to this package. Point the helper at the
# per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lampa-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Lampa from the homebrew-tap standalone release"
if ! tap_pkg_install lampa "$LAMPA_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of lampa failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=lampa); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/lampa/current/bin/lampa ]]; then
  msg_error "Tap package activated but /opt/lampa/current/bin/lampa is missing or not executable."
  exit 1
fi
ln -sf /opt/lampa/current/bin/lampa /usr/local/bin/lampa
msg_ok "Installed Lampa from the tap ($(lampa --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its nginx path. In the standalone package that is
# relocated to "nginx" from PATH; an absolute path that does not exist
# here means the package was not relocated for standalone hosts. Fail
# closed instead of writing a service that cannot start.
lampa_launcher_nginx="$(sed -n 's/^LAMPA_NGINX="\(.*\)"$/\1/p' "$(readlink -f /opt/lampa/current/bin/lampa)" | head -n 1)"
case "$lampa_launcher_nginx" in
/*)
  if [[ ! -x "$lampa_launcher_nginx" ]]; then
    msg_error "Lampa launcher points at nonexistent nginx runtime ${lampa_launcher_nginx}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
nginx | "")
  if [[ -z "$lampa_launcher_nginx" ]]; then
    msg_error "Lampa launcher is missing LAMPA_NGINX; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    msg_error "Lampa launcher nginx runtime 'nginx' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$lampa_launcher_nginx" >/dev/null 2>&1; then
    msg_error "Lampa launcher nginx runtime '${lampa_launcher_nginx}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset lampa_launcher_nginx

msg_info "Creating Lampa state directory"
mkdir -p "$LAMPA_VAR_DIR"
chmod 700 "$LAMPA_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Lampa service environment"
lampa_seed_env

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/lampa.service
[Unit]
Description=Lampa static web client (served by nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${LAMPA_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/lampa
WorkingDirectory=/opt/lampa
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q lampa
systemctl restart lampa
msg_ok "Created Service"

msg_info "Waiting for Lampa site probe"
if ! lampa_wait_for_health; then
  msg_error "Lampa did not pass the GET / probe within 180 seconds on $(lampa_env_host):$(lampa_env_port). Check: journalctl -u lampa"
  exit 1
fi
msg_ok "Lampa site probe passed"

case "$(lampa_env_host)" in
127.* | localhost)
  msg_info "Note: Lampa binds loopback ($(lampa_env_host):$(lampa_env_port)) in plain HTTP. For LAN or public use set LAMPA_HOST/LAMPA_PORT in ${LAMPA_ENV_FILE}, put a TLS reverse proxy in front (nginx here has no TLS listener configured), and restart: systemctl restart lampa."
  ;;
*)
  msg_info "Warning: Lampa binds $(lampa_env_host):$(lampa_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: Lampa is a pure static frontend with no backend, database, or server-side state. Catalog data and playback run in the browser against third-party sources (by default the public CUB API cub.best/cub.black) plus any plugins or optional Lampac backend you configure in the app (Lampac is a separate .NET app, yumata/lampac or lampac-nextgen/lampac, not packaged here). Serving it locally does not make content available offline and does not add a media library; settings, profile, and bookmarks live in browser localStorage on each device, and only nginx logs render on this host under /opt/lampa/var/lampa/run/nginx/logs."
msg_info "Note: the MSX entry /opt/lampa/current/libexec/site/msx/start.json is baked for the loopback bind http://127.0.0.1:18064/ (mirroring upstream's Docker build-arg substitution). Behind a reverse proxy -- or whenever LAMPA_HOST/LAMPA_PORT change the bind -- edit that file in the keg to the reachable origin if you use the MSX client."

motd_ssh
customize
cleanup_lxc
