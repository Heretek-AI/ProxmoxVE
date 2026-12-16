#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mscodemonkey/artwork-uploader-plex

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Artwork Uploader for Plex settings. All values can be preset for
# unattended installs.
#   ARTWORK_UPLOADER_VERSION  Tap package version (default: 1.7.0, the
#                             version pinned by homebrew-tap
#                             pkg/packages.json and its formula). The
#                             exact pin is the working path: the published
#                             per-package manifest uses the releases schema
#                             (schema_version/package/latest/releases),
#                             which tap-pkg latest resolution cannot read.
#   ARTWORK_UPLOADER_HOST     Listen address written to the env file as
#                             ARTWORK_UPLOADER_HOST (default:
#                             var_artwork_uploader_host from the ct script,
#                             else 127.0.0.1, the tap formula launcher
#                             default). Set 0.0.0.0 or a LAN address only
#                             behind a TLS reverse proxy: the Flask server
#                             speaks plain HTTP.
#   ARTWORK_UPLOADER_PORT     Listen port (default: var_artwork_uploader_port
#                             from the ct script, else 18151, the tap
#                             registry port; upstream's default is 4567)
#   TAP_ARCH                  Tap package arch (default: linux-x86_64, the
#                             only arch the standalone pipeline publishes
#                             for this package)
#   TAP_RELEASE_BASE          Tap release base override (default: the
#                             per-package artwork-uploader-for-plex-latest
#                             rolling release)
# The standalone package is a self-locating launcher over the Flask app
# sources and pinned cp314 wheels (cpython@3.14 provisioned below via
# setup_uv). Plex is external and required for artwork operations: the
# web UI starts and /api/health answers before Plex is configured, and the
# operator enters the Plex base URL/token and libraries in Settings. The
# app's state is cwd-relative; ARTWORK_UPLOADER_VAR points at the stable
# /opt/artwork-uploader-for-plex/var/artwork-uploader-for-plex tree outside
# the versioned tap keg, so updates swap only /opt/.../current. The
# installer seeds config/config.json (mode 0600) once from the packaged
# pristine config.json.example sample, inserting a generated webhook_token
# (used only if Sonarr/Radarr webhooks are enabled later in Settings), and
# never overwrites an existing config or env file. Upstream authentication
# is off by default: enable Basic Auth/OIDC in Settings before exposing the
# service beyond loopback.
ARTWORK_UPLOADER_VERSION="${ARTWORK_UPLOADER_VERSION:-1.7.0}"
ARTWORK_UPLOADER_HOST="${ARTWORK_UPLOADER_HOST:-${var_artwork_uploader_host:-127.0.0.1}}"
ARTWORK_UPLOADER_PORT="${ARTWORK_UPLOADER_PORT:-${var_artwork_uploader_port:-18151}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
readonly AU_SLUG="artwork-uploader-for-plex"
readonly AU_DIR="/opt/artwork-uploader-for-plex"
readonly AU_VAR_DIR="${AU_DIR}/var/artwork-uploader-for-plex"
readonly AU_ENV_FILE="${AU_DIR}/artwork-uploader-for-plex.env"
readonly AU_CONFIG_DIR="${AU_VAR_DIR}/config"
readonly AU_CONFIG_FILE="${AU_CONFIG_DIR}/config.json"
readonly AU_BULK_DIR="${AU_VAR_DIR}/bulk_imports"
readonly AU_LOG_DIR="${AU_VAR_DIR}/logs"
readonly AU_SAMPLE_CONFIG="${AU_DIR}/current/share/artwork-uploader-for-plex/config.json.example"
readonly AU_BIN="/usr/local/bin/artwork-uploader-for-plex"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
au_host_valid() {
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

au_port_valid() {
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

if ! au_port_valid ARTWORK_UPLOADER_PORT "$ARTWORK_UPLOADER_PORT"; then
  exit 1
fi
if ! au_host_valid "$ARTWORK_UPLOADER_HOST"; then
  msg_error "Invalid ARTWORK_UPLOADER_HOST value: $ARTWORK_UPLOADER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ARTWORK_UPLOADER_VERSION" == "latest" || ! "$ARTWORK_UPLOADER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ARTWORK_UPLOADER_VERSION" == *".."* ]]; then
  msg_error "Invalid ARTWORK_UPLOADER_VERSION value: $ARTWORK_UPLOADER_VERSION (expected an exact version such as 1.7.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
