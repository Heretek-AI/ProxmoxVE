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
#   ARTWORK_UPLOADER_VERSION  Upstream GitHub tag (default: latest, resolved
#                             from GitHub releases; e.g. v1.7.0 to pin).
#   ARTWORK_UPLOADER_HOST     Listen address written to the env file as
#                             ARTWORK_UPLOADER_HOST (default:
#                             var_artwork_uploader_host from ct, else 127.0.0.1).
#   ARTWORK_UPLOADER_PORT     Listen port (default: var_artwork_uploader_port
#                             from ct, else 18151; upstream default is 4567).
# Native direct install via uv (CPython 3.14) and upstream GitHub release
# source archive. Plex is external and configured in the web UI Settings.
# config/config.json (mode 0600) is seeded once from config.json.example
# with a generated webhook_token and preserved across updates/reinstalls.
ARTWORK_UPLOADER_VERSION="${ARTWORK_UPLOADER_VERSION:-latest}"
ARTWORK_UPLOADER_HOST="${ARTWORK_UPLOADER_HOST:-${var_artwork_uploader_host:-127.0.0.1}}"
ARTWORK_UPLOADER_PORT="${ARTWORK_UPLOADER_PORT:-${var_artwork_uploader_port:-18151}}"
AU_SLUG="artwork-uploader-for-plex"
AU_DIR="/opt/artwork-uploader-for-plex"
AU_APP_DIR="${AU_DIR}/app"
AU_VENV_DIR="${AU_DIR}/.venv"
AU_VAR_DIR="${AU_DIR}/var/artwork-uploader-for-plex"
AU_ENV_FILE="${AU_DIR}/artwork-uploader-for-plex.env"
AU_CONFIG_DIR="${AU_VAR_DIR}/config"
AU_CONFIG_FILE="${AU_CONFIG_DIR}/config.json"
AU_BULK_DIR="${AU_VAR_DIR}/bulk_imports"
AU_LOG_DIR="${AU_VAR_DIR}/logs"
AU_SAMPLE_CONFIG="${AU_APP_DIR}/config/config.json.example"
AU_VERSION_FILE="${AU_DIR}/.installed-version"
AU_BIN="/usr/local/bin/artwork-uploader-for-plex"

