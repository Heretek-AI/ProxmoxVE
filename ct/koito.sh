#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gabehf/Koito

APP="Koito"
var_tags="${var_tags:-music;scrobbler;media}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps loopback 127.0.0.1:18117 (plain HTTP).
export var_koito_host="${var_koito_host:-}"
export var_koito_port="${var_koito_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/koito-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="koito"
var_install="${NSAPP}-install"
color
catch_errors

# HOSTNAME/PORT from the per-service env file (operator-editable),
# falling back to loopback 127.0.0.1:18117 when unset or malformed.
# Runtime links Debian libvips42t64; run koito reset-password if needed.
KOITO_BASE_DIR="/opt/koito"
KOITO_RELEASES_DIR="/opt/koito/releases"
KOITO_CURRENT_LINK="/opt/koito/current"
KOITO_ENV_FILE="/opt/koito/koito.env"
KOITO_VERSION_FILE="/opt/koito/.installed_version"

koito_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOITO_ENV_FILE" 2>/dev/null | tail -n 1
}

koito_config_host() {
  local host=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    host="$(koito_env_value KOITO_BIND_ADDR)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

koito_config_port() {
  local port=""
  if [[ -s "$KOITO_ENV_FILE" ]]; then
    port="$(koito_env_value KOITO_LISTEN_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18117"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18117"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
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

# One bounded probe of the upstream health route. Koito serves
# GET /apis/web/v1/health (engine/routes.go) with HTTP 200 and an empty
# body once ready, and 503 "not ready" before that.
koito_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

koito_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(koito_probe_host "$(koito_config_host)")"
  port="$(koito_config_port)"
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

koito_resolve_latest_version() {
  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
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

koito_build_staging() {
  local version="$1" staging_dir="$2"
  local build_tmp archive_url yarn_cli yarn_js bimg_dir bimg_local libexec_dir app_dir
  build_tmp="$(mktemp -d)" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  archive_url="https://github.com/gabehf/Koito/archive/refs/tags/v${version}.tar.gz"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src" "${build_tmp}/home" "${build_tmp}/yarn-cli" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi

  if ! (
    export HOME="${build_tmp}/home" &&
      export CI=true &&
      cd "${build_tmp}/yarn-cli" &&
      npm install --no-save --no-audit --no-fund --maxsockets 1 --fetch-retries=5 \
        --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000 @yarnpkg/cli-dist@4.14.1
  ); then
    rm -rf "$build_tmp"
    return 1
  fi
  yarn_js="${build_tmp}/yarn-cli/node_modules/@yarnpkg/cli-dist/bin/yarn.js"
  if [[ ! -f "$yarn_js" ]]; then
    rm -rf "$build_tmp"
    return 1
  fi

  if ! (
    export HOME="${build_tmp}/home" &&
      export CI=true &&
      export YARN_ENABLE_TELEMETRY=0 &&
      export BUILD_TARGET=docker &&
      export NODE_OPTIONS="--max-old-space-size=2048" &&
      cd "${build_tmp}/src/client" &&
      node "$yarn_js" install --immutable &&
      node "$yarn_js" run build
  ); then
    rm -rf "$build_tmp"
    return 1
  fi

  if ! (
    cd "${build_tmp}/src/client/build/client" || exit 1
    find . -type f \( -name '*.js' -o -name '*.css' -o -name '*.html' -o -name '*.svg' \) -exec gzip -k -9 {} + || exit 1
  ); then
    rm -rf "$build_tmp"
    return 1
  fi

  if ! python3 - "${build_tmp}/src" <<'PY'; then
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
    rm -rf "$build_tmp"
    return 1
  fi

  rm -rf "$staging_dir" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  libexec_dir="${staging_dir}/libexec"
  app_dir="${libexec_dir}/koito-app"
  mkdir -p "${staging_dir}/bin" "${app_dir}/client" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" || exit 1
    export CGO_ENABLED=1 || exit 1
    cd "${build_tmp}/src" || exit 1
    go mod download || exit 1
    bimg_dir="$(go list -m -f '{{.Dir}}' github.com/h2non/bimg)" || exit 1
    if [[ -n "$bimg_dir" && -d "$bimg_dir" ]]; then
      bimg_local="${build_tmp}/bimg-src"
      cp -a "$bimg_dir" "$bimg_local" || exit 1
      chmod -R u+w "$bimg_local" || exit 1
      python3 - "$bimg_local" <<'PY' || exit 1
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
      go mod edit -replace "github.com/h2non/bimg=${bimg_local}" || exit 1
    fi
    go build -ldflags "-s -w -X main.Version=${version}" -o "${libexec_dir}/koito-server" ./cmd/api || exit 1
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi

  cp -a "${build_tmp}/src/client/build" "${app_dir}/client/build" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/src/client/public" "${app_dir}/client/public" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/src/assets" "${app_dir}/assets" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  koito_write_launcher "${libexec_dir}/koito" "$version" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  ln -s ../libexec/koito "${staging_dir}/bin/koito" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

# Restore the previous release symlink, relink the launcher, restart the
# previous version and probe it. Used when an update fails after swap.
koito_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$KOITO_CURRENT_LINK"
    ln -sf "${KOITO_CURRENT_LINK}/bin/koito" /usr/local/bin/koito
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart koito || true
    if koito_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /apis/web/v1/health probe; check journalctl -u koito"
    fi
  else
    msg_error "Rollback failed (previous release unavailable); check journalctl -u koito"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$KOITO_CURRENT_LINK" || ! -x "${KOITO_CURRENT_LINK}/bin/koito" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$KOITO_ENV_FILE" ]]; then
    msg_error "${APP} env file ${KOITO_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v go >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    msg_error "Go and Node.js build toolchains are required for native updates; reinstall ${APP}."
    exit 1
  fi

  local target_version="${KOITO_VERSION:-latest}"
  if [[ "$target_version" == "latest" ]]; then
    msg_info "Checking latest ${APP} upstream release"
    if ! target_version="$(koito_resolve_latest_version)"; then
      msg_error "Failed to resolve latest ${APP} release from GitHub"
      exit 1
    fi
  else
    target_version="${target_version#v}"
    if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
      msg_error "Invalid KOITO_VERSION value: ${KOITO_VERSION}"
      exit 1
    fi
  fi

  local installed_version=""
  if [[ -s "$KOITO_VERSION_FILE" ]]; then
    installed_version="$(<"$KOITO_VERSION_FILE")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]; then
    msg_ok "No update required. ${APP} is already at v${target_version}"
    exit 0
  fi

  local release_dir="${KOITO_RELEASES_DIR}/${target_version}"
  local staging_dir="${release_dir}.staging"
  msg_info "Building ${APP} v${target_version} natively"
  if ! koito_build_staging "$target_version" "$staging_dir"; then
    msg_error "Native build of ${APP} v${target_version} failed; active installation unchanged"
    exit 1
  fi

  local previous_target=""
  previous_target="$(readlink -f "$KOITO_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "$staging_dir" "$release_dir"
  ln -sfn "$release_dir" "$KOITO_CURRENT_LINK"
  ln -sf "${KOITO_CURRENT_LINK}/bin/koito" /usr/local/bin/koito
  msg_ok "Staged ${APP} v${target_version}"

  msg_info "Restarting Service"
  if ! systemctl restart koito; then
    msg_error "Failed to restart ${APP} on v${target_version}; rolling back"
    koito_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if koito_wait_for_health; then
    printf '%s\n' "$target_version" >"$KOITO_VERSION_FILE"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /apis/web/v1/health probe on v${target_version}; rolling back"
  koito_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Bound inside container to http://127.0.0.1:18117 (override with var_koito_host/var_koito_port or /opt/koito/koito.env):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18117${CL}"