au_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$AU_ENV_FILE" 2>/dev/null | tail -n 1
}

# ARTWORK_UPLOADER_HOST/PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
au_env_host() {
  local host=""
  if [[ -s "$AU_ENV_FILE" ]]; then
    host="$(au_env_value ARTWORK_UPLOADER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9_.:-]*) host="$ARTWORK_UPLOADER_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

au_env_port() {
  local port=""
  if [[ -s "$AU_ENV_FILE" ]]; then
    port="$(au_env_value ARTWORK_UPLOADER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ARTWORK_UPLOADER_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ARTWORK_UPLOADER_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
au_probe_host() {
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

# One bounded probe of the upstream health route. Upstream v1.7.0
# (web_routes.py health_report) answers GET /api/health publicly with
# HTTP 200 and JSON {"status":"healthy","timestamp":...,"version":"1.7.0"}
# even before Plex is configured. The probe checks both the 200 status
# and the status/healthy tokens in the body.
au_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"healthy"'* ]]
}

au_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(au_probe_host "$(au_env_host)")"
  port="$(au_env_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if au_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed the mode-0600 service env file once; an existing file (operator
# edits preserved across reinstalls/updates) is never overwritten.
au_seed_env_file() {
  if [[ -s "$AU_ENV_FILE" ]]; then
    msg_info "Existing ${AU_ENV_FILE} preserved"
  else
    (
      umask 077
      {
        printf '# Artwork Uploader for Plex service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart artwork-uploader-for-plex\n'
        printf '# No application secret is generated here: the Plex token, OIDC\n'
        printf '# client secret, basic-auth hash and generated webhook_token live in\n'
        printf '# config/config.json (mode 0600) under ARTWORK_UPLOADER_VAR. Keep it private.\n'
        printf 'ARTWORK_UPLOADER_HOST=%s\n' "$ARTWORK_UPLOADER_HOST"
        printf 'ARTWORK_UPLOADER_PORT=%s\n' "$ARTWORK_UPLOADER_PORT"
        printf 'ARTWORK_UPLOADER_VAR=%s\n' "$AU_VAR_DIR"
        printf 'PYTHONUNBUFFERED=1\n'
      } >"$AU_ENV_FILE"
    )
    msg_ok "Seeded ${AU_ENV_FILE} (mode 0600)"
  fi
  chmod 600 "$AU_ENV_FILE"
}

# Seed config/config.json once from the packaged pristine sample; an
# existing operator config is never overwritten. The generated
# webhook_token is written only into the mode-0600 config, never printed.
au_seed_config_file() {
  if [[ -s "$AU_CONFIG_FILE" ]]; then
    msg_info "Existing ${AU_CONFIG_FILE} preserved"
    chmod 600 "$AU_CONFIG_FILE"
    return 0
  fi
  if [[ ! -s "$AU_SAMPLE_CONFIG" ]]; then
    msg_error "Packaged pristine config sample not found at ${AU_SAMPLE_CONFIG}; refusing to invent configuration."
    return 1
  fi
  (
    umask 077
    cp "$AU_SAMPLE_CONFIG" "$AU_CONFIG_FILE"
  )
  local au_webhook_token au_config_tmp
  au_webhook_token="$(openssl rand -hex 32)"
  au_config_tmp="$(mktemp "${AU_CONFIG_DIR}/.config.json.XXXXXX")"
  umask 077
  awk -v token="$au_webhook_token" '
    { print }
    /^[[:space:]]*"enable_webhooks":[[:space:]]*false,/ {
      print "    \"webhook_token\": \"" token "\","
    }
  ' "$AU_CONFIG_FILE" >"$au_config_tmp"
  mv -f "$au_config_tmp" "$AU_CONFIG_FILE"
  chmod 600 "$AU_CONFIG_FILE"
  unset au_webhook_token au_config_tmp
  msg_ok "Seeded ${AU_CONFIG_FILE} (mode 0600) from the packaged sample with a generated webhook_token (never printed)"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
au_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$au_python_bin" || ! -x "$au_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${au_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.14 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$au_python_bin" /usr/local/bin/python3.14
unset au_python_bin
au_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$au_python_minor" != "3.14" ]]; then
  msg_error "Artwork Uploader requires CPython 3.14.x (found: ${au_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset au_python_minor
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (artwork-uploader-for-plex-latest / -<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the rolling tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value. The rolling release carries the
# pinned 1.7.0 artifact, manifest and SHA256SUMS, and the exact version
# pin bypasses tap-pkg latest resolution, which cannot read the
# per-package releases schema.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/artwork-uploader-for-plex-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Artwork Uploader for Plex from the homebrew-tap standalone release"
if ! tap_pkg_install "$AU_SLUG" "$ARTWORK_UPLOADER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of artwork-uploader-for-plex failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=artwork-uploader-for-plex); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x "${AU_DIR}/current/bin/${AU_SLUG}" ]]; then
  msg_error "Tap package activated but ${AU_DIR}/current/bin/${AU_SLUG} is missing or not executable."
  exit 1
fi
ln -sf "${AU_DIR}/current/bin/${AU_SLUG}" "$AU_BIN"
msg_ok "Installed Artwork Uploader for Plex from the tap ($(artwork-uploader-for-plex --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Python runtime path. In the standalone package
# that is relocated to "python3.14" from PATH; an absolute path that does
# not exist here means the package was not relocated for standalone
# hosts. Fail closed instead of writing a service that cannot start.
au_launcher_python="$(sed -n 's/^ARTWORK_UPLOADER_PYTHON="\(.*\)"$/\1/p' "$(readlink -f "${AU_DIR}/current/bin/${AU_SLUG}")" | head -n 1)"
case "$au_launcher_python" in
/*)
  if [[ ! -x "$au_launcher_python" ]]; then
    msg_error "Artwork Uploader launcher points at nonexistent Python runtime ${au_launcher_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
python3.14 | "")
  if [[ -z "$au_launcher_python" ]]; then
    msg_error "Artwork Uploader launcher is missing ARTWORK_UPLOADER_PYTHON; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v python3.14 >/dev/null 2>&1; then
    msg_error "Artwork Uploader launcher Python runtime 'python3.14' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$au_launcher_python" >/dev/null 2>&1; then
    msg_error "Artwork Uploader launcher Python runtime '${au_launcher_python}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset au_launcher_python

msg_info "Creating Artwork Uploader data directories"
mkdir -p "$AU_CONFIG_DIR" "$AU_BULK_DIR" "$AU_LOG_DIR"
chmod 700 "$AU_DIR" "$AU_VAR_DIR" "$AU_CONFIG_DIR" "$AU_BULK_DIR" "$AU_LOG_DIR"
msg_ok "Created data directories"

msg_info "Seeding Artwork Uploader service environment"
au_seed_env_file

msg_info "Seeding Artwork Uploader configuration"
if ! au_seed_config_file; then
  exit 1
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/artwork-uploader-for-plex.service
[Unit]
Description=Artwork Uploader for Plex (Plex artwork manager and scheduler)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${AU_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${AU_BIN}
WorkingDirectory=${AU_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q "$AU_SLUG"
systemctl restart "$AU_SLUG"
msg_ok "Created Service"

msg_info "Waiting for Artwork Uploader health probe"
if ! au_wait_for_health; then
  msg_error "Artwork Uploader did not pass the /api/health probe within 120 seconds on $(au_env_host):$(au_env_port). Check: journalctl -u ${AU_SLUG}"
  exit 1
fi
msg_ok "Artwork Uploader health probe passed"

case "$(au_env_host)" in
127.* | localhost)
  msg_info "Note: Artwork Uploader binds loopback ($(au_env_host):$(au_env_port)) in plain HTTP. Open the web UI, go to Settings, enter your external Plex base URL/token and libraries, and enable Basic Auth or OIDC before exposing the service beyond loopback; for LAN or public use put a TLS reverse proxy in front and restart: systemctl restart ${AU_SLUG}."
  ;;
*)
  msg_info "Warning: Artwork Uploader binds $(au_env_host):$(au_env_port) in plain HTTP (the packaged Flask server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network, and enable Basic Auth or OIDC in Settings."
  ;;
esac
msg_info "Note: state lives under ${AU_VAR_DIR} outside the versioned tap keg (config/config.json mode 0600, bulk_imports/, logs/); the service env file ${AU_ENV_FILE} is mode 0600. Plex is external and required for artwork operations; authentication is off upstream by default, and Kometa auto-run needs the Docker CLI plus a Docker daemon/socket running a Kometa container, which this package does not bundle (Kometa asset-directory mode works with an operator path)."

motd_ssh
customize
cleanup_lxc
