#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mermaid-js/mermaid-live-editor

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Mermaid Live Editor settings. All values can be preset for
# unattended installs.
#   MERMAID_LIVE_EDITOR_VERSION  Tap package version (default:
#                       2.0.67.20261210152954-gitccd5ad2, the version
#                       pinned by the homebrew-tap formula and
#                       pkg/packages.json; "latest" resolves from the
#                       tap manifest)
#   MERMAID_LIVE_EDITOR_HOST  Listen address written to the env file
#                       (default: var_mermaid_live_editor_host from
#                       the ct script, else 127.0.0.1, the tap formula
#                       service bind. Set 0.0.0.0 or a LAN address only
#                       behind a TLS reverse proxy: nginx serves plain
#                       HTTP here.)
#   MERMAID_LIVE_EDITOR_PORT  Listen port (default:
#                       var_mermaid_live_editor_port from the ct script,
#                       else 18029, the tap registry port; upstream
#                       Docker serves the same static site on 8080)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package mermaid-live-editor-latest rolling
#                       release, or mermaid-live-editor-<version> when
#                       a version is pinned)
# Mermaid Live Editor is the self-hostable editor app from the
# mermaid-js project (not the mermaid core diagramming library or its
# mmdc CLI, which homebrew-core already ships as mermaid-cli): a purely
# static SvelteKit site that upstream builds with pnpm build and serves
# with nginx (index.html fallback for client-side routes). The tap
# package is a text-only keg: a self-locating launcher plus the built
# static site and an nginx mime-types copy; it renders an nginx config
# (loopback bind, try_files fallback) under the var run tree at every
# launch and execs nginx in the foreground. Node/pnpm are build-only
# in the formula and are NOT needed at runtime here; nginx is the sole
# runtime dependency. The standalone relocation rewrites the baked
# nginx path to the name nginx resolved from PATH, so this installer
# provisions nginx on the host via apt (there is no core helper for a
# host nginx; apt is the repo precedent phanpy uses for the same
# contract). Editing and preview render entirely in the browser and
# share links encode the diagram in the URL, so there is no database,
# account system, or server-side state. Build-time baked integrations
# (renderer and Kroki export URLs, Mermaid Chart promo links,
# analytics disabled) cannot be changed at runtime without rebuilding
# the tap package; they are contacted only when a user picks those
# export actions.
MERMAID_LIVE_EDITOR_VERSION="${MERMAID_LIVE_EDITOR_VERSION:-2.0.67.20261210152954-gitccd5ad2}"
MERMAID_LIVE_EDITOR_HOST="${MERMAID_LIVE_EDITOR_HOST:-${var_mermaid_live_editor_host:-127.0.0.1}}"
MERMAID_LIVE_EDITOR_PORT="${MERMAID_LIVE_EDITOR_PORT:-${var_mermaid_live_editor_port:-18029}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The launcher
# default var tree is <package>/var/mermaid-live-editor inside the
# version directory, which a tap update would orphan;
# MERMAID_LIVE_EDITOR_VAR in the env file pins this stable path
# instead (the launcher renders its nginx runtime tree under
# $MERMAID_LIVE_EDITOR_VAR/run/nginx at every launch).
MERMAID_LIVE_EDITOR_VAR_DIR="/opt/mermaid-live-editor/var/mermaid-live-editor"
MERMAID_LIVE_EDITOR_ENV_FILE="/opt/mermaid-live-editor/mermaid-live-editor.env"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
mermaid_live_editor_host_valid() {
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

mermaid_live_editor_port_valid() {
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

if ! mermaid_live_editor_port_valid MERMAID_LIVE_EDITOR_PORT "$MERMAID_LIVE_EDITOR_PORT"; then
  exit 1
fi
if ! mermaid_live_editor_host_valid "$MERMAID_LIVE_EDITOR_HOST"; then
  msg_error "Invalid MERMAID_LIVE_EDITOR_HOST value: $MERMAID_LIVE_EDITOR_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MERMAID_LIVE_EDITOR_VERSION" != "latest" ]]; then
  if [[ ! "$MERMAID_LIVE_EDITOR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MERMAID_LIVE_EDITOR_VERSION" == *".."* ]]; then
    msg_error "Invalid MERMAID_LIVE_EDITOR_VERSION value: $MERMAID_LIVE_EDITOR_VERSION"
    exit 1
  fi
fi

# Read one KEY from the per-service env file. Callers pass only the
# fixed key names below; the file holds no secrets.
mermaid_live_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MERMAID_LIVE_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