au_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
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
if [[ "$ARTWORK_UPLOADER_VERSION" != "latest" && (! "$ARTWORK_UPLOADER_VERSION" =~ ^v?[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ARTWORK_UPLOADER_VERSION" == *".."*) ]]; then
  msg_error "Invalid ARTWORK_UPLOADER_VERSION value: $ARTWORK_UPLOADER_VERSION"
  exit 1
fi

au_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$AU_ENV_FILE" 2>/dev/null | tail -n 1
}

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

au_seed_env_file() {
  if [[ -s "$AU_ENV_FILE" ]]; then
    msg_info "Existing ${AU_ENV_FILE} preserved"
  else
    (
      umask 077
      {
        printf '# Artwork Uploader for Plex service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart artwork-uploader-for-plex\n'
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

au_seed_config_file() {
  if [[ -s "$AU_CONFIG_FILE" ]]; then
    msg_info "Existing ${AU_CONFIG_FILE} preserved"
    chmod 600 "$AU_CONFIG_FILE"
    return 0
  fi
  if [[ ! -s "$AU_SAMPLE_CONFIG" ]]; then
    msg_error "Pristine config sample not found at ${AU_SAMPLE_CONFIG}; refusing to invent configuration."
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
  msg_ok "Seeded ${AU_CONFIG_FILE} (mode 0600) from the upstream sample with a generated webhook_token (never printed)"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
au_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$au_python_bin" || ! -x "$au_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${au_python_bin:-empty})."
  exit 1
fi
ln -sf "$au_python_bin" /usr/local/bin/python3.14
unset au_python_bin
au_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$au_python_minor" != "3.14" ]]; then
  msg_error "Artwork Uploader requires CPython 3.14.x (found: ${au_python_minor:-none})."
  exit 1
fi
unset au_python_minor
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null))"

if [[ "$ARTWORK_UPLOADER_VERSION" == "latest" ]]; then
  msg_info "Resolving latest Artwork Uploader for Plex release"
  ARTWORK_UPLOADER_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/mscodemonkey/artwork-uploader-plex/releases/latest" | jq -r '.tag_name // empty')"
else
  ARTWORK_UPLOADER_VERSION="v${ARTWORK_UPLOADER_VERSION#v}"
fi
if [[ -z "$ARTWORK_UPLOADER_VERSION" || ! "$ARTWORK_UPLOADER_VERSION" =~ ^v?[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ARTWORK_UPLOADER_VERSION" == *".."* ]]; then
  msg_error "Could not resolve a valid Artwork Uploader for Plex release tag (got: ${ARTWORK_UPLOADER_VERSION:-empty})."
  exit 1
fi

msg_info "Downloading and Installing Artwork Uploader for Plex ${ARTWORK_UPLOADER_VERSION}"
mkdir -p "$AU_DIR" "$AU_APP_DIR"
au_tarball="/tmp/${AU_SLUG}-${ARTWORK_UPLOADER_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 \
  "https://github.com/mscodemonkey/artwork-uploader-plex/archive/refs/tags/${ARTWORK_UPLOADER_VERSION}.tar.gz" -o "$au_tarball"
rm -rf "$AU_APP_DIR"
mkdir -p "$AU_APP_DIR"
tar -xzf "$au_tarball" -C "$AU_APP_DIR" --strip-components=1
rm -f "$au_tarball"
unset au_tarball

python3 - "$AU_APP_DIR" <<'PY'
import pathlib, sys

app_dir = pathlib.Path(sys.argv[1])
main_py = app_dir / "artwork_uploader.py"
text = main_py.read_text(encoding="utf-8")
old_bind = "web_routes.start_web_server(web_app, DEFAULT_WEB_HOST, port or DEFAULT_WEB_PORT, globals.debug)"
new_bind = (
    'web_routes.start_web_server(web_app, os.environ.get("ARTWORK_UPLOADER_HOST", "127.0.0.1"), '
    "port or DEFAULT_WEB_PORT, globals.debug)"
)
if old_bind in text:
    main_py.write_text(text.replace(old_bind, new_bind, 1), encoding="utf-8")

util_py = app_dir / "services" / "utility_service.py"
utext = util_py.read_text(encoding="utf-8")
old_dir = "return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))"
if old_dir in utext:
    util_py.write_text(utext.replace(old_dir, "return os.getcwd()", 1), encoding="utf-8")
PY

$STD uv venv "$AU_VENV_DIR" --python 3.14
$STD uv pip install --python "${AU_VENV_DIR}/bin/python" --no-cache -r "${AU_APP_DIR}/requirements.txt"

cat <<'LAUNCHER_EOF' >"$AU_BIN"
#!/usr/bin/env bash
set -euo pipefail

AU_BASE="/opt/artwork-uploader-for-plex"
AU_APP="${AU_BASE}/app"
AU_PYTHON="${AU_BASE}/.venv/bin/python"
AU_VAR_DEFAULT="${AU_BASE}/var/artwork-uploader-for-plex"

case "${1:-}" in
  -h|--help)
    cat <<'USAGE'
Usage: artwork-uploader-for-plex [--version|--help] [upstream args]
USAGE
    exit 0
    ;;
  --version)
    ver="$(cat "${AU_BASE}/.installed-version" 2>/dev/null || echo unknown)"
    printf 'artwork-uploader-for-plex %s\n' "$ver"
    exit 0
    ;;
  *)
    ;;
esac

ARTWORK_UPLOADER_VAR="${ARTWORK_UPLOADER_VAR:-$AU_VAR_DEFAULT}"
ARTWORK_UPLOADER_HOST="${ARTWORK_UPLOADER_HOST:-127.0.0.1}"
ARTWORK_UPLOADER_PORT="${ARTWORK_UPLOADER_PORT:-18151}"

mkdir -p -- "$ARTWORK_UPLOADER_VAR/config" "$ARTWORK_UPLOADER_VAR/bulk_imports" "$ARTWORK_UPLOADER_VAR/logs"
chmod 700 "$ARTWORK_UPLOADER_VAR" 2>/dev/null || true

export ARTWORK_UPLOADER_HOST ARTWORK_UPLOADER_PORT
export PYTHONPATH="${AU_APP}${PYTHONPATH:+:$PYTHONPATH}"
cd -- "$ARTWORK_UPLOADER_VAR"
if (($# == 0)); then
  set -- --port "$ARTWORK_UPLOADER_PORT"
fi
exec "$AU_PYTHON" "$AU_APP/artwork_uploader.py" "$@"
LAUNCHER_EOF
chmod 0755 "$AU_BIN"
msg_ok "Installed Artwork Uploader for Plex ${ARTWORK_UPLOADER_VERSION}"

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
printf '%s\n' "$ARTWORK_UPLOADER_VERSION" >"$AU_VERSION_FILE"
msg_ok "Artwork Uploader health probe passed"

case "$(au_env_host)" in
127.* | localhost)
  msg_info "Note: Artwork Uploader binds loopback ($(au_env_host):$(au_env_port)) in plain HTTP. Open the web UI, go to Settings, enter your external Plex base URL/token and libraries, and enable Basic Auth or OIDC before exposing the service beyond loopback; for LAN or public use put a TLS reverse proxy in front and restart: systemctl restart ${AU_SLUG}."
  ;;
*)
  msg_info "Warning: Artwork Uploader binds $(au_env_host):$(au_env_port) in plain HTTP (the Flask server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network, and enable Basic Auth or OIDC in Settings."
  ;;
esac
msg_info "Note: state lives under ${AU_VAR_DIR} (config/config.json mode 0600, bulk_imports/, logs/); the service env file ${AU_ENV_FILE} is mode 0600. Plex is external and required for artwork operations; authentication is off upstream by default."

motd_ssh
customize
cleanup_lxc
