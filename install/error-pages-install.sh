#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tarampampam/error-pages

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# error-pages settings. All values can be preset for unattended installs.
#   ERROR_PAGES_VERSION  Tap package version (default: 4.2.8, the version
#                        pinned by homebrew-tap pkg/packages.json)
#   ERROR_PAGES_ADDR     Listen address written to the env file (default:
#                        var_error_pages_addr from the ct script, else
#                        127.0.0.1, the tap formula service bind. It must
#                        be an IP literal: upstream validates the address
#                        and rejects host names)
#   ERROR_PAGES_PORT     Listen port (default: var_error_pages_port from
#                        the ct script, else 18043, the tap registry port)
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the only
#                        arch the standalone pipeline publishes for this
#                        package)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package error-pages-latest rolling release)
# error-pages (tarampampam/error-pages) is a tiny zero-dependency Go HTTP
# server plus a static-page generator. Both binaries come from the same
# upstream module; every built-in template is embedded in the binary, so
# there is no database, no config file and no server-side state to seed.
# The service is a plain-HTTP *backend*: it binds loopback and an
# operator's TLS reverse proxy fronts it (a catch-all route or its
# error_page target). Upstream's default response mode answers HTTP 200
# with the rendered error body so an intercepting proxy can substitute
# only the body; SEND_SAME_HTTP_CODE=true makes it return the rendered
# status code itself when it is the direct backend.
ERROR_PAGES_VERSION="${ERROR_PAGES_VERSION:-4.2.8}"
ERROR_PAGES_ADDR="${ERROR_PAGES_ADDR:-${var_error_pages_addr:-127.0.0.1}}"
ERROR_PAGES_PORT="${ERROR_PAGES_PORT:-${var_error_pages_port:-18043}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable paths outside the versioned tap keg. A tap update swaps
# /opt/error-pages/current, so anything an operator edits must live
# beside it, never under versions/<version>-<arch>/.
ERROR_PAGES_DIR="/opt/error-pages"
ERROR_PAGES_ENV_FILE="${ERROR_PAGES_DIR}/error-pages.env"
ERROR_PAGES_TEMPLATE_DIR="${ERROR_PAGES_DIR}/templates"
ERROR_PAGES_STATIC_DIR="${ERROR_PAGES_DIR}/static"

# Upstream parses the listen address with net.ParseIP, so accept only an
# IPv4 dotted quad or an IPv6 literal (hex digits, colons, dots).
case "$ERROR_PAGES_ADDR" in
'' | *[!0-9A-Fa-f:.]*)
  msg_error "Invalid ERROR_PAGES_ADDR value: $ERROR_PAGES_ADDR (expected an IP literal such as 127.0.0.1; upstream rejects host names)"
  exit 1
  ;;
*)
  # An IP-literal-shaped value passes; upstream validates it again at start.
  ;;
esac
case "$ERROR_PAGES_PORT" in
'' | *[!0-9]*)
  msg_error "Invalid ERROR_PAGES_PORT value: $ERROR_PAGES_PORT"
  exit 1
  ;;
*)
  # All-digit port; the range check below applies.
  ;;
esac
if ((ERROR_PAGES_PORT < 1 || ERROR_PAGES_PORT > 65535)); then
  msg_error "ERROR_PAGES_PORT out of range (1-65535): $ERROR_PAGES_PORT"
  exit 1
fi
if [[ ! "$ERROR_PAGES_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ || "$ERROR_PAGES_VERSION" == *".."* ]]; then
  msg_error "Invalid ERROR_PAGES_VERSION value: $ERROR_PAGES_VERSION"
  exit 1
fi

# Read one KEY from the per-service env file without printing it.
# Callers pass only the fixed key names below.
error_pages_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ERROR_PAGES_ENV_FILE" 2>/dev/null | tail -n 1
}

# HTTP_ADDR/HTTP_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
error_pages_env_addr() {
  local addr=""
  if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
    addr="$(error_pages_env_value HTTP_ADDR)"
  fi
  case "$addr" in
  '' | *[!0-9A-Fa-f:.]*)
    addr="$ERROR_PAGES_ADDR"
    ;;
  *)
    # IP-literal-shaped value passes through unchanged.
    ;;
  esac
  printf '%s\n' "$addr"
}

error_pages_env_port() {
  local port=""
  if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
    port="$(error_pages_env_value HTTP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$ERROR_PAGES_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ERROR_PAGES_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
error_pages_probe_host() {
  local addr="$1"
  case "$addr" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$addr"
    ;;
  esac
}

# Bounded health probe: GET /healthz answers HTTP 200 with the body "OK"
# once the server is serving. That is exactly what the tap formula's own
# test asserts -- assert_equal "OK", health.strip -- so the probe checks
# both the status and the body instead of assuming a bare 200. GET /
# deliberately renders the 404 error page, so / is never the probe here,
# and nothing pretends it returned 200.
error_pages_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == "OK" ]]
}

