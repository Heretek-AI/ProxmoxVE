#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Smaug6739/Alexandrie

APP="Alexandrie"
var_tags="${var_tags:-notes;markdown;knowledge-base}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_alexandrie_public_url to the public origin (for example
# https://notes.example.com) before creating the container when users
# reach the app through a reverse proxy; empty seeds the loopback
# launcher default http://127.0.0.1:18123 as FRONTEND_URL and
# NUXT_PUBLIC_BASE_URL (reset links, CORS, canonical metadata).
export var_alexandrie_public_url="${var_alexandrie_public_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps loopback 127.0.0.1:18123 (plain HTTP).
export var_alexandrie_host="${var_alexandrie_host:-}"
export var_alexandrie_port="${var_alexandrie_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/alexandrie-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="alexandrie"
var_install="${NSAPP}-install"
color
catch_errors

# HOST/PORT from the per-service env file (operator-editable), falling
# back to loopback 127.0.0.1:18123 when unset or malformed. The
# native launcher keeps the Go backend on internal loopback
# 127.0.0.1:18201 and proxies /api/** same-origin to it.
ALEXANDRIE_BASE_DIR="/opt/alexandrie"
ALEXANDRIE_RELEASES_DIR="/opt/alexandrie/releases"
ALEXANDRIE_CURRENT_LINK="/opt/alexandrie/current"
ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"
ALEXANDRIE_VERSION_FILE="/opt/alexandrie/.installed_version"

alexandrie_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ALEXANDRIE_ENV_FILE" 2>/dev/null | tail -n 1
}

alexandrie_config_host() {
  local host=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    host="$(alexandrie_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

alexandrie_config_port() {
  local port=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    port="$(alexandrie_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18123"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18123"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
alexandrie_probe_host() {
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

# One bounded probe through the Nuxt same-origin /api proxy to the Go
# backend. Upstream has no dedicated health route; GET
# /api/auth/oidc/providers returns HTTP 404 with JSON status when OIDC
# is unconfigured or HTTP 200 with a JSON status envelope when enabled.
alexandrie_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$body" == *'"status"'* ]] || return 1
  case "$code" in
  200 | 404) return 0 ;;
  *) return 1 ;;
  esac
}

alexandrie_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(alexandrie_probe_host "$(alexandrie_config_host)")"
  port="$(alexandrie_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/auth/oidc/providers"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/auth/oidc/providers"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if alexandrie_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

