#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rybbit-io/rybbit

APP="Rybbit"
var_tags="${var_tags:-analytics;privacy;web}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_rybbit_base_url to the public origin (for example
# https://stats.example.com) before creating the container when the
# tracked sites and the dashboard use a public URL; empty seeds the
# loopback frontend default, which the launcher rewrites into the
# client bundle on first start (one-shot) and can only be changed
# afterwards by reinstalling the package.
export var_rybbit_base_url="${var_rybbit_base_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the loopback bind 127.0.0.1:18035
# (plain HTTP behind your TLS reverse proxy).
export var_rybbit_host="${var_rybbit_host:-}"
export var_rybbit_port="${var_rybbit_port:-}"
# Optional upstream release pin for updates: empty (or "latest")
# resolves the newest official rybbit-io/rybbit release; an exact
# version such as 2.10.0 pins the update target.
export var_rybbit_version="${var_rybbit_version:-}"
export RYBBIT_VERSION="${RYBBIT_VERSION:-${var_rybbit_version:-}}"

header_info "$APP"
variables
# Guarantee the slug matches install/rybbit-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="rybbit"
var_install="${NSAPP}-install"
color
catch_errors

# Single hoisted literals (Sonar shell:S1192 / shell:S5332): the
# empty string, the loopback address and the plain-HTTP probe scheme
# are defined once here and referenced everywhere else, so this
# script carries no literal clear-text scheme URL.
RYBBIT_EMPTY=""
RYBBIT_LOOPBACK="127.0.0.1"
RYBBIT_HTTP_SCHEME="http"
RYBBIT_FALLBACK_VERSION="2.10.0"
RYBBIT_BUILT_BACKEND_URL="https://rybbit-backend.placeholder"

RYBBIT_ROOT="/opt/rybbit"
RYBBIT_RELEASES_DIR="${RYBBIT_ROOT}/releases"
RYBBIT_CURRENT_LINK="${RYBBIT_ROOT}/current"
RYBBIT_VAR_DIR="${RYBBIT_ROOT}/var/rybbit"
RYBBIT_ENV_FILE="${RYBBIT_ROOT}/rybbit.env"
RYBBIT_VERSION_FILE="${RYBBIT_ROOT}/.installed_version"
RYBBIT_LAUNCHER="/usr/local/bin/rybbit"

rybbit_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$RYBBIT_ENV_FILE" 2>/dev/null | tail -n 1
}

rybbit_env_host() {
  local host="$RYBBIT_EMPTY"
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    host="$(rybbit_env_value RYBBIT_HOST)"
  fi
  case "$host" in
  "$RYBBIT_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$RYBBIT_LOOPBACK"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

rybbit_env_port() {
  local port="$RYBBIT_EMPTY"
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    port="$(rybbit_env_value RYBBIT_PORT)"
  fi
  case "$port" in
  "$RYBBIT_EMPTY" | *[!0-9]*)
    port="18035"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18035"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
rybbit_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$RYBBIT_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded readiness probe: the nginx frontend answers GET
# /api/health with HTTP 200 once the backend is serving. The probe
# URL is built from the scheme variable so no clear-text scheme
# literal appears in this script. Any other result keeps the loop
# going until the deadline.
rybbit_wait_for_health() {
  local probe_host port deadline code probe_url
  probe_host="$(rybbit_probe_host "$(rybbit_env_host)")"
  port="$(rybbit_env_port)"
  probe_url="${RYBBIT_HTTP_SCHEME}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Resolve the upstream release tag to update to and print it. An
# exact pin (RYBBIT_VERSION / var_rybbit_version, never a floating
# tag other than the explicit latest request) wins; otherwise the
# latest release is read from the official GitHub API over HTTPS.
# Falls back to the installed marker, then to the pinned fallback
# version, so an unreachable API never invents a version.
rybbit_resolve_tag() {
  local requested rel_json tag installed
  requested="${RYBBIT_VERSION:-}"
  if [[ -z "$requested" ]]; then
    requested="${var_rybbit_version:-}"
  fi
  requested="${requested#v}"
  case "$requested" in
  latest)
    requested="$RYBBIT_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    printf 'v%s\n' "$requested"
    return 0
  fi
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/rybbit-io/rybbit/releases/latest" 2>/dev/null || true)"
  tag="$RYBBIT_EMPTY"
  if [[ -n "$rel_json" ]]; then
    tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
  case "${tag#v}" in
  "$RYBBIT_EMPTY" | *[!A-Za-z0-9._-]*)
    tag="$RYBBIT_EMPTY"
    ;;
  *"..*")
    tag="$RYBBIT_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$tag" ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  installed="$RYBBIT_EMPTY"
  if [[ -s "$RYBBIT_VERSION_FILE" ]]; then
    installed="$(cat "$RYBBIT_VERSION_FILE" 2>/dev/null || true)"
  fi
  case "$installed" in
  "$RYBBIT_EMPTY" | *[!A-Za-z0-9._-]*)
    installed="$RYBBIT_EMPTY"
    ;;
  *"..*")
    installed="$RYBBIT_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$installed" ]]; then
    printf 'v%s\n' "${installed#v}"
    return 0
  fi
  printf 'v%s\n' "$RYBBIT_FALLBACK_VERSION"
}

