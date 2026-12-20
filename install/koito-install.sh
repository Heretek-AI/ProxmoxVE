#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gabehf/Koito

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Koito settings. All values can be preset for unattended installs.
#   KOITO_VERSION       Upstream tag or "latest" (default: latest)
#   KOITO_BIND_ADDR     Listen address written to koito.env (default:
#                       var_koito_host from the ct script, else
#                       127.0.0.1).
#   KOITO_LISTEN_PORT   Listen port written to koito.env (default:
#                       var_koito_port from the ct script, else 18117).
# Koito v0.3.x is SQLite-only with embedded migrations (KOITO_DATABASE_URL
# must stay unset). State lives in KOITO_CONFIG_DIR (/opt/koito/var/koito/config).
KOITO_VERSION="${KOITO_VERSION:-latest}"
KOITO_BIND_ADDR="${KOITO_BIND_ADDR:-${var_koito_host:-127.0.0.1}}"
KOITO_LISTEN_PORT="${KOITO_LISTEN_PORT:-${var_koito_port:-18117}}"

KOITO_BASE_DIR="/opt/koito"
KOITO_RELEASES_DIR="/opt/koito/releases"
KOITO_CURRENT_LINK="/opt/koito/current"
KOITO_VAR_DIR="/opt/koito/var/koito"
KOITO_ENV_FILE="/opt/koito/koito.env"
KOITO_VERSION_FILE="/opt/koito/.installed_version"
KOITO_CREDS_FILE="/root/koito-credentials.txt"
KOITO_CONFIG_DIR="/opt/koito/var/koito/config"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range.
koito_bind_valid() {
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

koito_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | 0* | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port without leading zero passes through; range check applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! koito_port_valid KOITO_LISTEN_PORT "$KOITO_LISTEN_PORT"; then
  exit 1
fi
if ! koito_bind_valid "$KOITO_BIND_ADDR"; then
  msg_error "Invalid KOITO_BIND_ADDR value: $KOITO_BIND_ADDR (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$KOITO_VERSION" != "latest" && (! "$KOITO_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$KOITO_VERSION" == *".."*) ]]; then
  msg_error "Invalid KOITO_VERSION value: $KOITO_VERSION"
  exit 1
fi

koito_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOITO_ENV_FILE" 2>/dev/null | tail -n 1
}