mermaid_live_editor_env_port() {
  local port=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    port="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MERMAID_LIVE_EDITOR_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MERMAID_LIVE_EDITOR_PORT"
  fi
  printf '%s\n' "$port"
}

mermaid_live_editor_env_host() {
  local host=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    host="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MERMAID_LIVE_EDITOR_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mermaid_live_editor_probe_host() {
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
mermaid_live_editor_wait_for_site() {
  local probe_host port deadline code probe_url
  probe_host="$(mermaid_live_editor_probe_host "$(mermaid_live_editor_env_host)")"
  port="$(mermaid_live_editor_env_port)"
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
# releases (mermaid-live-editor-latest / mermaid-live-editor-<version>,
# both with --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$MERMAID_LIVE_EDITOR_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mermaid-live-editor-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mermaid-live-editor-${MERMAID_LIVE_EDITOR_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Mermaid Live Editor from the homebrew-tap standalone release"
if ! tap_pkg_install mermaid-live-editor "$MERMAID_LIVE_EDITOR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of mermaid-live-editor failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=mermaid-live-editor); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/mermaid-live-editor/current/bin/mermaid-live-editor ]]; then
  msg_error "Tap package activated but /opt/mermaid-live-editor/current/bin/mermaid-live-editor is missing or not executable."
  exit 1
fi
ln -sf /opt/mermaid-live-editor/current/bin/mermaid-live-editor /usr/local/bin/mermaid-live-editor
msg_ok "Installed Mermaid Live Editor from the tap ($(mermaid-live-editor --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Mermaid Live Editor state directory"
mkdir -p "$MERMAID_LIVE_EDITOR_VAR_DIR"
chmod 700 "$MERMAID_LIVE_EDITOR_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Mermaid Live Editor service environment"
if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
  # Preserve operator edits to bind/port/var across reinstalls; the
  # file holds no secrets, so there is nothing to regenerate.
  msg_info "Existing ${MERMAID_LIVE_EDITOR_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'MERMAID_LIVE_EDITOR_HOST=%s\n' "$MERMAID_LIVE_EDITOR_HOST"
      printf 'MERMAID_LIVE_EDITOR_PORT=%s\n' "$MERMAID_LIVE_EDITOR_PORT"
      printf 'MERMAID_LIVE_EDITOR_VAR=%s\n' "$MERMAID_LIVE_EDITOR_VAR_DIR"
    } >"$MERMAID_LIVE_EDITOR_ENV_FILE"
  )
  msg_ok "Seeded ${MERMAID_LIVE_EDITOR_ENV_FILE} (mode 0600)"
fi
chmod 600 "$MERMAID_LIVE_EDITOR_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/mermaid-live-editor.service
[Unit]
Description=Mermaid Live Editor static diagram editor (served by nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${MERMAID_LIVE_EDITOR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/mermaid-live-editor
WorkingDirectory=/opt/mermaid-live-editor
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q mermaid-live-editor
systemctl restart mermaid-live-editor
msg_ok "Created Service"

msg_info "Waiting for Mermaid Live Editor site probe"
if ! mermaid_live_editor_wait_for_site; then
  msg_error "Mermaid Live Editor did not pass the GET / probe within 120 seconds on $(mermaid_live_editor_env_host):$(mermaid_live_editor_env_port). Check: journalctl -u mermaid-live-editor"
  exit 1
fi
msg_ok "Mermaid Live Editor site probe passed"

case "$(mermaid_live_editor_env_host)" in
127.* | localhost)
  msg_info "Note: Mermaid Live Editor binds loopback ($(mermaid_live_editor_env_host):$(mermaid_live_editor_env_port)) in plain HTTP. For LAN or public use set MERMAID_LIVE_EDITOR_HOST/MERMAID_LIVE_EDITOR_PORT in ${MERMAID_LIVE_EDITOR_ENV_FILE}, put a TLS reverse proxy in front (nginx here has no TLS listener configured), and restart: systemctl restart mermaid-live-editor."
  ;;
*)
  msg_info "Warning: Mermaid Live Editor binds $(mermaid_live_editor_env_host):$(mermaid_live_editor_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. The service worker and install prompts only appear over HTTPS."
  ;;
esac
msg_info "Note: there is no database, account system, or server-side state: editing and preview render entirely in the browser, and share links encode the diagram in the URL itself. The PNG/SVG and Kroki export actions contact the third-party renderer and Kroki services baked into the package at build time only when a user picks those actions; changing baked build-time configuration requires rebuilding the tap package."

motd_ssh
customize
cleanup_lxc
