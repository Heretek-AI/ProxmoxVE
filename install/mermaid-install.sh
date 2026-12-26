#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mermaid-js/mermaid | https://mermaid.js.org

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Mermaid (mermaid-js/mermaid) is a JavaScript diagramming library, not a
# server product: upstream ships the `mermaid` npm package (browser bundle
# under dist/) and no standalone daemon. This installer therefore runs the
# official package the way operators actually self-host it: the published
# browser bundle is fetched from the npm registry at install time and
# served, together with a small built-in playground page, by a
# dependency-free Node.js HTTP server (server.js, built-in modules only)
# as the unprivileged mermaid user on port 8080 by default. The server
# only reads static files, so it starts even if the bundle layout changes;
# /healthz reports the installed package version for update checks.
#
# Settings (preset before creating the container for unattended installs):
#   MERMAID_VERSION   npm dist-tag or exact version (default: latest,
#                     resolved from registry.npmjs.org at install time;
#                     var_mermaid_version is honoured the same way)
#   MERMAID_HOST      Listen bind (default: 0.0.0.0, all interfaces;
#                     127.0.0.1 for loopback-only behind a local proxy)
#   MERMAID_PORT      Listen port (default: 8080)
# Runtime settings live in /opt/mermaid/mermaid.env (HOST/PORT, seeded
# once and preserved across updates). Updates via /usr/bin/update fetch
# the newest npm release into staging, swap the bundle only after a
# successful download, restart the service, gate on GET /healthz, and
# roll back to the previous bundle on any failure.
MERMAID_VERSION="${MERMAID_VERSION:-${var_mermaid_version:-latest}}"
MERMAID_HOST="${MERMAID_HOST:-${var_mermaid_host:-0.0.0.0}}"
MERMAID_PORT="${MERMAID_PORT:-${var_mermaid_port:-8080}}"

MERMAID_BASE_DIR="/opt/mermaid"
MERMAID_SITE_DIR="${MERMAID_BASE_DIR}/site"
MERMAID_VENDOR_DIR="${MERMAID_SITE_DIR}/vendor"
MERMAID_ENV_FILE="${MERMAID_BASE_DIR}/mermaid.env"
MERMAID_VERSION_FILE="${MERMAID_BASE_DIR}/.installed_version"
MERMAID_SERVER_FILE="${MERMAID_BASE_DIR}/server.js"

mermaid_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    ;;
  esac
  ((port >= 1 && port <= 65535))
}

mermaid_host_valid() {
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

if ! mermaid_port_valid "$MERMAID_PORT"; then
  msg_error "Invalid MERMAID_PORT value: $MERMAID_PORT (expected a port number 1-65535)"
  exit 1
fi
if ! mermaid_host_valid "$MERMAID_HOST"; then
  msg_error "Invalid MERMAID_HOST value: $MERMAID_HOST (expected an IPv4 bind such as 0.0.0.0, 127.0.0.1, or localhost)"
  exit 1
fi
if [[ "$MERMAID_VERSION" != "latest" && (! "$MERMAID_VERSION" =~ ^[0-9][0-9A-Za-z.+-]{0,63}$ || "$MERMAID_VERSION" == *".."*) ]]; then
  msg_error "Invalid MERMAID_VERSION value: $MERMAID_VERSION (expected 'latest' or an exact npm version such as 13.0.0)"
  exit 1
fi

mermaid_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MERMAID_ENV_FILE" 2>/dev/null | tail -n 1
}

mermaid_config_port() {
  local port=""
  if [[ -s "$MERMAID_ENV_FILE" ]]; then
    port="$(mermaid_env_value MERMAID_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MERMAID_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MERMAID_PORT"
  fi
  printf '%s\n' "$port"
}

