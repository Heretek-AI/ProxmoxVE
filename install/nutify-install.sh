#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DartSteven/Nutify

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Nutify settings. All values can be preset for unattended installs.
#   NUTIFY_VERSION    Tap package version (default: 0.3.0, the
#                     version pinned by the homebrew-tap formula;
#                     "latest" resolves from the tap manifest.
#                     Note: the published nutify-latest manifest uses
#                     the per-package "releases" schema, which
#                     tap-pkg's latest resolution cannot read, so
#                     the pinned default is the working path)
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the
#                     only arch the standalone pipeline publishes
#                     for this package)
#   TAP_RELEASE_BASE  Tap release base override (default: the
#                     per-package nutify-latest rolling release, or
#                     nutify-<version> when a version is pinned)
# The tap package is the Flask + React web application only (the
# built frontend is served by Flask/Socket.IO). CPython 3.13 comes
# from the core setup_uv helper and is symlinked into /usr/local/bin
# as python3.13 (the packaged wheels are cp313 builds and the
# launcher refuses any other minor). The NUT client tools
# (upsc/upsmon/upsd/upsdrvctl) and msmtp come from apt (nut-client /
# msmtp): the standalone launcher and its generated settings_path
# template resolve both from PATH. SECRET_KEY is generated once
# (openssl rand -hex 32) into the mode-0600 per-service env file and
# is never regenerated over an existing env file: it encrypts
# provider credentials, so changing it invalidates stored secrets.
# State is seeded once on first start: the launcher copies the
# packaged app tree into $NUTIFY_VAR/app (with the tap loopback
# config) and rewrites the packaged settings files there; the
# SQLite database (instance/nutify.db.sqlite) and logs live under
# that tree. The installer pins NUTIFY_VAR to the stable
# /opt/nutify/var/nutify tree, which survives 'current' swaps;
# upgrades never overwrite the seeded tree.
NUTIFY_VERSION="${NUTIFY_VERSION:-0.3.0}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
NUTIFY_VAR_DIR="/opt/nutify/var/nutify"
NUTIFY_ENV_FILE="/opt/nutify/nutify.env"
NUTIFY_APP_SETTINGS="${NUTIFY_VAR_DIR}/app/config/settings.txt"

if [[ "$NUTIFY_VERSION" != "latest" && (! "$NUTIFY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$NUTIFY_VERSION" == *".."*) ]]; then
  msg_error "Invalid NUTIFY_VERSION value: $NUTIFY_VERSION"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
nutify_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$NUTIFY_ENV_FILE" 2>/dev/null | tail -n 1
}

# Loopback port from the seeded app config (operator-editable after
# install), falling back to the tap registry port 18039 when unset or
# malformed.
nutify_settings_port() {
  local port=""
  if [[ -s "$NUTIFY_APP_SETTINGS" ]]; then
    port="$(sed -n 's/^[[:space:]]*SERVER_PORT[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$NUTIFY_APP_SETTINGS" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18039"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18039"
  fi
  printf '%s\n' "$port"
}

# Bounded web probe: Nutify answers GET / with an HTTP 2xx/3xx once it
# is serving (the setup wizard may answer with a redirect to the
# first-run flow).
nutify_wait_for_web() {
  local port deadline code
  port="$(nutify_settings_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or the service failed).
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
  msmtp \
  nut-client \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.13 via uv"
PYTHON_VERSION="3.13" setup_uv
nutify_python_bin="$(uv python find 3.13 2>/dev/null || true)"
if [[ -z "$nutify_python_bin" || ! -x "$nutify_python_bin" ]]; then
  msg_error "CPython 3.13 not found after setup_uv (uv python find 3.13 returned: ${nutify_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.13 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$nutify_python_bin" /usr/local/bin/python3.13
unset nutify_python_bin
nutify_python_minor="$(python3.13 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$nutify_python_minor" != "3.13" ]]; then
  msg_error "Nutify requires CPython 3.13.x (found: ${nutify_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset nutify_python_minor
if ! command -v upsc >/dev/null 2>&1; then
  msg_error "upsc not found on PATH after apt install; the standalone package resolves the nut client tools from PATH."
  exit 1
fi
if ! command -v msmtp >/dev/null 2>&1; then
  msg_error "msmtp not found on PATH after apt install; the standalone package resolves it from PATH."
  exit 1
