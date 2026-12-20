#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tldraw/tldraw

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# tldraw (tldraw/tldraw templates/simple-server-example) built natively from
# GitHub release source on Node.js 24, serving the bundled Vite client and
# Fastify/WebSocket sync server on loopback 127.0.0.1:18113 by default.
TLDRAW_VERSION="${TLDRAW_VERSION:-latest}"
TLDRAW_HOST="${TLDRAW_HOST:-${var_tldraw_host:-127.0.0.1}}"
TLDRAW_PORT="${TLDRAW_PORT:-${var_tldraw_port:-18113}}"

TLDRAW_BASE_DIR="/opt/tldraw"
TLDRAW_RELEASES_DIR="${TLDRAW_BASE_DIR}/releases"
TLDRAW_CURRENT_LINK="${TLDRAW_BASE_DIR}/current"
TLDRAW_VAR_DIR="${TLDRAW_BASE_DIR}/var/tldraw"
TLDRAW_ENV_FILE="${TLDRAW_BASE_DIR}/tldraw.env"
TLDRAW_VERSION_FILE="${TLDRAW_BASE_DIR}/.installed_version"
TLDRAW_LAUNCHER="/usr/local/bin/tldraw"

tldraw_host_valid() {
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

tldraw_port_valid() {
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

if ! tldraw_port_valid TLDRAW_PORT "$TLDRAW_PORT"; then
  exit 1
fi
if ! tldraw_host_valid "$TLDRAW_HOST"; then
  msg_error "Invalid TLDRAW_HOST value: $TLDRAW_HOST"
  exit 1
fi
if [[ "$TLDRAW_VERSION" != "latest" && (! "$TLDRAW_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$TLDRAW_VERSION" == *".."*) ]]; then
  msg_error "Invalid TLDRAW_VERSION value: $TLDRAW_VERSION"
  exit 1
fi

tldraw_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$TLDRAW_ENV_FILE" 2>/dev/null | tail -n 1
}

tldraw_env_host() {
  local host=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    host="$(tldraw_env_value TLDRAW_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$TLDRAW_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

tldraw_env_port() {
  local port=""
  if [[ -s "$TLDRAW_ENV_FILE" ]]; then
    port="$(tldraw_env_value TLDRAW_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$TLDRAW_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$TLDRAW_PORT"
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
  probe_host="$(tldraw_probe_host "$(tldraw_env_host)")"
  port="$(tldraw_env_port)"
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

tldraw_resolve_tag() {
  if [[ "$TLDRAW_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${TLDRAW_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/tldraw/tldraw/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

tldraw_patch_template() {
  local tpl="$1" ver="$2"
  node - "$tpl" "$ver" <<'NODEPATCH'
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

fs.writeFileSync(
  path.join(tpl, "tsconfig.json"),
  JSON.stringify(
    {
      compilerOptions: {
        target: "ES2022",
        module: "ESNext",
        moduleResolution: "Bundler",
        jsx: "react-jsx",
        strict: true,
        skipLibCheck: true,
        noEmit: true,
        types: ["node"]
      },
      include: ["src"]
    },
    null,
    2
  ) + "\n",
  "utf8"
);

const serverPath = path.join(tpl, "src/server/server.ts");
let serverTs = fs.readFileSync(serverPath, "utf8");
const staticShim = `import type { FastifyReply } from 'fastify'
import { readFile, stat } from 'node:fs/promises'
import { extname, resolve, sep } from 'node:path'

const PORT = Number(process.env.TLDRAW_PORT ?? 5858)
const HOST = process.env.TLDRAW_HOST ?? '127.0.0.1'
const STATIC_DIR = resolve(process.env.TLDRAW_STATIC_DIR ?? './dist')
const MIME_TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.gif': 'image/gif',
  '.webp': 'image/webp',
  '.ico': 'image/x-icon',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
  '.ttf': 'font/ttf',
  '.map': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
}

async function serveStaticFile(pathname: string, reply: FastifyReply) {
  let decoded: string
  try {
    decoded = decodeURIComponent(pathname)
  } catch {
    return reply.code(400).send('Bad Request')
  }
  if (decoded.includes('\\0')) {
    return reply.code(400).send('Bad Request')
  }
  let target = resolve(STATIC_DIR, \`.\${decoded}\`)
  if (target !== STATIC_DIR && !target.startsWith(\`\${STATIC_DIR}\${sep}\`)) {
    return reply.code(403).send('Forbidden')
  }
  let info = await stat(target).catch(() => null)
  if (!info || !info.isFile()) {
    target = resolve(STATIC_DIR, 'index.html')
    info = await stat(target).catch(() => null)
    if (!info || !info.isFile()) {
      return reply.code(404).send('Not Found')
    }
  }
  const data = await readFile(target)
  return reply
    .header('Content-Type', MIME_TYPES[extname(target).toLowerCase()] ?? 'application/octet-stream')
    .header('X-Content-Type-Options', 'nosniff')
    .send(data)
}`;

serverTs = serverTs.replace("const PORT = 5858", staticShim);
serverTs = serverTs.replace(
  "app.listen({ port: PORT }, (err) => {",
  `app.setNotFoundHandler((req, reply) => {
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    return reply.code(404).send({ error: 'Not Found' })
  }
  const pathname = new URL(req.url, 'http://localhost').pathname
  return serveStaticFile(pathname, reply)
})

app.listen({ host: HOST, port: PORT }, (err) => {`
);
fs.writeFileSync(serverPath, serverTs, "utf8");

const roomsPath = path.join(tpl, "src/server/rooms.ts");
fs.writeFileSync(
  roomsPath,
  fs.readFileSync(roomsPath, "utf8").replace("const DIR = './.rooms'", "const DIR = process.env.TLDRAW_ROOMS_DIR || './.rooms'"),
  "utf8"
);

const assetsPath = path.join(tpl, "src/server/assets.ts");
let assetsTs = fs.readFileSync(assetsPath, "utf8");
assetsTs = assetsTs
  .replace(
    "const DIR = resolve('./.assets')",
    "const DIR = resolve(process.env.TLDRAW_ASSETS_DIR || './.assets')\nfunction assetPath(id: string) { return join(DIR, Buffer.from(id, 'utf8').toString('base64url')) }"
  )
  .replace("await writeFile(join(DIR, id), stream)", "await writeFile(assetPath(id), stream)")
  .replace("return await readFile(join(DIR, id))", "return await readFile(assetPath(id))");
fs.writeFileSync(assetsPath, assetsTs, "utf8");

const appTsxPath = path.join(tpl, "src/client/App.tsx");
fs.writeFileSync(
  appTsxPath,
  fs.readFileSync(appTsxPath, "utf8").replace("const WORKER_URL = `http://localhost:5858`", "const WORKER_URL = window.location.origin"),
  "utf8"
);

const indexHtmlPath = path.join(tpl, "src/client/index.html");
fs.writeFileSync(
  indexHtmlPath,
  fs.readFileSync(indexHtmlPath, "utf8").replace("<title>tldraw node server example</title>", "<title>tldraw</title>"),
  "utf8"
);
NODEPATCH
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "tldraw requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving tldraw upstream release"
RELEASE_TAG="$(tldraw_resolve_tag)" || {
  msg_error "Failed to resolve latest tldraw/tldraw release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved tldraw (${RELEASE_TAG})"

msg_info "Building tldraw (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/tldraw/tldraw/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download tldraw archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

TPL_DIR="${BUILD_TMP}/src/templates/simple-server-example"
if [[ ! -f "${TPL_DIR}/package.json" ]]; then
  msg_error "Upstream archive missing templates/simple-server-example/package.json"
  exit 1
fi

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export npm_config_cache="${BUILD_TMP}/npm-cache"
  cd "$TPL_DIR"
  tldraw_patch_template "$TPL_DIR" "$TARGET_VERSION"
  $STD npm install --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD ./node_modules/.bin/vite build
  $STD ./node_modules/.bin/esbuild src/server/server.ts --bundle --platform=node --format=esm --packages=external --outfile=server.mjs
  $STD npm prune --omit=dev --no-audit --no-fund
)

if [[ ! -f "${TPL_DIR}/src/client/dist/index.html" ]] || [[ ! -f "${TPL_DIR}/server.mjs" ]]; then
  msg_error "tldraw build did not produce dist/index.html and server.mjs"
  exit 1
fi

RELEASE_DIR="${TLDRAW_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/app/dist"
cp -a "${TPL_DIR}/src/client/dist/." "${RELEASE_DIR}.staging/app/dist/"
cp -f "${TPL_DIR}/server.mjs" "${TPL_DIR}/package.json" "${RELEASE_DIR}.staging/app/"
cp -a "${TPL_DIR}/node_modules" "${RELEASE_DIR}.staging/app/"
rm -rf "${RELEASE_DIR}.staging/app/node_modules/.bin"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$TLDRAW_CURRENT_LINK"
msg_ok "Built tldraw (${RELEASE_TAG})"

msg_info "Installing native tldraw launcher"
_launcher_tmp="$(mktemp "${TLDRAW_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

TLDRAW_BASE_DIR="/opt/tldraw"
TLDRAW_CURRENT="${TLDRAW_BASE_DIR}/current"
TLDRAW_APP="${TLDRAW_CURRENT}/app"
TLDRAW_NODE="${TLDRAW_NODE:-node}"
TLDRAW_NODE_MAJOR="24"
TLDRAW_VAR_DEFAULT="${TLDRAW_BASE_DIR}/var/tldraw"

case "${1:-}" in
-h | --help)
  printf 'Usage: tldraw [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${TLDRAW_BASE_DIR}/.installed_version" ]]; then
    printf 'tldraw %s\n' "$(cat "${TLDRAW_BASE_DIR}/.installed_version")"
  else
    printf 'tldraw unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'tldraw: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

node_ver="$("$TLDRAW_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${TLDRAW_NODE_MAJOR}".* ]]; then
  printf 'tldraw: error: requires Node %s.x; found %s\n' "$TLDRAW_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

export TLDRAW_HOST="${TLDRAW_HOST:-127.0.0.1}"
export TLDRAW_PORT="${TLDRAW_PORT:-18113}"
export TLDRAW_VAR="${TLDRAW_VAR:-$TLDRAW_VAR_DEFAULT}"
export TLDRAW_ROOMS_DIR="${TLDRAW_ROOMS_DIR:-${TLDRAW_VAR}/rooms}"
export TLDRAW_ASSETS_DIR="${TLDRAW_ASSETS_DIR:-${TLDRAW_VAR}/assets}"
export TLDRAW_STATIC_DIR="${TLDRAW_STATIC_DIR:-${TLDRAW_APP}/dist}"

mkdir -p "$TLDRAW_ROOMS_DIR" "$TLDRAW_ASSETS_DIR"
cd "$TLDRAW_APP"
exec "$TLDRAW_NODE" server.mjs
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$TLDRAW_LAUNCHER"
msg_ok "Installed native tldraw launcher"

msg_info "Creating tldraw state directory and service environment"
mkdir -p "${TLDRAW_VAR_DIR}/rooms" "${TLDRAW_VAR_DIR}/assets"
chmod 700 "$TLDRAW_VAR_DIR" "${TLDRAW_VAR_DIR}/rooms" "${TLDRAW_VAR_DIR}/assets"

if [[ -s "$TLDRAW_ENV_FILE" ]]; then
  msg_info "Existing ${TLDRAW_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# tldraw service environment (systemd EnvironmentFile, mode 0600).\n'
      printf 'TLDRAW_HOST=%s\n' "$TLDRAW_HOST"
      printf 'TLDRAW_PORT=%s\n' "$TLDRAW_PORT"
      printf 'TLDRAW_VAR=%s\n' "$TLDRAW_VAR_DIR"
      printf 'TLDRAW_ROOMS_DIR=%s/rooms\n' "$TLDRAW_VAR_DIR"
      printf 'TLDRAW_ASSETS_DIR=%s/assets\n' "$TLDRAW_VAR_DIR"
    } >"$TLDRAW_ENV_FILE"
  )
  msg_ok "Seeded ${TLDRAW_ENV_FILE} (mode 0600)"
fi
chmod 600 "$TLDRAW_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/tldraw.service
[Unit]
Description=tldraw self-hosted whiteboard (simple-server-example)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${TLDRAW_ENV_FILE}
ExecStart=${TLDRAW_LAUNCHER}
WorkingDirectory=${TLDRAW_BASE_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${TLDRAW_VAR_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q tldraw
systemctl restart tldraw
msg_ok "Created Service"

msg_info "Waiting for tldraw health probe"
if ! tldraw_wait_for_health; then
  msg_error "tldraw did not pass GET / on $(tldraw_probe_host "$(tldraw_env_host)"):$(tldraw_env_port)"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$TLDRAW_VERSION_FILE"
msg_ok "tldraw health probe passed"

motd_ssh
customize
cleanup_lxc