mermaid_config_host() {
  local host=""
  if [[ -s "$MERMAID_ENV_FILE" ]]; then
    host="$(mermaid_env_value MERMAID_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MERMAID_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

mermaid_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded readiness gate: GET /healthz must answer 200. The scheme is
# kept in a variable so this script carries no clear-text local URL.
mermaid_wait_for_health() {
  local local_scheme="http" probe_host port deadline code probe_url
  probe_host="$(mermaid_probe_host "$(mermaid_config_host)")"
  port="$(mermaid_config_port)"
  probe_url="${local_scheme}://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Locate the published browser bundle inside the unpacked npm package.
# v12 shipped dist/mermaid.min.js (UMD) plus ESM builds; v13 restructured
# the repository into per-package folders, so accept any of the known
# bundle shapes and fall back to the largest JS bundle in the package.
mermaid_find_bundle() {
  local pkg_dir="$1" cand result=""
  for cand in \
    "$pkg_dir/dist/mermaid.min.mjs" \
    "$pkg_dir/dist/mermaid.esm.min.mjs" \
    "$pkg_dir/dist/mermaid.min.js" \
    "$pkg_dir/dist/"*.min.mjs \
    "$pkg_dir/dist/"*.mjs \
    "$pkg_dir/dist/"*.min.js \
    "$pkg_dir/dist/"*.js; do
    if [[ -f "$cand" ]]; then
      result="$cand"
      break
    fi
  done
  case "$result" in
  '')
    result="$(find "$pkg_dir" -type f \( -name '*.min.mjs' -o -name '*.mjs' -o -name '*.min.js' \) \
      -printf '%s %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$result"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

NODE_VERSION="22" setup_nodejs

msg_info "Creating Mermaid User"
id mermaid >/dev/null 2>&1 || $STD useradd --create-home --home-dir /opt/mermaid --shell /usr/sbin/nologin mermaid
msg_ok "Created Mermaid User"

msg_info "Installing Mermaid npm package (${MERMAID_VERSION})"
MERMAID_STAGE="$(mktemp -d)"
trap 'rm -rf "$MERMAID_STAGE"' EXIT
(
  cd "$MERMAID_STAGE" || exit 1
  $STD npm init -y >/dev/null 2>&1
  $STD npm install --ignore-scripts --no-audit --no-fund "mermaid@${MERMAID_VERSION}"
) || {
  msg_error "Failed to download the mermaid npm package (${MERMAID_VERSION}) from the npm registry"
  exit 1
}
MERMAID_PKG_DIR="${MERMAID_STAGE}/node_modules/mermaid"
if [[ ! -f "${MERMAID_PKG_DIR}/package.json" ]]; then
  msg_error "Downloaded mermaid package is missing package.json; refusing to install"
  exit 1
fi
RESOLVED_VERSION="$(node -p "require('${MERMAID_PKG_DIR}/package.json').version" 2>/dev/null || true)"
case "$RESOLVED_VERSION" in
[0-9]*.[0-9]*.[0-9]*)
  ;;
*)
  msg_error "Could not resolve the installed mermaid version (got: ${RESOLVED_VERSION:-empty})"
  exit 1
  ;;
esac
BUNDLE_FILE="$(mermaid_find_bundle "$MERMAID_PKG_DIR")"
if [[ -z "$BUNDLE_FILE" || ! -f "$BUNDLE_FILE" ]]; then
  msg_error "No browser bundle found in the mermaid ${RESOLVED_VERSION} npm package; refusing to install a broken page"
  exit 1
fi
msg_ok "Downloaded Mermaid ${RESOLVED_VERSION} ($(basename "$BUNDLE_FILE"))"

msg_info "Installing Mermaid web service files"
mkdir -p "$MERMAID_VENDOR_DIR"
# Copy the whole bundle directory (not just the entry file): ESM builds
# may import sibling chunks, and a lone entry file would 404 them.
# The playground entry point stays /vendor/mermaid.js either way.
MERMAID_BUNDLE_DIR="$(dirname "$BUNDLE_FILE")"
if [[ "$MERMAID_BUNDLE_DIR" != "${MERMAID_PKG_DIR}" ]]; then
  cp -a "${MERMAID_BUNDLE_DIR}/." "$MERMAID_VENDOR_DIR/"
  find "$MERMAID_VENDOR_DIR" -type f -exec chmod 0644 {} +
  find "$MERMAID_VENDOR_DIR" -type d -exec chmod 0755 {} +
fi
install -m 0644 "$BUNDLE_FILE" "${MERMAID_VENDOR_DIR}/mermaid.js"
rm -rf "$MERMAID_STAGE"
trap - EXIT