fi
msg_ok "Installed CPython 3.13 ($(python3.13 --version 2>/dev/null)), nut-client ($(upsc -V 2>&1 | head -n 1)) and msmtp ($(msmtp --version 2>&1 | head -n 1))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (nutify-latest / nutify-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$NUTIFY_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/nutify-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/nutify-${NUTIFY_VERSION}"
    # The pinned version is published under the rolling tag (the
    # version is not also published as its own release); point the
    # helper at the rolling release so the pin resolves there.
    if [[ "$NUTIFY_VERSION" == "0.3.0" ]]; then
      TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/nutify-latest"
    fi
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Nutify from the homebrew-tap standalone release"
if ! tap_pkg_install nutify "$NUTIFY_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of nutify failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=nutify); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/nutify/current/bin/nutify ]]; then
  msg_error "Tap package activated but /opt/nutify/current/bin/nutify is missing or not executable."
  exit 1
fi
ln -sf /opt/nutify/current/bin/nutify /usr/local/bin/nutify
msg_ok "Installed Nutify from the tap ($(nutify --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Nutify state directory"
mkdir -p "$NUTIFY_VAR_DIR/app/logs" "$NUTIFY_VAR_DIR/app/instance" \
  "$NUTIFY_VAR_DIR/nut" "$NUTIFY_VAR_DIR/run/nut" "$NUTIFY_VAR_DIR/log/nut" \
  "$NUTIFY_VAR_DIR/ssl"
chmod 700 "$NUTIFY_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Nutify service environment"
if [[ -s "$NUTIFY_ENV_FILE" ]]; then
  # Never regenerate SECRET_KEY over an existing env file: it
  # encrypts the provider credentials stored in the seeded database,
  # so a fresh key would silently invalidate them.
  existing_secret="$(nutify_env_value SECRET_KEY)"
  if [[ ! "$existing_secret" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Existing ${NUTIFY_ENV_FILE} has no SECRET_KEY matching the generated-key shape this installer manages (64 lowercase hex); refusing to guess or overwrite it. Fix SECRET_KEY or remove the env file to re-seed."
    unset existing_secret
    exit 1
  fi
  unset existing_secret
  msg_info "Existing ${NUTIFY_ENV_FILE} preserved; SECRET_KEY not regenerated"
else
  nutify_secret_key="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf 'SECRET_KEY=%s\n' "$nutify_secret_key"
      printf 'NUTIFY_VAR=%s\n' "$NUTIFY_VAR_DIR"
    } >"$NUTIFY_ENV_FILE"
  )
  unset nutify_secret_key
  msg_ok "Generated SECRET_KEY into ${NUTIFY_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$NUTIFY_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/nutify.service
[Unit]
Description=Nutify UPS monitoring dashboard (Flask)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${NUTIFY_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/nutify
WorkingDirectory=/opt/nutify
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q nutify
systemctl restart nutify
msg_ok "Created Service"

# The first start seeds $NUTIFY_VAR/app from the packaged tree (the
# launcher's seeded-once copy), so the app settings exist only after
# the service has come up. The bounded probe below also covers that
# seeding; on failure the installer reports the journal instead of a
# misleading settings-file error.
msg_info "Waiting for Nutify web probe"
if ! nutify_wait_for_web; then
  msg_error "Nutify did not pass the web probe within 120 seconds on 127.0.0.1:$(nutify_settings_port). Check: journalctl -u nutify"
  exit 1
fi
msg_ok "Nutify web probe passed"

msg_info "Note: the web UI binds loopback 127.0.0.1:$(nutify_settings_port) by default (the tap registry port; upstream's Docker default is all interfaces on 5050). For LAN use change SERVER_HOST/SERVER_PORT in ${NUTIFY_APP_SETTINGS}, put a TLS reverse proxy in front (SSL_ENABLED stays false in the packaged config), and restart: systemctl restart nutify."
msg_info "Warning: no default password is seeded. Open the setup wizard on first start and create the admin account there. SECRET_KEY (${NUTIFY_ENV_FILE}, mode 0600) encrypts stored provider credentials; never regenerate it over an existing database."
msg_info "Note: NUT scope is remote monitoring and netclient mode against a NUT server you operate. Local-driver mode is not claimed (no nut-scanner auto-detection, no SNMP driver); use upstream's Docker image, which compiles its own full NUT, for a UPS physically attached to this host. Chart PNG export and graphic notification cards are excluded (no kaleido/Pillow) and degrade with a clean upstream error."

motd_ssh
customize
cleanup_lxc