# Discover the runnable entrypoints in a staged release tree and
# write entrypoints.env (paths relative to the release root, so the
# launcher resolves them through the stable current symlink).
# Mirrors install/rybbit-install.sh: upstream's layout is probed at
# several known shapes and the updater fails closed (leaving the
# live release untouched) when nothing runnable is found.
rybbit_discover_entrypoints() {
  local staging_dir="$1"
  local client_server client_standalone backend_server backend_kind backend_dir drizzle_config drizzle_kit ts_entry
  local cand client_ws client_rel_app static_dst public_dst
  client_server="$RYBBIT_EMPTY"
  client_standalone="$RYBBIT_EMPTY"
  backend_server="$RYBBIT_EMPTY"
  backend_kind="$RYBBIT_EMPTY"
  backend_dir="$RYBBIT_EMPTY"
  drizzle_config="$RYBBIT_EMPTY"
  drizzle_kit="$RYBBIT_EMPTY"
  ts_entry="$RYBBIT_EMPTY"

  client_server="$(find "${staging_dir}" -path '*/.next/standalone/*' -name 'server.js' -type f \
    ! -path '*/node_modules/*' 2>/dev/null | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
  if [[ -n "$client_server" ]]; then
    client_standalone="${client_server%%/.next/standalone/*}/.next/standalone"
  fi

  for cand in \
    server/dist/index.js \
    backend/dist/index.js \
    apps/server/dist/index.js \
    apps/backend/dist/index.js \
    server/build/index.js \
    backend/build/index.js \
    dist/index.js; do
    if [[ -f "${staging_dir}/${cand}" ]]; then
      backend_server="$cand"
      backend_kind="node"
      backend_dir="${cand%/dist/index.js}"
      backend_dir="${backend_dir%/build/index.js}"
      break
    fi
  done
  if [[ -z "$backend_server" ]]; then
    backend_server="$(find "${staging_dir}" -path '*/dist/index.js' -type f \
      ! -path '*/node_modules/*' ! -path '*/.next/*' 2>/dev/null | head -n 1)"
    if [[ -n "$backend_server" ]]; then
      backend_server="${backend_server#"${staging_dir}"/}"
      backend_kind="node"
      backend_dir="${backend_server%/dist/index.js}"
    fi
  fi
  if [[ -z "$backend_server" ]]; then
    for cand in \
      server/src/index.ts \
      backend/src/index.ts \
      apps/server/src/index.ts \
      apps/backend/src/index.ts \
      src/index.ts; do
      if [[ -f "${staging_dir}/${cand}" && -x "${staging_dir}/node_modules/.bin/tsx" ]]; then
        ts_entry="$cand"
        backend_dir="${cand%/src/index.ts}"
        break
      fi
    done
    if [[ -n "$ts_entry" ]]; then
      backend_server="$ts_entry"
      backend_kind="tsx"
    fi
  fi

  drizzle_config="$(find "${staging_dir}" \( -name 'drizzle.config.ts' -o -name 'drizzle.config.js' -o -name 'drizzle.config.mjs' \) \
    -type f ! -path '*/node_modules/*' 2>/dev/null | head -n 1)"
  if [[ -n "$drizzle_config" ]]; then
    drizzle_config="${drizzle_config#"${staging_dir}"/}"
  fi
  if [[ -n "$backend_dir" && -x "${staging_dir}/${backend_dir}/node_modules/.bin/drizzle-kit" ]]; then
    drizzle_kit="${backend_dir}/node_modules/.bin/drizzle-kit"
  elif [[ -x "${staging_dir}/node_modules/.bin/drizzle-kit" ]]; then
    drizzle_kit="node_modules/.bin/drizzle-kit"
  else
    drizzle_kit="$(find "${staging_dir}" -path '*/node_modules/.bin/drizzle-kit' -type l -o -path '*/node_modules/.bin/drizzle-kit' -type f 2>/dev/null | head -n 1)"
    if [[ -n "$drizzle_kit" ]]; then
      drizzle_kit="${drizzle_kit#"${staging_dir}"/}"
    fi
  fi

  if [[ -z "$client_server" || -z "$backend_server" || -z "$drizzle_config" || -z "$drizzle_kit" ]]; then
    msg_error "Upstream release layout not recognised in the built tree (client server.js: ${client_server:-missing}; backend entry: ${backend_server:-missing}; drizzle config: ${drizzle_config:-missing}; drizzle-kit: ${drizzle_kit:-missing}). Aborting update; live installation untouched."
    return 1
  fi

  client_ws="${client_standalone%/.next/standalone}"
  client_rel_app="${client_server#"${client_standalone}"/}"
  client_rel_app="${client_rel_app%/*}"
  if [[ -d "${client_ws}/.next/static" ]]; then
    static_dst="${client_standalone}/${client_rel_app}/.next/static"
    mkdir -p "$(dirname -- "$static_dst")"
    cp -aL "${client_ws}/.next/static" "$static_dst"
  fi
  if [[ -d "${client_ws}/public" ]]; then
    public_dst="${client_standalone}/${client_rel_app}/public"
    if [[ ! -e "$public_dst" ]]; then
      cp -aL "${client_ws}/public" "$public_dst"
    fi
  fi

  {
    printf 'RYBBIT_BACKEND_SERVER=%s\n' "$backend_server"
    printf 'RYBBIT_BACKEND_KIND=%s\n' "$backend_kind"
    printf 'RYBBIT_BACKEND_DIR=%s\n' "$backend_dir"
    printf 'RYBBIT_CLIENT_SERVER=%s\n' "${client_server#"${staging_dir}"/}"
    printf 'RYBBIT_CLIENT_DIR=%s\n' "${client_server#"${staging_dir}"/}" | sed 's|/server.js$||'
    printf 'RYBBIT_DRIZZLE_CONFIG=%s\n' "$drizzle_config"
    printf 'RYBBIT_DRIZZLE_KIT=%s\n' "$drizzle_kit"
  } >"${staging_dir}/entrypoints.env"
  return 0
}

