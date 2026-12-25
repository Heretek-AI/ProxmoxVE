#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tldraw/tldraw

APP="tldraw"
var_tags="${var_tags:-canvas;whiteboard;collaboration}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_tldraw_host="${var_tldraw_host:-}"
export var_tldraw_port="${var_tldraw_port:-}"

header_info "$APP"
variables
NSAPP="tldraw"
var_install="${NSAPP}-install"
color
catch_errors

readonly TLDRAW_DEFAULT_HOST="127.0.0.1"
readonly TLDRAW_DEFAULT_PORT="18113"
TLDRAW_BASE_DIR="/opt/tldraw"
TLDRAW_RELEASES_DIR="${TLDRAW_BASE_DIR}/releases"
TLDRAW_CURRENT_LINK="${TLDRAW_BASE_DIR}/current"
TLDRAW_ENV_FILE="${TLDRAW_BASE_DIR}/tldraw.env"
TLDRAW_VERSION_FILE="${TLDRAW_BASE_DIR}/.installed_version"

tldraw_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$TLDRAW_ENV_FILE" 2>/dev/null | tail -n 1
}

tldraw_config_host() {
  local host=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    host="$(tldraw_env_value TLDRAW_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$TLDRAW_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

tldraw_config_port() {
  local port=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    port="$(tldraw_env_value TLDRAW_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$TLDRAW_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$TLDRAW_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

tldraw_probe_host() {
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

tldraw_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'id="root"'* ]]
}

tldraw_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(tldraw_probe_host "$(tldraw_config_host)")"
  port="$(tldraw_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if tldraw_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

tldraw_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$TLDRAW_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart tldraw; then
    msg_error "tldraw rollback failed to restart the previous release"
    return 1
  fi
  if ! tldraw_wait_for_health; then
    msg_error "tldraw rollback restarted but failed the GET / probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$TLDRAW_BASE_DIR" || ! -e "$TLDRAW_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${TLDRAW_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${TLDRAW_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$TLDRAW_ENV_FILE" ]]; then
    msg_error "Required ${TLDRAW_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp="" tpl_dir=""
  if [[ -s "$TLDRAW_VERSION_FILE" ]]; then
    installed_version="$(cat "$TLDRAW_VERSION_FILE")"
  fi

  msg_info "Checking upstream tldraw release"
  if [[ -n "${TLDRAW_VERSION:-}" && "${TLDRAW_VERSION}" != "latest" ]]; then
    release_tag="v${TLDRAW_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/tldraw/tldraw/releases/latest")" || {
      msg_error "Failed to query upstream tldraw/tldraw release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${TLDRAW_CURRENT_LINK}/app/server.mjs" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/tldraw/tldraw/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"
  tpl_dir="${build_tmp}/src/templates/simple-server-example"

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    export npm_config_cache="${build_tmp}/npm-cache"
    cd "$tpl_dir"
    node - "$tpl_dir" "$target_version" <<'NODEPATCH'