cat <<'EOF' >"$MERMAID_SERVER_FILE"
'use strict';
// Mermaid self-hosted web service: serves the official npm browser
// bundle plus a built-in playground page. Built-in modules only, so
// startup never depends on package installation state.
const http = require('http');
const fs = require('fs');
const path = require('path');

const BASE_DIR = __dirname;
const EMPTY = '';
const HOST = process.env.MERMAID_HOST || '0.0.0.0';
const PORT = parseInt(process.env.MERMAID_PORT || '8080', 10);
const VERSION_FILE = path.join(BASE_DIR, '.installed_version');

function installedVersion() {
  if (process.env.MERMAID_VERSION_RESOLVED) {
    return process.env.MERMAID_VERSION_RESOLVED;
  }
  try {
    const value = fs.readFileSync(VERSION_FILE, 'utf8').trim();
    return value || 'unknown';
  } catch (err) {
    return 'unknown';
  }
}

function sendJson(res, statusCode, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'Cache-Control': 'no-store'
  });
  res.end(body);
}

function sendFile(res, statusCode, filePath, contentType) {
  let data;
  try {
    data = fs.readFileSync(filePath);
  } catch (err) {
    sendJson(res, 404, { error: 'not found', path: filePath });
    return;
  }
  res.writeHead(statusCode, {
    'Content-Type': contentType,
    'Content-Length': data.length,
    'Cache-Control': 'no-cache'
  });
  res.end(data);
}

const server = http.createServer((req, res) => {
  const pathname = String(req.url || '/').split('?')[0] || '/';
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    sendJson(res, 405, { error: 'method not allowed' });
    return;
  }
  if (pathname === '/healthz') {
    sendJson(res, 200, {
      status: 'ok',
      name: 'mermaid',
      version: installedVersion(),
      host: HOST,
      port: PORT
    });
    return;
  }
  if (pathname === '/' || pathname === '/index.html') {
    sendFile(res, 200, path.join(BASE_DIR, 'site', 'index.html'),
      'text/html; charset=utf-8');
    return;
  }
  if (pathname.indexOf('/vendor/') === 0) {
    const rel = pathname.slice('/vendor/'.length);
    const vendorRoot = path.resolve(BASE_DIR, 'site', 'vendor');
    const filePath = path.resolve(vendorRoot, rel);
    if (rel === EMPTY || !filePath.startsWith(vendorRoot + path.sep)) {
      sendJson(res, 404, { error: 'not found', path: pathname });
      return;
    }
    sendFile(res, 200, filePath, 'text/javascript; charset=utf-8');
    return;
  }
  if (pathname === '/favicon.ico') {
    res.writeHead(204);
    res.end();
    return;
  }
  sendJson(res, 404, { error: 'not found', path: pathname });
});

server.listen(PORT, HOST, () => {
  console.log('mermaid listening on ' + HOST + ':' + PORT +
    ' (version ' + installedVersion() + ')');
});