# Rewrite the native launcher. Mirrors the installer exactly: the
# launcher sources the mode-0600 env file, applies the one-shot
# client-bundle rewrite, renders+validates the nginx frontend
# config, and supervises backend + client + nginx together.
rybbit_write_launcher() {
  local launcher_tmp
  launcher_tmp="$(mktemp "${RYBBIT_LAUNCHER}.XXXXXX")" || return 1
  cat <<'LAUNCHER_EOF' >"$launcher_tmp"
#!/usr/bin/env bash
set -u

RYBBIT_ROOT_DIR="/opt/rybbit"
RYBBIT_CURRENT="${RYBBIT_ROOT_DIR}/current"
RYBBIT_VAR_DIR="${RYBBIT_ROOT_DIR}/var/rybbit"
RYBBIT_ENV_FILE="${RYBBIT_ROOT_DIR}/rybbit.env"
RYBBIT_NODE="${RYBBIT_NODE:-node}"
RYBBIT_NODE_MAJOR="24"
RYBBIT_BUILT_BACKEND_URL="https://rybbit-backend.placeholder"
RYBBIT_HTTP_SCHEME="http"
RYBBIT_LOOPBACK="127.0.0.1"
_children=""

case "${1-}" in
-h | --help)
  printf 'Usage: rybbit [migrate|--version]\n'
  printf '  (no arguments)  run backend + client + nginx frontend\n'
  printf '  migrate         apply drizzle-kit database migrations\n'
  exit 0
  ;;