const fs = require("fs");
const path = require("path");
const tpl = process.argv[2];
const ver = process.argv[3];
const pkgPath = path.join(tpl, "package.json");
const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
for (const [k, v] of Object.entries(pkg.dependencies || {})) {
  if (v === "workspace:*") pkg.dependencies[k] = ver;
}
pkg.devDependencies = pkg.devDependencies || {};
for (const name of ["@tldraw/sync", "@vitejs/plugin-react", "react", "react-dom", "react-router-dom", "tldraw", "vite"]) {
  if (Object.prototype.hasOwnProperty.call(pkg.dependencies, name)) {
    pkg.devDependencies[name] = pkg.dependencies[name];
    delete pkg.dependencies[name];
  }
}
fs.writeFileSync(pkgPath, JSON.stringify(pkg, null, 2) + "\n", "utf8");
fs.writeFileSync(path.join(tpl, "tsconfig.json"), JSON.stringify({ compilerOptions: { target: "ES2022", module: "ESNext", moduleResolution: "Bundler", jsx: "react-jsx", strict: true, skipLibCheck: true, noEmit: true, types: ["node"] }, include: ["src"] }, null, 2) + "\n", "utf8");
const serverPath = path.join(tpl, "src/server/server.ts");
let serverTs = fs.readFileSync(serverPath, "utf8");
const staticShim = `import type { FastifyReply } from 'fastify'
import { readFile, stat } from 'node:fs/promises'
import { extname, resolve, sep } from 'node:path'
const PORT = Number(process.env.TLDRAW_PORT ?? 5858)
const HOST = process.env.TLDRAW_HOST ?? '127.0.0.1'
const STATIC_DIR = resolve(process.env.TLDRAW_STATIC_DIR ?? './dist')
const MIME_TYPES: Record<string, string> = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.mjs': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.json': 'application/json; charset=utf-8', '.svg': 'image/svg+xml', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.webp': 'image/webp', '.ico': 'image/x-icon', '.woff': 'font/woff', '.woff2': 'font/woff2', '.ttf': 'font/ttf', '.map': 'application/json; charset=utf-8', '.wasm': 'application/wasm' }
async function serveStaticFile(pathname: string, reply: FastifyReply) {
  let decoded: string; try { decoded = decodeURIComponent(pathname) } catch { return reply.code(400).send('Bad Request') }
  if (decoded.includes('\\0')) return reply.code(400).send('Bad Request')
  let target = resolve(STATIC_DIR, \`.\${decoded}\`)
  if (target !== STATIC_DIR && !target.startsWith(\`\${STATIC_DIR}\${sep}\`)) return reply.code(403).send('Forbidden')
  let info = await stat(target).catch(() => null)
  if (!info || !info.isFile()) { target = resolve(STATIC_DIR, 'index.html'); info = await stat(target).catch(() => null); if (!info || !info.isFile()) return reply.code(404).send('Not Found') }
  return reply.header('Content-Type', MIME_TYPES[extname(target).toLowerCase()] ?? 'application/octet-stream').header('X-Content-Type-Options', 'nosniff').send(await readFile(target))
}`;
serverTs = serverTs.replace("const PORT = 5858", staticShim).replace("app.listen({ port: PORT }, (err) => {", "app.setNotFoundHandler((req, reply) => { if (req.method !== 'GET' && req.method !== 'HEAD') return reply.code(404).send({ error: 'Not Found' }); return serveStaticFile(new URL(req.url, 'http://localhost').pathname, reply) })\napp.listen({ host: HOST, port: PORT }, (err) => {");
fs.writeFileSync(serverPath, serverTs, "utf8");
const roomsPath = path.join(tpl, "src/server/rooms.ts");
fs.writeFileSync(roomsPath, fs.readFileSync(roomsPath, "utf8").replace("const DIR = './.rooms'", "const DIR = process.env.TLDRAW_ROOMS_DIR || './.rooms'"), "utf8");
const assetsPath = path.join(tpl, "src/server/assets.ts");
fs.writeFileSync(assetsPath, fs.readFileSync(assetsPath, "utf8").replace("const DIR = resolve('./.assets')", "const DIR = resolve(process.env.TLDRAW_ASSETS_DIR || './.assets')\nfunction assetPath(id: string) { return join(DIR, Buffer.from(id, 'utf8').toString('base64url')) }").replace("await writeFile(join(DIR, id), stream)", "await writeFile(assetPath(id), stream)").replace("return await readFile(join(DIR, id))", "return await readFile(assetPath(id))"), "utf8");
const appTsxPath = path.join(tpl, "src/client/App.tsx");
fs.writeFileSync(appTsxPath, fs.readFileSync(appTsxPath, "utf8").replace("const WORKER_URL = `http://localhost:5858`", "const WORKER_URL = window.location.origin"), "utf8");
const idxPath = path.join(tpl, "src/client/index.html");
fs.writeFileSync(idxPath, fs.readFileSync(idxPath, "utf8").replace("<title>tldraw node server example</title>", "<title>tldraw</title>"), "utf8");
NODEPATCH
    $STD npm install --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
    $STD ./node_modules/.bin/vite build
    $STD ./node_modules/.bin/esbuild src/server/server.ts --bundle --platform=node --format=esm --packages=external --outfile=server.mjs
    $STD npm prune --omit=dev --no-audit --no-fund
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  release_dir="${TLDRAW_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/app/dist"
  cp -a "${tpl_dir}/src/client/dist/." "${release_dir}.staging/app/dist/"
  cp -f "${tpl_dir}/server.mjs" "${tpl_dir}/package.json" "${release_dir}.staging/app/"
  cp -a "${tpl_dir}/node_modules" "${release_dir}.staging/app/"
  rm -rf "${release_dir}.staging/app/node_modules/.bin"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$TLDRAW_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$TLDRAW_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart tldraw; then
    msg_error "Service restart failed on updated release; rolling back"
    tldraw_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if tldraw_wait_for_health; then
    printf '%s\n' "$target_version" >"$TLDRAW_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$TLDRAW_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass GET / on the updated release; rolling back"
  tldraw_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s tldraw whiteboard (plain HTTP on loopback/configured address):%s\n%s%s Service env: /opt/tldraw/tldraw.env (mode 0600, preserved across updates); SQLite rooms and assets live under /opt/tldraw/var/tldraw.%s\n%s%s No built-in authentication exists: keep loopback 127.0.0.1:18113 and front with an authenticating TLS reverse proxy.%s\n%s%s Updates via /usr/bin/update build the latest tldraw release before restarting, gate on GET /, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