error_pages_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(error_pages_probe_host "$(error_pages_env_addr)")"
  port="$(error_pages_env_port)"
  probe_url="http://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if error_pages_health_once "$probe_url"; then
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
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates a per-package rolling release
# (error-pages-latest, never the repository-wide latest) that carries the
# pinned 4.2.8 artifact; there is no per-version tag to point at. Point
# the helper there unless the operator preset TAP_RELEASE_BASE (tap-pkg
# keeps a preset value).
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/error-pages-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Error Pages from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"4.2.8":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install error-pages "$ERROR_PAGES_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of error-pages failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=error-pages); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/error-pages/current/bin/error-pages ]]; then
  msg_error "Tap package activated but /opt/error-pages/current/bin/error-pages is missing or not executable."
  exit 1
fi
if [[ ! -x /opt/error-pages/current/bin/error-pages-builder ]]; then
  msg_error "Tap package activated but /opt/error-pages/current/bin/error-pages-builder is missing or not executable."
  exit 1
fi
ln -sf /opt/error-pages/current/bin/error-pages /usr/local/bin/error-pages
ln -sf /opt/error-pages/current/bin/error-pages-builder /usr/local/bin/error-pages-builder
msg_ok "Installed Error Pages from the tap ($(error-pages --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating operator directories"
# Custom templates and generated static pages live beside the current
# symlink, never inside the versioned keg: a tap update swaps current
# and would otherwise discard operator edits.
mkdir -p "$ERROR_PAGES_TEMPLATE_DIR" "$ERROR_PAGES_STATIC_DIR"
chmod 755 "$ERROR_PAGES_TEMPLATE_DIR" "$ERROR_PAGES_STATIC_DIR"
msg_ok "Created ${ERROR_PAGES_TEMPLATE_DIR} and ${ERROR_PAGES_STATIC_DIR}"

msg_info "Seeding Error Pages service environment"
if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
  # Preserve operator edits across reinstalls; the file holds bind and
  # behaviour settings, no secrets, so there is nothing to regenerate.
  msg_info "Existing ${ERROR_PAGES_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# error-pages service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart error-pages\n'
      printf '# Upstream default bind is 0.0.0.0:8080; loopback + the tap port here.\n'
      printf 'HTTP_ADDR=%s\n' "$ERROR_PAGES_ADDR"
      printf 'HTTP_PORT=%s\n' "$ERROR_PAGES_PORT"
      printf '# Behaviour, all optional (uncomment one KEY=value per line):\n'
      printf '# DEFAULT_ERROR_PAGE=404\n'
      printf '# TEMPLATE_NAME=app-down\n'
      printf '# ROTATION_MODE=disabled\n'
      printf '# SEND_SAME_HTTP_CODE=true\n'
      printf '# HTML_TEMPLATE=%s/404.html\n' "$ERROR_PAGES_TEMPLATE_DIR"
      printf '# JSON_TEMPLATE=%s/404.json\n' "$ERROR_PAGES_TEMPLATE_DIR"
      printf '# XML_TEMPLATE=%s/404.xml\n' "$ERROR_PAGES_TEMPLATE_DIR"
      printf '# PLAINTEXT_TEMPLATE=%s/404.txt\n' "$ERROR_PAGES_TEMPLATE_DIR"
    } >"$ERROR_PAGES_ENV_FILE"
  )
  msg_ok "Seeded ${ERROR_PAGES_ENV_FILE} (mode 0600)"
fi
chmod 600 "$ERROR_PAGES_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/error-pages.service
[Unit]
Description=error-pages HTTP error page server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ERROR_PAGES_ENV_FILE}
ExecStart=/usr/local/bin/error-pages
WorkingDirectory=${ERROR_PAGES_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q error-pages
systemctl restart error-pages
msg_ok "Created Service"

msg_info "Waiting for Error Pages health probe"
if ! error_pages_wait_for_health; then
  msg_error "Error Pages did not pass the /healthz probe within 120 seconds on $(error_pages_env_addr):$(error_pages_env_port). Check: journalctl -u error-pages"
  exit 1
fi
msg_ok "Error Pages health probe passed"

case "$(error_pages_env_addr)" in
127.* | ::1)
  msg_info "Note: the server binds loopback ($(error_pages_env_addr):$(error_pages_env_port)) in plain HTTP. It is a backend for your own TLS reverse proxy: point the proxy's catch-all route or error_page target at 127.0.0.1:$(error_pages_env_port). Do not expose the plain-HTTP port raw to the internet."
  ;;
*)
  msg_info "Warning: the server binds $(error_pages_env_addr):$(error_pages_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: every built-in template is embedded in the binary, so there are no template files to keep in sync and no database or server-side state. To customise, drop a template file in ${ERROR_PAGES_TEMPLATE_DIR} (outside the versioned tap keg, so updates never clobber it) and set HTML_TEMPLATE / JSON_TEMPLATE / XML_TEMPLATE / PLAINTEXT_TEMPLATE in ${ERROR_PAGES_ENV_FILE}, then: systemctl restart error-pages"
msg_info "Note: upstream's default response mode answers HTTP 200 with the rendered error body, so an intercepting reverse proxy sends the real status itself. When error-pages is the direct backend, set SEND_SAME_HTTP_CODE=true in ${ERROR_PAGES_ENV_FILE} so it returns the rendered status code. The static generator is available as: error-pages-builder --out ${ERROR_PAGES_STATIC_DIR} --index"

motd_ssh
customize
cleanup_lxc