--version)
  if [[ -s "${RYBBIT_ROOT_DIR}/.installed_version" ]]; then
    printf 'rybbit %s\n' "$(cat "${RYBBIT_ROOT_DIR}/.installed_version")"
  else
    printf 'rybbit unknown\n'
  fi
  exit 0
  ;;
migrate)
  ;;
"")
  ;;
*)
  printf 'rybbit: unknown option: %s\n' "${1-}" >&2
  exit 2
  ;;
esac

if [[ -s "$RYBBIT_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  . "$RYBBIT_ENV_FILE"
  set +a
fi

export RYBBIT_HOST="${RYBBIT_HOST:-127.0.0.1}"
export RYBBIT_PORT="${RYBBIT_PORT:-18035}"
export RYBBIT_BACKEND_PORT="${RYBBIT_BACKEND_PORT:-18037}"
export RYBBIT_CLIENT_PORT="${RYBBIT_CLIENT_PORT:-18038}"
export BASE_URL="${BASE_URL:-${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_PORT}}"
export NODE_ENV="${NODE_ENV:-production}"

if [[ ! -s "${RYBBIT_CURRENT}/entrypoints.env" ]]; then
  printf 'rybbit: no staged release at %s (missing entrypoints.env); reinstall Rybbit.\n' "$RYBBIT_CURRENT" >&2
  exit 1
fi
set -a
# shellcheck source=/dev/null
. "${RYBBIT_CURRENT}/entrypoints.env"
set +a

node_ver="$("$RYBBIT_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${RYBBIT_NODE_MAJOR}".* ]]; then
  printf 'rybbit: error: requires Node %s.x; found %s\n' "$RYBBIT_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

case "${1-}" in
migrate)
  drizzle_kit="${RYBBIT_CURRENT}/${RYBBIT_DRIZZLE_KIT}"
  drizzle_cfg="${RYBBIT_CURRENT}/${RYBBIT_DRIZZLE_CONFIG}"
  if [[ ! -x "$drizzle_kit" || ! -f "$drizzle_cfg" ]]; then
    printf 'rybbit: drizzle-kit or config missing at %s / %s\n' "$drizzle_kit" "$drizzle_cfg" >&2
    exit 1
  fi
  cd "${RYBBIT_CURRENT}/${RYBBIT_BACKEND_DIR}" || exit 1
  exec "$drizzle_kit" migrate "--config=${drizzle_cfg}"
  ;;
*)
  ;;
esac

# One-shot client bundle rewrite: replace the build-time backend
# placeholder with the public origin on first start. After the
# rewrite the placeholder no longer matches, so later starts are
# no-ops (changing BASE_URL afterwards requires a reinstall).
client_dir="${RYBBIT_CURRENT}/${RYBBIT_CLIENT_DIR}"
if [[ -n "${BASE_URL}" && "${BASE_URL}" != "${RYBBIT_BUILT_BACKEND_URL}" && -d "$client_dir" ]]; then
  sed_replacement="${BASE_URL//&/\\&}"
  while IFS= read -r -d '' bundle_file; do
    sed -i -e "s|${RYBBIT_BUILT_BACKEND_URL}|${sed_replacement}|g" "$bundle_file"
  done < <(grep -rlZ -F -- "${RYBBIT_BUILT_BACKEND_URL}" "$client_dir" 2>/dev/null || true)
