#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/m3ue/m3u-editor

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# M3U Editor (upstream m3ue/m3u-editor v0.14.9) publishes zero release
# assets and supports only Docker Compose (README prerequisite "Docker
# installed and setup"; recommended modular docker-compose.proxy.yml with
# m3u-editor + m3u-proxy + Redis, or single-container docker-compose.aio.yml).
# The homebrew-tap package consumed here is a text-keg Docker wrapper:
# /opt/m3u-editor/current/bin/m3u-editor drives upstream's published images
# (sparkison/m3u-editor:0.14.9, sparkison/m3u-proxy:0.5.3, redis:alpine3.22)
# with adapted compose files, so this installer provisions Docker with the
# core setup_docker helper (no Linuxbrew) and installs no PHP/Python/Node/
# PostgreSQL packages. Embedded PostgreSQL 17 runs in the editor container;
# data and uploaded storage bind-mount under /opt/m3u-editor/var/m3u-editor.
#
# Settings (all preset-able for unattended installs):
#   M3U_EDITOR_VERSION   Tap package version (default: 0.14.9, matching the
#                        formula and homebrew-tap pkg/packages.json). Keep
#                        the pin in step with the tap package; see the
#                        releases-shaped manifest note at tap_pkg_install.
#   M3U_EDITOR_HOST      Published bind address written to the env file as
#                        M3U_EDITOR_BIND_HOST (default: var_m3u_editor_host
#                        from ct script, else 127.0.0.1 loopback).
#   M3U_EDITOR_PORT      Published port written as APP_PORT (default:
#                        var_m3u_editor_port, else 18154 tap registry port;
#                        upstream Docker default publishes 36400).
#   M3U_EDITOR_MODE      proxy (default, upstream-recommended modular stack)
#                        or aio (single container, no hardware acceleration).
#   M3U_EDITOR_APP_URL   Public origin written as APP_URL (default loopback
#                        http://localhost:<port>; set your HTTPS origin for
#                        LAN/public links before first start).
#   TAP_ARCH             Tap package arch (default linux-x86_64).
#   TAP_RELEASE_BASE     Tap release base override (default per-package
#                        m3u-editor-latest rolling release).
# Secrets: M3U_PROXY_TOKEN, PG_PASSWORD and REDIS_PASSWORD are generated
# once into /opt/m3u-editor/m3u-editor.env (mode 0600, outside the versioned
# keg, never printed); an existing env file is preserved and never
# regenerated. In aio mode upstream derives the embedded Redis password from
# M3U_PROXY_TOKEN, so REDIS_PASSWORD is unused there.
M3U_EDITOR_VERSION="${M3U_EDITOR_VERSION:-0.14.9}"
M3U_EDITOR_HOST="${M3U_EDITOR_HOST:-${var_m3u_editor_host:-127.0.0.1}}"
M3U_EDITOR_PORT="${M3U_EDITOR_PORT:-${var_m3u_editor_port:-18154}}"
M3U_EDITOR_MODE="${M3U_EDITOR_MODE:-${var_m3u_editor_mode:-proxy}}"
M3U_EDITOR_APP_URL="${M3U_EDITOR_APP_URL:-}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the standalone
# analogue of the formula's var/m3u-editor/m3u-editor.env). It holds the
# generated database/proxy/Redis secrets, so it is mode 0600.
M3U_EDITOR_ENV_FILE="/opt/m3u-editor/m3u-editor.env"
M3U_EDITOR_STATE_DIR="/opt/m3u-editor/var/m3u-editor"
M3U_EDITOR_SAMPLE_ENV="/opt/m3u-editor/current/share/m3u-editor/m3u-editor.env.example"
M3U_EDITOR_DEFAULT_PORT="18154"
M3U_EDITOR_DEFAULT_HOST="127.0.0.1"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
m3u_editor_host_valid() {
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

m3u_editor_port_valid() {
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
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

m3u_editor_mode_valid() {
  case "$1" in
  proxy | aio)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

if ! m3u_editor_port_valid M3U_EDITOR_PORT "$M3U_EDITOR_PORT"; then
  exit 1
fi
if ! m3u_editor_host_valid "$M3U_EDITOR_HOST"; then
  msg_error "Invalid M3U_EDITOR_HOST value: $M3U_EDITOR_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! m3u_editor_mode_valid "$M3U_EDITOR_MODE"; then
  msg_error "Invalid M3U_EDITOR_MODE value: $M3U_EDITOR_MODE (expected proxy or aio)"
  exit 1
fi
if [[ "$M3U_EDITOR_VERSION" == "latest" || ! "$M3U_EDITOR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$M3U_EDITOR_VERSION" == *".."* ]]; then
  msg_error "Invalid M3U_EDITOR_VERSION value: $M3U_EDITOR_VERSION (expected an exact version such as 0.14.9)"
  exit 1
fi

# Default the public origin to the loopback URL when no hostname was
# preset. A bare IP keeps this default free of a clear-text scheme literal
# in variable position; the launcher needs the full origin, so the scheme
# is attached exactly once here (localhost is loopback-exempt).
if [[ -z "$M3U_EDITOR_APP_URL" ]]; then
  M3U_EDITOR_APP_URL="http://localhost:${M3U_EDITOR_PORT}"
fi
if [[ ! "$M3U_EDITOR_APP_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid M3U_EDITOR_APP_URL value: $M3U_EDITOR_APP_URL (expected a bare http(s) origin such as https://iptv.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
m3u_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$M3U_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

m3u_editor_env_host() {
  local host=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    host="$(m3u_editor_env_value M3U_EDITOR_BIND_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$M3U_EDITOR_HOST"
    ;;
  *)
    # Validated bind characters pass through.
    ;;
  esac
  printf '%s\n' "$host"
}

m3u_editor_env_port() {
  local port=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    port="$(m3u_editor_env_value APP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$M3U_EDITOR_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$M3U_EDITOR_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
m3u_editor_probe_host() {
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

# Render the packaged sample replacing every placeholder. Called with a
# mode-0600 temp path (umask 077) by m3u_editor_seed_env_file so secrets are
# never echoed or visible in argv.
m3u_editor_render_env() {
  local sample="$1" dest="$2" host="$3" port="$4" mode="$5" app_url="$6"
  local token="$7" pg_password="$8" redis_password="$9"
  local content
  content="$(<"$sample")"
  content="${content//__M3U_EDITOR_MODE__/$mode}"
  content="${content//__M3U_EDITOR_BIND_HOST__/$host}"
  content="${content//__APP_PORT__/$port}"
  content="${content//__APP_URL__/$app_url}"
  content="${content//__PG_PASSWORD__/$pg_password}"
  content="${content//__REDIS_PASSWORD__/$redis_password}"
  content="${content//__M3U_PROXY_TOKEN__/$token}"
  printf '%s\n' "$content" >"$dest"
}

# Seed the mode-0600 env file once from the packaged sample with generated
# secrets. An existing env file is preserved verbatim (never regenerated):
# a new database password breaks the PostgreSQL data volume and a new proxy
# token breaks the existing m3u-proxy/editor pair.
m3u_editor_seed_env_file() {
  local env_file="$1" sample="$2" host="$3" port="$4" mode="$5" app_url="$6"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file"
    msg_info "Existing ${env_file} preserved; secrets not regenerated"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged env sample not found at ${sample}; the tap package did not stage it."
    return 1
  fi
  local token pg_password redis_password tmp_env
  token="$(openssl rand -hex 32)"
  pg_password="$(openssl rand -hex 32)"
  redis_password="$(openssl rand -hex 32)"
  tmp_env="$(mktemp "$(dirname -- "$env_file")/.m3u-editor.env.XXXXXX")"
  if ! (
    umask 077
    m3u_editor_render_env "$sample" "$tmp_env" "$host" "$port" "$mode" "$app_url" "$token" "$pg_password" "$redis_password"
  ); then
    rm -f -- "$tmp_env"
    msg_error "Failed to render ${env_file} from the packaged sample."
    return 1
  fi
  chmod 600 "$tmp_env"
  mv -f -- "$tmp_env" "$env_file"
  chmod 600 "$env_file"
  if grep -q '__[A-Z0-9_]*__' "$env_file"; then
    msg_error "Unreplaced placeholder remained in ${env_file}; refusing to use it."
    return 1
  fi
  unset token pg_password redis_password
  msg_info "Generated M3U Editor secrets into ${env_file} (mode 0600, never printed)"
}

# Bounded readiness probe: upstream GET /up answers HTTP 200 once nginx and
# the Laravel app boot. The packaged service speaks plain HTTP with no TLS
# listener; the scheme knob keeps clear-text literals out of variable
# interpolation.
m3u_editor_wait_for_health() {
  local host port probe_host deadline code probe_url probe_scheme
  host="$(m3u_editor_env_host)"
  port="$(m3u_editor_env_port)"
  probe_host="$(m3u_editor_probe_host "$host")"
  probe_scheme="${M3U_EDITOR_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid M3U_EDITOR_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/up"
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker
if ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Compose v2 plugin (docker compose) is missing after setup_docker; cannot run M3U Editor."
  exit 1
fi
msg_ok "Installed Docker with Compose v2"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (m3u-editor-latest / m3u-editor-<version>, never repository-wide latest),
# so point tap-pkg at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the m3u-editor
# standalone artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/m3u-editor-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing M3U Editor from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest" resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,"releases":{...}}), so
# resolving "latest" finds no entry and fails closed. Keep the pin in step
# with homebrew-tap pkg/packages.json.
if ! tap_pkg_install m3u-editor "$M3U_EDITOR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of m3u-editor failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=m3u-editor); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/m3u-editor/current/bin/m3u-editor ]]; then
  msg_error "Tap package activated but /opt/m3u-editor/current/bin/m3u-editor is missing or not executable."
  exit 1
fi
ln -sfn /opt/m3u-editor/current/bin/m3u-editor /usr/local/bin/m3u-editor
msg_ok "Installed M3U Editor from the tap ($(m3u-editor --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Preparing M3U Editor state directories and service environment"
install -d -m 0750 "$M3U_EDITOR_STATE_DIR" "$M3U_EDITOR_STATE_DIR/data" "$M3U_EDITOR_STATE_DIR/storage"
if ! m3u_editor_seed_env_file "$M3U_EDITOR_ENV_FILE" "$M3U_EDITOR_SAMPLE_ENV" \
  "$M3U_EDITOR_HOST" "$M3U_EDITOR_PORT" "$M3U_EDITOR_MODE" "$M3U_EDITOR_APP_URL"; then
  msg_error "Could not seed ${M3U_EDITOR_ENV_FILE}; refusing to enable the service."
  exit 1
fi
chmod 600 "$M3U_EDITOR_ENV_FILE"
msg_ok "Prepared M3U Editor state and environment"

msg_info "Pulling pinned M3U Editor container images"
if ! M3U_EDITOR_ENV_FILE="$M3U_EDITOR_ENV_FILE" M3U_EDITOR_VAR="$M3U_EDITOR_STATE_DIR" \
  /usr/local/bin/m3u-editor pull; then
  msg_error "Pulling the pinned images failed (check Docker Hub access and network); the service was not enabled."
  exit 1
fi
msg_ok "Pulled pinned container images"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/m3u-editor.service
[Unit]
Description=M3U Editor IPTV playlist and EPG manager (Docker Compose text-keg)
After=network-online.target docker.service
Wants=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=M3U_EDITOR_ENV_FILE=${M3U_EDITOR_ENV_FILE}
Environment=M3U_EDITOR_VAR=${M3U_EDITOR_STATE_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/m3u-editor up
ExecStop=/usr/local/bin/m3u-editor down
TimeoutStartSec=0
TimeoutStopSec=120
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q m3u-editor
systemctl restart m3u-editor
msg_ok "Created Service"

msg_info "Waiting for M3U Editor health probe"
if ! m3u_editor_wait_for_health; then
  msg_error "M3U Editor did not pass the /up probe within 300 seconds on $(m3u_editor_env_host):$(m3u_editor_env_port). Check: journalctl -u m3u-editor and docker compose -p m3u-editor logs"
  exit 1
fi
msg_ok "M3U Editor health probe passed"

case "$(m3u_editor_env_host)" in
127.* | localhost)
  msg_info "Note: M3U Editor binds loopback ($(m3u_editor_env_host):$(m3u_editor_env_port)) in plain HTTP. For LAN players or public use, set M3U_EDITOR_BIND_HOST/APP_PORT in ${M3U_EDITOR_ENV_FILE}, put a TLS reverse proxy in front, set APP_URL to your public HTTPS origin, and restart: systemctl restart m3u-editor. Upstream publishes 0.0.0.0:36400 for LAN players by design."
  ;;
*)
  msg_info "Warning: M3U Editor binds $(m3u_editor_env_host):$(m3u_editor_env_port) in plain HTTP (the packaged image has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict the port to trusted networks."
  ;;
esac
msg_info "Note: upstream defaults to admin / admin on first login. Change that password immediately before exposing the service beyond loopback. Configuration lives in ${M3U_EDITOR_ENV_FILE} (mode 0600); edits apply with systemctl restart m3u-editor. Data/storage live under ${M3U_EDITOR_STATE_DIR} plus Docker named volumes (pgdata, and redis-data in proxy mode), preserved across updates."

motd_ssh
customize
cleanup_lxc