alexandrie_resolve_latest_version() {
  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/Smaug6739/Alexandrie/releases/latest" | jq -r '.tag_name // empty')" || return 1
  tag="${tag#v}"
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

alexandrie_write_launcher() {
  local launcher_path="$1" app_version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

ALEXANDRIE_VERSION="__VERSION__"
ALEXANDRIE_NODE="node"
ALEXANDRIE_NODE_MAJOR="26"
ALEXANDRIE_VAR_DEFAULT="/opt/alexandrie/var/alexandrie"
ALEXANDRIE_BACKEND_PORT="18201"

alexandrie_usage() {
  cat <<'USAGE'
Usage: alexandrie [command]

  (no command)  run the Go API backend and Nuxt frontend together
  backend       run only the backend (internal 127.0.0.1:18201)
  frontend      run only the Nuxt server (HOST/PORT; default
                127.0.0.1:18123, proxying /api/** to the backend)
  --help        show this help
  --version     print the installed version
USAGE
}

case "${1:-}" in
-h | --help)
  alexandrie_usage
  exit 0
  ;;
--version)
  printf 'alexandrie %s (upstream Smaug6739/Alexandrie %s)\n' \
    "$ALEXANDRIE_VERSION" "$ALEXANDRIE_VERSION"
  exit 0
  ;;
"") MODE="all" ;;
backend | frontend) MODE="$1" ;;
*)
  printf 'alexandrie: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac

ALEXANDRIE_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
ALEXANDRIE_RELEASE_DIR="$(dirname -- "$ALEXANDRIE_BIN_DIR")"
ALEXANDRIE_APP="${ALEXANDRIE_RELEASE_DIR}/libexec/alexandrie-app"
ALEXANDRIE_VAR="${ALEXANDRIE_VAR:-$ALEXANDRIE_VAR_DEFAULT}"
ALEXANDRIE_LISTEN_HOST="${HOST:-127.0.0.1}"
ALEXANDRIE_LISTEN_PORT="${PORT:-18123}"

case "$ALEXANDRIE_LISTEN_HOST" in
'' | *[!A-Za-z0-9._:-]*)
  printf 'alexandrie: error: invalid HOST: %s\n' "$ALEXANDRIE_LISTEN_HOST" >&2
  exit 1
  ;;
*)
  ;;
esac
case "$ALEXANDRIE_LISTEN_PORT" in
'' | *[!0-9]*)
  printf 'alexandrie: error: invalid PORT: %s\n' "$ALEXANDRIE_LISTEN_PORT" >&2
  exit 1
  ;;
*)
  ;;
esac
if ((ALEXANDRIE_LISTEN_PORT < 1 || ALEXANDRIE_LISTEN_PORT > 65535)); then
  printf 'alexandrie: error: PORT out of range (1-65535): %s\n' "$ALEXANDRIE_LISTEN_PORT" >&2
  exit 1
fi
if [[ "$ALEXANDRIE_LISTEN_PORT" == "$ALEXANDRIE_BACKEND_PORT" ]]; then
  printf 'alexandrie: error: PORT %s is reserved for the internal backend (127.0.0.1:%s)\n' \
    "$ALEXANDRIE_LISTEN_PORT" "$ALEXANDRIE_BACKEND_PORT" >&2
  exit 1
fi

alexandrie_require_node() {
  local node_version
  node_version="$("$ALEXANDRIE_NODE" --version 2>/dev/null || true)"
  if [[ "$node_version" != v"$ALEXANDRIE_NODE_MAJOR".* ]]; then
    printf 'alexandrie: error: requires Node %s.x; found %s (%s).\n' \
      "$ALEXANDRIE_NODE_MAJOR" "${node_version:-none}" "$ALEXANDRIE_NODE" >&2
    exit 1
  fi
}

alexandrie_require_env() {
  local missing=0 var
  for var in "$@"; do
    if [[ -z "${!var:-}" ]]; then
      printf 'alexandrie: %s is not set\n' "$var" >&2
      missing=1
    fi
  done
  if ((missing)); then
    exit 1
  fi
}

alexandrie_apply_defaults() {
  export BACKEND_PORT="$ALEXANDRIE_BACKEND_PORT"
  export DATABASE_HOST="${DATABASE_HOST:-127.0.0.1}"
  export DATABASE_PORT="${DATABASE_PORT:-3306}"
  export DATABASE_NAME="${DATABASE_NAME:-alexandrie}"
  export GIN_MODE="${GIN_MODE:-release}"
  export NODE_ENV="${NODE_ENV:-production}"
  export HOST="$ALEXANDRIE_LISTEN_HOST"
  export NITRO_HOST="$ALEXANDRIE_LISTEN_HOST"
  export PORT="$ALEXANDRIE_LISTEN_PORT"
  export NITRO_PORT="$ALEXANDRIE_LISTEN_PORT"
  : "${FRONTEND_URL:=http://127.0.0.1:${ALEXANDRIE_LISTEN_PORT}}"
  export FRONTEND_URL
  export NUXT_PUBLIC_BASE_URL="${NUXT_PUBLIC_BASE_URL:-$FRONTEND_URL}"
  export NUXT_PUBLIC_I18N_BASE_URL="${NUXT_PUBLIC_I18N_BASE_URL:-$NUXT_PUBLIC_BASE_URL}"
  export NUXT_PUBLIC_BASE_API=""
  export ALLOW_UNSECURE="${ALLOW_UNSECURE:-true}"
}

alexandrie_start_backend() {
  cd "$ALEXANDRIE_APP"
  exec ./alexandrie-backend
}

alexandrie_start_frontend() {
  alexandrie_require_node
  cd "$ALEXANDRIE_APP"
  exec "$ALEXANDRIE_NODE" ./frontend/.output/server/index.mjs
}

case "$MODE" in
backend)
  alexandrie_apply_defaults
  alexandrie_require_env DATABASE_USER DATABASE_PASSWORD JWT_SECRET
  alexandrie_start_backend
  ;;
frontend)
  alexandrie_apply_defaults
  alexandrie_start_frontend
  ;;
all)
  alexandrie_apply_defaults
  alexandrie_require_env DATABASE_USER DATABASE_PASSWORD JWT_SECRET
  mkdir -p "$ALEXANDRIE_VAR"
  backend_pid=""
  frontend_pid=""
  alexandrie_cleanup() {
    trap - EXIT INT TERM
    local pid
    for pid in "$backend_pid" "$frontend_pid"; do
      if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
      fi
    done
    for pid in "$backend_pid" "$frontend_pid"; do
      if [[ -n "$pid" ]]; then
        wait "$pid" 2>/dev/null || true
      fi
    done
  }
  trap alexandrie_cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  alexandrie_start_backend &
  backend_pid=$!
  alexandrie_start_frontend &
  frontend_pid=$!
  while kill -0 "$backend_pid" 2>/dev/null && kill -0 "$frontend_pid" 2>/dev/null; do
    sleep 1
  done
  set +e
  if ! kill -0 "$backend_pid" 2>/dev/null; then
    wait "$backend_pid"
    rc=$?
  else
    wait "$frontend_pid"
    rc=$?
  fi
  set -e
  alexandrie_cleanup
  trap - EXIT INT TERM
  exit "$rc"
  ;;
*)
  exit 2
  ;;
esac
EOS
  sed -i "s|__VERSION__|${app_version}|g" "$launcher_path"
  chmod 0755 "$launcher_path"
}

alexandrie_build_staging() {
  local version="$1" staging_dir="$2"
  local build_tmp archive_url app_dir
  build_tmp="$(mktemp -d)" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  archive_url="https://github.com/Smaug6739/Alexandrie/archive/refs/tags/v${version}.tar.gz"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src" "${build_tmp}/home" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  : >"${build_tmp}/home/.npmrc" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi

  if ! python3 - "$build_tmp/src" <<'PY'; then
import pathlib
import sys

root = pathlib.Path(sys.argv[1])

main_go = root / "backend" / "main.go"
main_text = main_go.read_text(encoding="utf-8")
old_listen = 'server.Run(":" + port)'
new_listen = 'server.Run("127.0.0.1:" + port)'
if old_listen not in main_text and new_listen not in main_text:
    sys.stderr.write("backend/main.go missing expected server.Run call\n")
    quit(1)
if old_listen in main_text:
    main_go.write_text(main_text.replace(old_listen, new_listen, 1), encoding="utf-8")

nuxt_cfg = root / "frontend" / "nuxt.config.ts"
nuxt_text = nuxt_cfg.read_text(encoding="utf-8")
proxy_rule = "'/api/**': { proxy: 'http://127.0.0.1:18201/api/**' },"
if proxy_rule not in nuxt_text:
    marker = "  routeRules: {"
    if marker not in nuxt_text:
        sys.stderr.write("frontend/nuxt.config.ts missing routeRules block\n")
        quit(1)
    nuxt_cfg.write_text(
        nuxt_text.replace(marker, f"{marker}\n    {proxy_rule}", 1),
        encoding="utf-8",
    )
PY
    rm -rf "$build_tmp"
    return 1
  fi

  rm -f "${build_tmp}/src/frontend/.env" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  rm -rf "$staging_dir" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  app_dir="${staging_dir}/libexec/alexandrie-app"
  mkdir -p "${staging_dir}/bin" "${app_dir}/frontend" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" &&
      export CGO_ENABLED=0 &&
      cd "${build_tmp}/src/backend" &&
      go build -o "${app_dir}/alexandrie-backend" .
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/src/backend/emails" "${app_dir}/emails" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" &&
      export CI=true &&
      export NODE_ENV=production &&
      export NUXT_TELEMETRY_DISABLED=1 &&
      cd "${build_tmp}/src/frontend" &&
      bun install --frozen-lockfile &&
      bun run build
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi

  if [[ ! -f "${build_tmp}/src/frontend/.output/server/index.mjs" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/src/frontend/.output" "${app_dir}/frontend/.output" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  chmod 0644 "${app_dir}/frontend/.output/server/index.mjs" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  alexandrie_write_launcher "${staging_dir}/bin/alexandrie" "$version" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

# Restore the previous release symlink, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after swap.
alexandrie_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$ALEXANDRIE_CURRENT_LINK"
    ln -sf "${ALEXANDRIE_CURRENT_LINK}/bin/alexandrie" /usr/local/bin/alexandrie
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart alexandrie || true
    if alexandrie_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u alexandrie"
    fi
  else
    msg_error "Rollback failed (previous release unavailable); check journalctl -u alexandrie"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$ALEXANDRIE_CURRENT_LINK" || ! -x "${ALEXANDRIE_CURRENT_LINK}/bin/alexandrie" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ALEXANDRIE_ENV_FILE" ]]; then
    msg_error "Alexandrie env file ${ALEXANDRIE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "26" ]]; then
    msg_error "${APP} requires Node 26.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v go >/dev/null 2>&1 || ! command -v bun >/dev/null 2>&1; then
    msg_error "Go and Bun build toolchains are required for native updates; reinstall ${APP}."
    exit 1
  fi

  local target_version="${ALEXANDRIE_VERSION:-latest}"
  if [[ "$target_version" == "latest" ]]; then
    msg_info "Checking latest ${APP} upstream release"
    if ! target_version="$(alexandrie_resolve_latest_version)"; then
      msg_error "Failed to resolve latest ${APP} release from GitHub"
      exit 1
    fi
  fi

  local installed_version=""
  if [[ -s "$ALEXANDRIE_VERSION_FILE" ]]; then
    installed_version="$(<"$ALEXANDRIE_VERSION_FILE")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]; then
    msg_ok "No update required. ${APP} is already at v${target_version}"
    exit 0
  fi

  local release_dir="${ALEXANDRIE_RELEASES_DIR}/${target_version}"
  local staging_dir="${release_dir}.staging"
  msg_info "Building ${APP} v${target_version} natively"
  if ! alexandrie_build_staging "$target_version" "$staging_dir"; then
    msg_error "Native build of ${APP} v${target_version} failed; active installation unchanged"
    exit 1
  fi

  local previous_target=""
  previous_target="$(readlink -f "$ALEXANDRIE_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "$staging_dir" "$release_dir"
  ln -sfn "$release_dir" "$ALEXANDRIE_CURRENT_LINK"
  ln -sf "${ALEXANDRIE_CURRENT_LINK}/bin/alexandrie" /usr/local/bin/alexandrie
  msg_ok "Staged ${APP} v${target_version}"

  msg_info "Restarting Service"
  if ! systemctl restart alexandrie; then
    msg_error "Failed to restart ${APP} on v${target_version}; rolling back"
    alexandrie_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if alexandrie_wait_for_health; then
    printf '%s\n' "$target_version" >"$ALEXANDRIE_VERSION_FILE"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/auth/oidc/providers probe on v${target_version}; rolling back"
  alexandrie_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Bound inside container to http://127.0.0.1:18123 (override with var_alexandrie_host/var_alexandrie_port or /opt/alexandrie/alexandrie.env):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18123${CL}"