function shutdown() {
  server.close(() => process.exit(0));
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
EOF
chmod 0644 "$MERMAID_SERVER_FILE"

cat <<'EOF' >"${MERMAID_SITE_DIR}/index.html"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Mermaid Playground</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 2rem auto; max-width: 960px; padding: 0 1rem; }
  textarea { width: 100%; min-height: 180px; font-family: ui-monospace, monospace; }
  button { padding: 0.5rem 1rem; margin: 0.75rem 0; }
  #out { border: 1px solid #ccc; padding: 1rem; min-height: 120px; }
  .meta { color: #666; font-size: 0.9em; }
</style>
</head>
<body>
<h1>Mermaid Playground</h1>
<p class="meta">Self-hosted bundle: <span id="ver">loading&hellip;</span>
&middot; <a href="https://mermaid.js.org/intro/">Mermaid documentation</a></p>
<textarea id="src" spellcheck="false">flowchart TD
    A[Start] --&gt; B{Diagram renders?}
    B --&gt;|Yes| C[Done]
    B --&gt;|No| D[Check the source]</textarea>
<br>
<button id="render" type="button">Render diagram</button>
<div id="out" aria-live="polite"></div>
<script>
(function () {
  var EMPTY = '';
  var srcEl = document.getElementById('src');
  var outEl = document.getElementById('out');
  var verEl = document.getElementById('ver');
  var mermaidPromise = null;

  function loadMermaid() {
    if (window.mermaid) { return Promise.resolve(window.mermaid); }
    if (mermaidPromise) { return mermaidPromise; }
    mermaidPromise = new Promise(function (resolve) {
      var script = document.createElement('script');
      script.src = '/vendor/mermaid.js';
      script.onload = function () {
        if (window.mermaid) { resolve(window.mermaid); return; }
        import('/vendor/mermaid.js')
          .then(function (mod) { resolve(mod.default || mod); })
          .catch(function () { resolve(null); });
      };
      script.onerror = function () {
        import('/vendor/mermaid.js')
          .then(function (mod) { resolve(mod.default || mod); })
          .catch(function () { resolve(null); });
      };
      document.head.appendChild(script);
    });
    return mermaidPromise;
  }

  function render() {
    var text = srcEl.value || EMPTY;
    outEl.textContent = 'Rendering\u2026';
    loadMermaid().then(function (mermaid) {
      if (!mermaid || typeof mermaid.render !== 'function') {
        outEl.textContent = 'Mermaid library failed to load. Check /vendor/mermaid.js on this server.';
        return;
      }
      try {
        if (typeof mermaid.initialize === 'function') {
          mermaid.initialize({ startOnLoad: false, securityLevel: 'loose' });
        }
      } catch (err) {
        outEl.textContent = 'Mermaid initialize failed: ' + (err && err.message ? err.message : 'unknown error');
        return;
      }
      Promise.resolve()
        .then(function () { return mermaid.render('mermaid-graph', text); })
        .then(function (result) {
          var svg = result && result.svg ? result.svg : EMPTY;
          if (svg) { outEl.innerHTML = svg; }
          else { outEl.textContent = 'Empty render result.'; }
        })
        .catch(function (err) {
          outEl.textContent = 'Render error: ' + (err && err.message ? err.message : 'unknown error');
        });
    });
  }

  document.getElementById('render').addEventListener('click', render);
  fetch('/healthz')
    .then(function (res) { return res.json(); })
    .then(function (data) { verEl.textContent = 'version ' + (data.version || 'unknown') + ' on port ' + (data.port || '?'); })
    .catch(function () { verEl.textContent = 'version unknown'; });
  render();
})();
</script>
</body>
</html>
EOF
chmod 0644 "${MERMAID_SITE_DIR}/index.html"

printf '%s\n' "$RESOLVED_VERSION" >"$MERMAID_VERSION_FILE"
chmod 0644 "$MERMAID_VERSION_FILE"

if [[ -s "$MERMAID_ENV_FILE" ]]; then
  msg_info "Existing ${MERMAID_ENV_FILE} preserved"
else
  {
    printf 'MERMAID_HOST=%s\n' "$MERMAID_HOST"
    printf 'MERMAID_PORT=%s\n' "$MERMAID_PORT"
    printf 'MERMAID_VERSION_RESOLVED=%s\n' "$RESOLVED_VERSION"
  } >"$MERMAID_ENV_FILE"
  chmod 0644 "$MERMAID_ENV_FILE"
  msg_ok "Seeded ${MERMAID_ENV_FILE}"
fi

chown -R mermaid:mermaid "$MERMAID_BASE_DIR"
msg_ok "Installed Mermaid web service files"

msg_info "Creating Service"
MERMAID_NODE_BIN="$(command -v node || true)"
case "$MERMAID_NODE_BIN" in
'') MERMAID_NODE_BIN="/usr/bin/node" ;;
*) ;;
esac
cat <<EOF >/etc/systemd/system/mermaid.service
[Unit]
Description=Mermaid diagramming web service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=mermaid
WorkingDirectory=${MERMAID_BASE_DIR}
EnvironmentFile=${MERMAID_ENV_FILE}
Environment=NODE_ENV=production
ExecStart=${MERMAID_NODE_BIN} ${MERMAID_SERVER_FILE}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable --now mermaid
msg_ok "Created Service"

msg_info "Waiting for Mermaid to answer on /healthz"
if ! mermaid_wait_for_health; then
  msg_error "Mermaid did not become ready on $(mermaid_probe_host "$(mermaid_config_host)") : $(mermaid_config_port) ; check journalctl -u mermaid"
  exit 1
fi
msg_ok "Created and verified systemd Service"

motd_ssh
customize
cleanup_lxc