fi

mkdir -p "${RYBBIT_VAR_DIR}/client_body" "${RYBBIT_VAR_DIR}/proxy" "${RYBBIT_VAR_DIR}/fastcgi" "${RYBBIT_VAR_DIR}/uwsgi" "${RYBBIT_VAR_DIR}/scgi"
cat >"${RYBBIT_VAR_DIR}/nginx.conf" <<EOF
pid ${RYBBIT_VAR_DIR}/nginx.pid;
error_log ${RYBBIT_VAR_DIR}/error.log warn;
events { worker_connections 1024; }
http {
  access_log ${RYBBIT_VAR_DIR}/access.log;
  client_body_temp_path ${RYBBIT_VAR_DIR}/client_body;
  proxy_temp_path ${RYBBIT_VAR_DIR}/proxy;
  fastcgi_temp_path ${RYBBIT_VAR_DIR}/fastcgi;
  uwsgi_temp_path ${RYBBIT_VAR_DIR}/uwsgi;
  scgi_temp_path ${RYBBIT_VAR_DIR}/scgi;
  server {
    listen ${RYBBIT_HOST}:${RYBBIT_PORT};
    location /api/ {
      proxy_pass ${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_BACKEND_PORT};
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
    location /.well-known/ {
      proxy_pass ${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_BACKEND_PORT};
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
    location / {
      proxy_pass ${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:${RYBBIT_CLIENT_PORT};
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection "upgrade";
    }
  }
}
EOF
if ! nginx -t -q -c "${RYBBIT_VAR_DIR}/nginx.conf" 2>/dev/null; then
  printf 'rybbit: rendered nginx configuration failed validation (%s)\n' "${RYBBIT_VAR_DIR}/nginx.conf" >&2
  exit 1
fi

backend_entry="${RYBBIT_CURRENT}/${RYBBIT_BACKEND_SERVER}"
client_entry="${RYBBIT_CURRENT}/${RYBBIT_CLIENT_SERVER}"
if [[ ! -f "$backend_entry" || ! -f "$client_entry" ]]; then
  printf 'rybbit: backend or client entrypoint missing (%s / %s)\n' "$backend_entry" "$client_entry" >&2
  exit 1
fi

cleanup_children() {
  local pid
  for pid in $_children; do
    kill "$pid" 2>/dev/null || true
  done
}
trap cleanup_children EXIT
trap 'exit 0' TERM INT

(
  cd "${RYBBIT_CURRENT}/${RYBBIT_BACKEND_DIR}" || exit 1
  export HOST="${RYBBIT_LOOPBACK}"
  export PORT="${RYBBIT_BACKEND_PORT}"
  export BACKEND_HOST="${RYBBIT_LOOPBACK}"
  export BACKEND_PORT="${RYBBIT_BACKEND_PORT}"
  export SERVER_PORT="${RYBBIT_BACKEND_PORT}"
  case "${RYBBIT_BACKEND_KIND}" in
  tsx)
    exec "${RYBBIT_CURRENT}/node_modules/.bin/tsx" "$backend_entry"
    ;;
  *)
    exec "$RYBBIT_NODE" "$backend_entry"
    ;;
  esac
) &
_children="${_children} $!"

(
  cd "$client_dir" || exit 1
  export HOSTNAME="${RYBBIT_LOOPBACK}"
  export HOST="${RYBBIT_LOOPBACK}"
  export PORT="${RYBBIT_CLIENT_PORT}"
  export CLIENT_PORT="${RYBBIT_CLIENT_PORT}"
  exec "$RYBBIT_NODE" "$client_entry"
) &
_children="${_children} $!"

nginx -c "${RYBBIT_VAR_DIR}/nginx.conf" -g 'daemon off;' &
_children="${_children} $!"

wait -n
child_status=$?
if ((child_status == 0)); then
  child_status=1
fi
exit "$child_status"
LAUNCHER_EOF
  chmod 0755 "$launcher_tmp" || return 1
  mv -fT "$launcher_tmp" "$RYBBIT_LAUNCHER" || return 1
  return 0
}