koito_env_host() {
  local host=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    host="$(koito_env_value KOITO_BIND_ADDR)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*) host="$KOITO_BIND_ADDR" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

koito_env_port() {
  local port=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    port="$(koito_env_value KOITO_LISTEN_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$KOITO_LISTEN_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KOITO_LISTEN_PORT"
  fi
  printf '%s\n' "$port"
}

koito_probe_host() {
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

koito_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

koito_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(koito_probe_host "$(koito_env_host)")"
  port="$(koito_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/apis/web/v1/health"
    ;;
  *)
    probe_url="${probe_scheme}://${probe_host}:${port}/apis/web/v1/health"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if koito_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

koito_resolve_version() {
  if [[ "$KOITO_VERSION" != "latest" ]]; then
    printf '%s\n' "${KOITO_VERSION#v}"
    return 0
  fi
  local tag=""
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/gabehf/Koito/releases/latest" | jq -r '.tag_name // empty')" || return 1
  tag="${tag#v}"
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

koito_write_launcher() {
  local launcher_path="$1" app_version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

KOITO_VERSION="__VERSION__"
KOITO_VAR_DEFAULT="/opt/koito/var/koito"

koito_usage() {
  cat <<'USAGE'
Usage: koito [command]

  (no command)  run the Koito music scrobbler server (foreground)
  reset-password
                reset the admin password to a random value and print it once
  -h, --help    show this help
  --version     print the installed Koito version
USAGE
}

koito_env_or_file() {
  local name="$1"
  local direct="${!name:-}"
  local file_var="${name}_FILE"
  local file_path="${!file_var:-}"
  local content
  if [[ -n "$direct" ]]; then
    printf '%s\n' "$direct"
    return 0
  fi
  if [[ -z "$file_path" ]]; then
    return 0
  fi
  if [[ ! -f "$file_path" || ! -r "$file_path" ]]; then
    printf 'koito: cannot read %s: %s\n' "$file_var" "$file_path" >&2
    return 1
  fi
  content="$(<"$file_path")" || {
    printf 'koito: cannot read %s: %s\n' "$file_var" "$file_path" >&2
    return 1
  }
  content="${content#"${content%%[![:space:]]*}"}"
  content="${content%"${content##*[![:space:]]}"}"
  printf '%s\n' "$content"
}

koito_abs_path() {
  local path="$1"
  if [[ "$path" = /* ]]; then
    printf '%s\n' "$path"
  else
    printf '%s/%s\n' "$PWD" "$path"
  fi
}

if [[ -n "${KOITO_DEFAULT_PASSWORD_FILE:-}" ]]; then
  KOITO_DEFAULT_PASSWORD_FILE="$(koito_abs_path "$KOITO_DEFAULT_PASSWORD_FILE")"
  export KOITO_DEFAULT_PASSWORD_FILE
fi

case "${1:-}" in
-h | --help)
  koito_usage
  exit 0
  ;;
--version)
  printf 'koito %s (upstream gabehf/Koito %s)\n' "$KOITO_VERSION" "$KOITO_VERSION"
  exit 0
  ;;
reset-password)
  KOITO_LIBEXEC="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
  KOITO_VAR="${KOITO_VAR:-$KOITO_VAR_DEFAULT}"
  KOITO_VAR="$(koito_abs_path "$KOITO_VAR")"
  KOITO_CONFIG_DIR="$(koito_env_or_file KOITO_CONFIG_DIR)" || exit 1
  KOITO_CONFIG_DIR="${KOITO_CONFIG_DIR:-$KOITO_VAR/config}"
  KOITO_CONFIG_DIR="$(koito_abs_path "$KOITO_CONFIG_DIR")"
  export KOITO_CONFIG_DIR
  case "${KOITO_LOG_LEVEL:-}" in
  debug | info) ;;
  *) export KOITO_LOG_LEVEL=info ;;
  esac
  cd "$KOITO_LIBEXEC/koito-app"
  exec "$KOITO_LIBEXEC/koito-server" reset-password
  ;;
"")
  ;;
*)
  printf 'koito: unknown command: %s (see --help)\n' "$1" >&2
  exit 2
  ;;
esac

KOITO_LIBEXEC="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
KOITO_VAR="${KOITO_VAR:-$KOITO_VAR_DEFAULT}"
KOITO_VAR="$(koito_abs_path "$KOITO_VAR")"

koito_default_password="$(koito_env_or_file KOITO_DEFAULT_PASSWORD)" || exit 1
if [[ -z "$koito_default_password" ]]; then
  printf 'koito: KOITO_DEFAULT_PASSWORD is not set; set a unique admin password (at least 8 characters) in the service env file\n' >&2
  exit 1
fi
if ((${#koito_default_password} < 8)); then
  printf 'koito: KOITO_DEFAULT_PASSWORD must be at least 8 characters (upstream user creation minimum)\n' >&2
  exit 1
fi

KOITO_BIND_ADDR="$(koito_env_or_file KOITO_BIND_ADDR)" || exit 1
KOITO_BIND_ADDR="${KOITO_BIND_ADDR:-127.0.0.1}"
KOITO_LISTEN_PORT="$(koito_env_or_file KOITO_LISTEN_PORT)" || exit 1
KOITO_LISTEN_PORT="${KOITO_LISTEN_PORT:-18117}"
if [[ ! "$KOITO_LISTEN_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || ((KOITO_LISTEN_PORT > 65535)); then
  printf 'koito: invalid KOITO_LISTEN_PORT: %s (expected 1-65535)\n' "$KOITO_LISTEN_PORT" >&2
  exit 1
fi
if [[ ! "$KOITO_BIND_ADDR" =~ ^[A-Za-z0-9.-]+$ ]]; then
  printf 'koito: invalid KOITO_BIND_ADDR: %s (use an IPv4 address or hostname such as 127.0.0.1)\n' "$KOITO_BIND_ADDR" >&2
  exit 1
fi
export KOITO_BIND_ADDR KOITO_LISTEN_PORT

KOITO_CONFIG_DIR="$(koito_env_or_file KOITO_CONFIG_DIR)" || exit 1
KOITO_CONFIG_DIR="${KOITO_CONFIG_DIR:-$KOITO_VAR/config}"
KOITO_CONFIG_DIR="$(koito_abs_path "$KOITO_CONFIG_DIR")"
export KOITO_CONFIG_DIR
umask 077
mkdir -p "$KOITO_CONFIG_DIR"
chmod 700 "$KOITO_CONFIG_DIR"

cd "$KOITO_LIBEXEC/koito-app"
exec "$KOITO_LIBEXEC/koito-server" "$@"
EOS
  sed -i "s|__VERSION__|${app_version}|g" "$launcher_path"
  chmod 0755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  gzip \
  jq \
  libvips-dev \
  libvips42t64 \
  openssl \
  pkg-config \
  python3
msg_ok "Installed Dependencies"

if ! ldconfig -p 2>/dev/null | grep -q 'libvips\.so\.42'; then
  msg_error "libvips.so.42 is not available in the loader cache; the Koito server links it and cannot start."
  exit 1
fi

msg_info "Installing Node.js and Go build toolchains"
NODE_VERSION="24" setup_nodejs
setup_go
msg_ok "Installed Node.js ($(node -v)) and Go ($(go version | awk '{print $3}'))"

msg_info "Resolving Koito release version"
TARGET_VERSION="$(koito_resolve_version)" || {
  msg_error "Failed to resolve Koito release version"
  exit 1
}
msg_ok "Resolved Koito v${TARGET_VERSION}"

msg_info "Building Koito v${TARGET_VERSION} natively"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/gabehf/Koito/archive/refs/tags/v${TARGET_VERSION}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Koito source from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/home" "${BUILD_TMP}/yarn-cli"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${build_tmp:-${BUILD_TMP}}/home"
  export CI=true
  cd "${BUILD_TMP}/yarn-cli"
  $STD npm install --no-save --no-audit --no-fund --maxsockets 1 --fetch-retries=5 \
    --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000 @yarnpkg/cli-dist@4.14.1
)
YARN_JS="${BUILD_TMP}/yarn-cli/node_modules/@yarnpkg/cli-dist/bin/yarn.js"
if [[ ! -f "$YARN_JS" ]]; then
  msg_error "Yarn 4.14.1 CLI missing after npm install"
  exit 1
fi

(
  export HOME="${BUILD_TMP}/home"
  export CI=true
  export YARN_ENABLE_TELEMETRY=0
  export BUILD_TARGET=docker
  export NODE_OPTIONS="--max-old-space-size=2048"
  cd "${BUILD_TMP}/src/client"
  $STD node "$YARN_JS" install --immutable
  $STD node "$YARN_JS" run build
)

(
  cd "${BUILD_TMP}/src/client/build/client"
  find . -type f \( -name '*.js' -o -name '*.css' -o -name '*.html' -o -name '*.svg' \) -exec gzip -k -9 {} +
)

python3 - "${BUILD_TMP}/src" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
engine_go = root / "engine" / "engine.go"
text = engine_go.read_text(encoding="utf-8")
old_msg = 'l.Info().Msgf("Engine: Default user created. Login: %s : %s", cfg.DefaultUsername(), cfg.DefaultPassword())'
new_msg = 'l.Info().Msgf("Engine: Default user created. Login: %s", cfg.DefaultUsername())'
if old_msg not in text and new_msg not in text:
    sys.stderr.write("engine/engine.go missing expected password log call\n")
    quit(1)
if old_msg in text:
    engine_go.write_text(text.replace(old_msg, new_msg, 1), encoding="utf-8")
PY

RELEASE_DIR="${KOITO_RELEASES_DIR}/${TARGET_VERSION}"
STAGING_DIR="${RELEASE_DIR}.staging"
LIBEXEC_DIR="${STAGING_DIR}/libexec"
APP_DIR="${LIBEXEC_DIR}/koito-app"
rm -rf "$STAGING_DIR"
mkdir -p "${STAGING_DIR}/bin" "${APP_DIR}/client"

(
  export HOME="${BUILD_TMP}/home"
  export CGO_ENABLED=1
  cd "${BUILD_TMP}/src"
  $STD go mod download
  bimg_dir="$(go list -m -f '{{.Dir}}' github.com/h2non/bimg)"
  if [[ -n "$bimg_dir" && -d "$bimg_dir" ]]; then
    bimg_local="${BUILD_TMP}/bimg-src"
    cp -a "$bimg_dir" "$bimg_local"
    chmod -R u+w "$bimg_local"
    python3 - "$bimg_local" <<'PY'
import pathlib
import sys

bimg = pathlib.Path(sys.argv[1])
go_mod = bimg / "go.mod"
if not go_mod.exists():
    go_mod.write_text("module github.com/h2non/bimg\n", encoding="utf-8")
vips_h = bimg / "vips.h"
if vips_h.exists():
    h_text = vips_h.read_text(encoding="utf-8")
    vips_h.write_text(h_text.replace("#include <vips/vips7compat.h>\n", ""), encoding="utf-8")
vips_go = bimg / "vips.go"
if vips_go.exists():
    g_text = vips_go.read_text(encoding="utf-8")
    vips_go.write_text(g_text.replace("C.im__print_all()", "C.vips_object_print_all()"), encoding="utf-8")
PY
    go mod edit -replace "github.com/h2non/bimg=${bimg_local}"
  fi
  $STD go build -ldflags "-s -w -X main.Version=${TARGET_VERSION}" -o "${LIBEXEC_DIR}/koito-server" ./cmd/api
)

cp -a "${BUILD_TMP}/src/client/build" "${APP_DIR}/client/build"
cp -a "${BUILD_TMP}/src/client/public" "${APP_DIR}/client/public"
cp -a "${BUILD_TMP}/src/assets" "${APP_DIR}/assets"
koito_write_launcher "${LIBEXEC_DIR}/koito" "$TARGET_VERSION"
ln -s ../libexec/koito "${STAGING_DIR}/bin/koito"

rm -rf "$RELEASE_DIR"
mv "$STAGING_DIR" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$KOITO_CURRENT_LINK"
ln -sf "${KOITO_CURRENT_LINK}/bin/koito" /usr/local/bin/koito
msg_ok "Installed Koito v${TARGET_VERSION} ($(koito --version 2>/dev/null || printf 'version probe failed'))"

# Generate the service env file once. Never regenerate secrets over an
# existing env file.
koito_seed_env() {
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    chmod 600 "$KOITO_ENV_FILE"
    msg_info "Existing ${KOITO_ENV_FILE} preserved; secrets not regenerated"
    return 0
  fi
  local koito_default_password
  koito_default_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf '# Koito service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart koito\n'
      printf '# KOITO_DEFAULT_PASSWORD is generated once and used only when the\n'
      printf '# SQLite database has no users yet. Changing it later does not alter\n'
      printf '# an existing password; use "koito reset-password" to reset instead.\n'
      printf 'KOITO_DEFAULT_USERNAME=admin\n'
      printf 'KOITO_DEFAULT_PASSWORD=%s\n' "$koito_default_password"
      printf 'KOITO_CONFIG_DIR=%s\n' "$KOITO_CONFIG_DIR"
      printf 'KOITO_BIND_ADDR=%s\n' "$KOITO_BIND_ADDR"
      printf 'KOITO_LISTEN_PORT=%s\n' "$KOITO_LISTEN_PORT"
      printf 'KOITO_LOG_LEVEL=info\n'
      printf '# Optional upstream settings (see https://koito.io/reference/configuration/):\n'
      printf '# KOITO_LOGIN_GATE=true\n'
      printf '# KOITO_ENABLE_LBZ_RELAY=true\n'
      printf '# KOITO_LBZ_RELAY_URL=https://listenbrainz.example.invalid\n'
      printf '# KOITO_LBZ_RELAY_TOKEN=\n'
      printf '# KOITO_DISABLE_DEEZER=true\n'
      printf '# KOITO_DISABLE_COVER_ART_ARCHIVE=true\n'
      printf '# KOITO_DISABLE_MUSICBRAINZ=true\n'
      printf '# KOITO_SUBSONIC_URL=\n'
      printf '# KOITO_SUBSONIC_PARAMS=\n'
      printf '# KOITO_LASTFM_API_KEY=\n'
      printf '# KOITO_CORS_ALLOWED_ORIGINS=\n'
    } >"$KOITO_ENV_FILE"
  )
  chmod 600 "$KOITO_ENV_FILE"
  msg_ok "Generated Koito admin password into ${KOITO_ENV_FILE} (mode 0600, never printed)"
}

koito_write_creds() {
  if [[ ! -s "$KOITO_CREDS_FILE" ]]; then
    (
      umask 077
      : >"$KOITO_CREDS_FILE"
    )
  fi
  if ! grep -q '^KOITO_DEFAULT_PASSWORD=' "$KOITO_CREDS_FILE" 2>/dev/null; then
    local ops_username ops_password ops_bind ops_port
    ops_username="$(koito_env_value KOITO_DEFAULT_USERNAME)"
    ops_password="$(koito_env_value KOITO_DEFAULT_PASSWORD)"
    ops_bind="$(koito_env_value KOITO_BIND_ADDR)"
    ops_port="$(koito_env_value KOITO_LISTEN_PORT)"
    (
      umask 077
      {
        printf '# Koito operator credentials (generated at install time, mode 0600).\n'
        printf '# Keep this file private: anyone who can read it can administer this instance.\n'
        printf '# The same password lives in %s (mode 0600).\n' "$KOITO_ENV_FILE"
        printf 'KOITO_DEFAULT_USERNAME=%s\n' "$ops_username"
        printf 'KOITO_DEFAULT_PASSWORD=%s\n' "$ops_password"
        printf 'KOITO_BIND_ADDR=%s\n' "$ops_bind"
        printf 'KOITO_LISTEN_PORT=%s\n' "$ops_port"
        printf '# Sign in at the dashboard, then change the admin password in the UI.\n'
        printf '# Never rotate casually: changing it here does not alter an existing user.\n'
      } >"$KOITO_CREDS_FILE"
    )
    msg_ok "Wrote operator credentials to ${KOITO_CREDS_FILE} (mode 0600, never printed)"
  fi
  chmod 600 "$KOITO_CREDS_FILE"
}

msg_info "Seeding Koito service environment"
mkdir -p "$KOITO_BASE_DIR"
koito_seed_env
koito_write_creds

msg_info "Preparing Koito state directory"
(
  umask 077
  mkdir -p "$KOITO_CONFIG_DIR"
)
chmod 700 "$KOITO_CONFIG_DIR"
msg_ok "Prepared ${KOITO_CONFIG_DIR} (mode 0700)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/koito.service
[Unit]
Description=Koito music scrobbler
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${KOITO_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/koito
WorkingDirectory=/opt/koito
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q koito
systemctl restart koito
msg_ok "Created Service"

msg_info "Waiting for Koito health probe"
if ! koito_wait_for_health; then
  msg_error "Koito did not pass the /apis/web/v1/health probe within 180 seconds on $(koito_env_host):$(koito_env_port). Check: journalctl -u koito"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$KOITO_VERSION_FILE"
msg_ok "Koito health probe passed"

case "$(koito_env_host)" in
127.* | localhost)
  msg_info "Note: Koito binds loopback ($(koito_env_host):$(koito_env_port)) in plain HTTP. For LAN or public use set KOITO_BIND_ADDR/KOITO_LISTEN_PORT in ${KOITO_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart koito."
  ;;
*)
  msg_info "Warning: Koito binds $(koito_env_host):$(koito_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: on first start Koito logs account creation to journalctl -u koito (with password redacted). Sign in with the generated password in ${KOITO_CREDS_FILE}, change it in the web UI (or run koito reset-password), and restrict/rotate as needed."

motd_ssh
customize
cleanup_lxc