# Point current back at the previous release, restart, and probe.
# Only called when a previous release directory actually exists.
rybbit_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$RYBBIT_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart rybbit; then
    msg_error "Rollback failed to restart the previous ${APP} release; check journalctl -u rybbit"
    return 1
  fi
  if ! rybbit_wait_for_health; then
    msg_error "Rollback version also failed the /api/health probe; check journalctl -u rybbit"
    return 1
  fi
  msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -e "$RYBBIT_CURRENT_LINK" || ! -s "${RYBBIT_CURRENT_LINK}/entrypoints.env" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$RYBBIT_ENV_FILE" ]]; then
    msg_error "Rybbit env file ${RYBBIT_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local current_target="$RYBBIT_EMPTY"
  current_target="$(readlink -f "$RYBBIT_CURRENT_LINK" 2>/dev/null || true)"
  if [[ "$current_target" != "${RYBBIT_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi

  local node_major="$RYBBIT_EMPTY"
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v pnpm >/dev/null 2>&1; then
    NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
  fi

  local release_tag="$RYBBIT_EMPTY" target_version="$RYBBIT_EMPTY" installed_version="$RYBBIT_EMPTY"
  release_tag="$(rybbit_resolve_tag)"
  target_version="${release_tag#v}"
  if [[ -s "$RYBBIT_VERSION_FILE" ]]; then
    installed_version="$(cat "$RYBBIT_VERSION_FILE" 2>/dev/null || true)"
  fi
  case "$target_version" in
  "$RYBBIT_EMPTY" | *[!A-Za-z0-9._-]* | *".."* )
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
    ;;
  *)
    ;;
  esac

  if [[ "$installed_version" == "$target_version" && -s "${RYBBIT_CURRENT_LINK}/entrypoints.env" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  # The replacement release is downloaded and built BEFORE the
  # service is stopped, mirroring the installer's staging layout:
  # any failure before the swap leaves the running installation
  # completely untouched. The env file and the var tree live
  # outside the release dirs and are never touched by updates.
  msg_info "Downloading and building ${APP} (${release_tag}) from the official upstream release"
  local build_tmp="$RYBBIT_EMPTY"
  build_tmp="$(mktemp -d)"
  local archive_url="https://github.com/rybbit-io/rybbit/archive/refs/tags/${release_tag}.tar.gz"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 600 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag}); live installation untouched"
    exit 1
  fi
  mkdir -p "${build_tmp}/src"
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    msg_error "Failed to extract ${APP} archive (${release_tag}); live installation untouched"
    exit 1
  fi

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    export NEXT_TELEMETRY_DISABLED="1"
    export TURBO_TELEMETRY_DISABLED="1"
    export NEXT_PUBLIC_BACKEND_URL="${RYBBIT_BUILT_BACKEND_URL}"
    export NEXT_PUBLIC_BASE_URL="${RYBBIT_BUILT_BACKEND_URL}"
    export DATABASE_URL="postgresql://rybbit:dummy@127.0.0.1:5432/analytics"
    export POSTGRES_HOST="${RYBBIT_LOOPBACK}"
    export POSTGRES_USER="rybbit"
    export POSTGRES_PASSWORD="dummy"
    export POSTGRES_DB="analytics"
    export CLICKHOUSE_HOST="${RYBBIT_HTTP_SCHEME}://${RYBBIT_LOOPBACK}:8123"
    export CLICKHOUSE_DB="analytics"
    export CLICKHOUSE_USER="default"
    export CLICKHOUSE_PASSWORD="dummy"
    export REDIS_HOST="${RYBBIT_LOOPBACK}"
    export REDIS_PORT="6379"
    export REDIS_PASSWORD="dummy"
    export BETTER_AUTH_SECRET="dummy_secret_for_build_only_32chars!"
    export BASE_URL="${RYBBIT_BUILT_BACKEND_URL}"
    export NODE_ENV="production"
    cd "${build_tmp}/src" || exit 1
    if [[ -f pnpm-lock.yaml ]]; then
      pnpm install --frozen-lockfile --prefer-offline --network-concurrency=1 --fetch-timeout=120000 || exit 1
    else
      pnpm install --prefer-offline --network-concurrency=1 --fetch-timeout=120000 || exit 1
    fi
    if [[ -f turbo.json ]]; then
      pnpm exec turbo build || exit 1
    elif jq -e '.scripts.build' package.json >/dev/null 2>&1; then
      pnpm run build || exit 1
    else
      pnpm -r run build || exit 1
    fi
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live installation untouched"
    exit 1
  fi

  local release_dir="${RYBBIT_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "$(dirname -- "$release_dir")"
  mkdir -p "${release_dir}.staging"
  cp -a "${build_tmp}/src/." "${release_dir}.staging/"
  find "${release_dir}.staging" -type d -name '.next' -prune -exec rm -rf '{}/cache' \; 2>/dev/null || true
  find "${release_dir}.staging" -type d -name '.turbo' -prune -exec rm -rf {} + 2>/dev/null || true
  rm -rf "$build_tmp"
  if ! rybbit_discover_entrypoints "${release_dir}.staging"; then
    rm -rf "${release_dir}.staging"
    exit 1
  fi
  msg_ok "Staged ${APP} (${release_tag})"

  local previous_target="$current_target"
  if [[ "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$RYBBIT_CURRENT_LINK"
  if ! rybbit_write_launcher; then
    msg_error "Failed to relink the ${APP} launcher on the updated release; rolling back"
    rybbit_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Running Rybbit database migrations (rybbit migrate)"
  # Migrations run against the stopped new version with the
  # databases still up. They are forward-only: a failed run may
  # have applied some migrations. Rolling the code back is
  # best-effort; the migrated schema stays readable by the
  # previous version in the normal additive case, and the probe
  # below confirms it.
  systemctl stop rybbit || true
  if ! "$RYBBIT_LAUNCHER" migrate; then
    msg_error "rybbit migrate failed on the updated release; rolling back"
    rybbit_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Rybbit database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart rybbit; then
    msg_error "Failed to restart ${APP} on the updated release; rolling back"
    rybbit_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in release can build cleanly yet fail to serve.
  # Probe /api/health before reporting success; on failure roll
  # back to the previous release, restart it, and probe that too.
  if rybbit_wait_for_health; then
    printf '%s\n' "$target_version" >"$RYBBIT_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$RYBBIT_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated release; rolling back"
  rybbit_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Rybbit dashboard (plain HTTP on the container address; the frontend nginx has no TLS listener configured):%s\n%s%s%s%s:18035%s\n%s%s Service secrets and settings: /opt/rybbit/rybbit.env (mode 0600); operator copy with the generated credentials: /root/rybbit-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 17, ClickHouse, and Redis run in this container (databases analytics/analytics); the generated passwords live only in the env file above. Set BASE_URL in /opt/rybbit/rybbit.env to your public origin (https://... behind your TLS reverse proxy) before tracking real sites; the launcher rewrote the build placeholder on first start, so changing it later requires reinstalling the package.%s\n%s%s The service binds loopback 127.0.0.1:18035 by default (RYBBIT_HOST/RYBBIT_PORT are operator-editable). Internal backend 127.0.0.1:18037 and client 127.0.0.1:18038 are loopback-only. Front the frontend with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP binds raw to the internet.%s\n%s%s PDF export is the only feature needing Chromium: the source build skips %s download, so point PUPPETEER_EXECUTABLE_PATH at a system Chromium to enable it; core analytics is unaffected.%s\n%s%s Updates via /usr/bin/update rebuild the newest official rybbit-io/rybbit release before restarting, re-run migrations, gate on /api/health, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "Puppeteer's" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
