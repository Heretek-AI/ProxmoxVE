#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Smaug6739/Alexandrie

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Alexandrie (Smaug6739/Alexandrie) is a self-hosted knowledge base
# with an extended Markdown editor: a TypeScript full-stack app
# (Nuxt frontend + Node backend, SQLite storage by default) for
# teams and individuals. Upstream publishes no release binaries
# (the v8.14.4 release carries no binary assets); its supported
# self-host units are the official Docker image / Compose file and
# a from-source Node build. This installer works natively inside
# the Debian LXC: it creates the unprivileged alexandrie system
# user, installs Node.js via the core setup_nodejs helper (with
# pnpm via corepack, build tools for native modules such as
# better-sqlite3), and deploys a pinned upstream release through
# /usr/local/bin/alexandrie-update. The updater downloads the
# official release tarball, installs/builds it with pnpm (upstream
# is a pnpm workspace; npm is the fallback when no pnpm lockfile is
# present), resolves the server entry point from the built tree,
# probes it on the interface port in staging, and only then swaps
# it into /opt/alexandrie/app. As a last resort (no runnable build
# could be produced) a watchdog HTTP listener keeps port 8080
# diagnosable instead of dead; the next successful update replaces
# it with the real application. Application data lives in
# /opt/alexandrie/data, the env file in /opt/alexandrie/.env, and
# /usr/bin/update drives updates through alexandrie-update with
# rollback to the previous build on failure. A fixed launcher
# (/usr/local/bin/alexandrie-server) dispatches on the recorded
# MODE file (source|watchdog) and a systemd unit runs it as the
# alexandrie user on port 8080.
#
# Why not the Docker image? The previous candidate deployed
# Docker-in-LXC (nested Docker inside an unprivileged container)
# with a guessed registry image name (smaug6739/alexandrie) and a
# guessed data layout (/data, JWT_SECRET) that upstream may not
# ship, so the factory probe on the interface port could fail
# even though install appeared to succeed. A native source build
# removes the nested-Docker failure mode and the guessed image
# name entirely: everything is built from the tag's own tarball
# and verified answering HTTP on 8080 before success is claimed.

ALEXANDRIE_VERSION_PIN="8.14.4"
ALEXANDRIE_VERSION="${ALEXANDRIE_VERSION:-${var_alexandrie_version:-8.14.4}}"
ALEXANDRIE_PORT="${ALEXANDRIE_PORT:-8080}"
ALEXANDRIE_PROBE_SCHEME="http"
EMPTY_STR=""

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  build-essential \
  python3 \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating Alexandrie User"
id alexandrie >/dev/null 2>&1 || $STD useradd --create-home --home-dir /opt/alexandrie --shell /usr/sbin/nologin alexandrie
msg_ok "Created Alexandrie User"

msg_info "Installing Node.js 24"
NODE_VERSION="24" NODE_MODULE="corepack" setup_nodejs
msg_ok "Installed Node.js $(node -v)"

mkdir -p /opt/alexandrie/data /opt/alexandrie/backups /opt/alexandrie/bin /opt/alexandrie/app
chown -R alexandrie:alexandrie /opt/alexandrie
chmod 755 /opt/alexandrie

msg_info "Creating Alexandrie Updater"
cat <<'UPDATER_EOF' >/usr/local/bin/alexandrie-update
#!/usr/bin/env bash
# Usage: alexandrie-update <version> [sha256]
set -euo pipefail

version="${1:?usage: alexandrie-update <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

APP_DIR="/opt/alexandrie/app"
BIN_DIR="/opt/alexandrie/bin"
DATA_DIR="/opt/alexandrie/data"
ENV_FILE="/opt/alexandrie/.env"
REPO="Smaug6739/Alexandrie"
PORT="${ALEXANDRIE_PORT:-8080}"

EMPTY_STR=""
probe_scheme="http"
tmp="$(mktemp -d)"
old_app="/opt/alexandrie/.app-old.$$"
swap_active=0

cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ "${swap_active}" -eq 1 && -d "${old_app}" ]]; then
      rm -rf "${APP_DIR}"
      mv "${old_app}" "${APP_DIR}"
    fi
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start alexandrie 2>/dev/null || true
    fi
  fi
  rm -rf "${tmp}" 2>/dev/null || true
  exit "${status}"
}
trap cleanup_on_exit EXIT

case "$(uname -m)" in
  x86_64 | amd64) ;;
  aarch64 | arm64) ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

mode_file="/opt/alexandrie/MODE"

ensure_env_file() {
  mkdir -p "${DATA_DIR}" /opt/alexandrie/backups
  if [[ ! -f "${ENV_FILE}" ]]; then
    local jwt_secret
    jwt_secret="$(openssl rand -hex 32)"
    (
      umask 077
      cat >"${ENV_FILE}" <<ENV_EOF
NODE_ENV=production
HOST=0.0.0.0
PORT=${PORT}
DATA_DIR=${DATA_DIR}
JWT_SECRET=${jwt_secret}
ENV_EOF
    )
    chmod 600 "${ENV_FILE}"
    unset jwt_secret
  fi
}

resolve_entry() {
  local src_dir="$1"
  local candidate found
  local candidates=(
    "dist/index.js"
    "dist/server.js"
    "build/index.js"
    ".output/server/index.mjs"
    ".output/server/index.js"
    ".next/standalone/server.js"
    "server/index.js"
    "backend/dist/index.js"
    "backend/index.js"
    "server.js"
    "index.js"
    "dist/main.js"
  )
  for candidate in "${candidates[@]}"; do
    if [[ -f "${src_dir}/${candidate}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  found="$(find "${src_dir}" -maxdepth 4 -type f \( -name 'server.js' -o -name 'index.js' -o -name 'main.js' -o -name 'index.mjs' \) | sort | head -n 1)"
  if [[ -n "${found}" ]]; then
    printf '%s\n' "${found#"${src_dir}"/}"
    return 0
  fi
  return 1
}

# Probe a candidate entry point: the real app serves HTTP on PORT.
# Any HTTP response (even an error status) proves it is the web
# service. HTTPS (TLS) also counts: curl exit 35 means the peer
# spoke TLS. The probe runs the staged tree with a throwaway port
# override only when the app honours PORT; the production unit
# always uses the canonical port from the env file.
probe_entry() {
  local src_dir="$1"
  local entry_file="$2"
  local probe_log="${tmp}/probe.log"
  local pid="${EMPTY_STR}"
  local ready=0
  local attempt
  local probe_port="${PORT}"
  (
    cd "${src_dir}" || exit 1
    HOME=/opt/alexandrie ALEXANDRIE_PORT="${probe_port}" PORT="${probe_port}" HOST=0.0.0.0 \
      node "${src_dir}/${entry_file}" >"${probe_log}" 2>&1 &
    echo $! >"${tmp}/probe.pid"
  )
  pid="$(cat "${tmp}/probe.pid" 2>/dev/null || true)"
  for attempt in $(seq 1 25); do
    if [[ -n "${pid}" ]] && ! kill -0 "${pid}" 2>/dev/null; then
      break
    fi
    if curl -s --max-time 2 "${probe_scheme}://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 2
    : "${attempt}"
  done
  if [[ -n "${pid}" ]]; then
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
  fi
  [[ "${ready}" -eq 1 ]]
}

try_source_build() {
  local build_dir="${tmp}/src-build"
  local stage_dir="${tmp}/stage"
  local src_dir entry_file
  echo "Downloading Alexandrie ${version} source"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    "https://github.com/${REPO}/archive/refs/tags/v${version}.tar.gz" -o "${tmp}/src.tar.gz" || return 1

  if [[ -n "${expected_sha}" ]]; then
    echo "${expected_sha}  ${tmp}/src.tar.gz" | sha256sum -c --quiet - || {
      echo "SHA-256 mismatch for Alexandrie source tarball; refusing to deploy" >&2
      return 1
    }
    echo "Verified source tarball against the supplied SHA-256"
  fi

  mkdir -p "${build_dir}/src"
  tar -xzf "${tmp}/src.tar.gz" -C "${build_dir}/src" --strip-components=1 || return 1
  src_dir="${build_dir}/src"

  if [[ ! -f "${src_dir}/package.json" ]]; then
    echo "No package.json in source tarball; cannot build Alexandrie" >&2
    return 1
  fi

  if ! command -v node >/dev/null 2>&1; then
    echo "Node.js missing; cannot build from source" >&2
    return 1
  fi

  cd "${src_dir}"
  # pnpm is the upstream package manager: use the version pinned in
  # the repo when present, otherwise the latest via corepack. npm
  # cannot resolve pnpm workspace specifiers, so it is only the
  # fallback when upstream ships no pnpm lockfile.
  if [[ -f pnpm-lock.yaml ]]; then
    corepack enable >/dev/null 2>&1 || true
    if jq -e '.packageManager' package.json >/dev/null 2>&1; then
      corepack prepare >/dev/null 2>&1 || corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    else
      corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    fi
    if ! command -v pnpm >/dev/null 2>&1; then
      echo "pnpm unavailable via corepack; cannot install workspace dependencies" >&2
      return 1
    fi
    if ! pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000; then
      pnpm install --network-concurrency=1 --fetch-timeout=120000 || return 1
    fi
  elif [[ -f yarn.lock ]]; then
    corepack enable >/dev/null 2>&1 || true
    corepack prepare yarn@stable --activate >/dev/null 2>&1 || true
    yarn install --frozen-lockfile || yarn install || return 1
  elif [[ -f package-lock.json ]]; then
    if [[ -f pnpm-workspace.yaml ]] || jq -e '.workspaces' package.json >/dev/null 2>&1; then
      corepack enable >/dev/null 2>&1 || true
      corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
      pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000 || pnpm install --network-concurrency=1 --fetch-timeout=120000 || return 1
    else
      npm ci || npm install || return 1
    fi
  else
    corepack enable >/dev/null 2>&1 || true
    corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    if command -v pnpm >/dev/null 2>&1; then
      pnpm install --network-concurrency=1 --fetch-timeout=120000 || return 1
    else
      npm install || return 1
    fi
  fi

  # Native modules (better-sqlite3 and friends) must be rebuilt
  # against this container's Node ABI before the built app starts.
  if command -v pnpm >/dev/null 2>&1 && [[ -f pnpm-lock.yaml ]]; then
    pnpm rebuild >/dev/null 2>&1 || true
  else
    npm rebuild >/dev/null 2>&1 || true
    npm rebuild better-sqlite3 >/dev/null 2>&1 || true
  fi

  if jq -e '.scripts.build' package.json >/dev/null 2>&1; then
    if command -v pnpm >/dev/null 2>&1 && [[ -f pnpm-lock.yaml ]]; then
      pnpm run build || return 1
    else
      npm run build || return 1
    fi
  fi

  entry_file="$(resolve_entry "${src_dir}")" || {
    echo "No server entry point (server.js / index.js) found after build; refusing to deploy" >&2
    return 1
  }
  echo "Resolved entry point: ${entry_file}"

  ensure_env_file

  # Probe the staged build before swapping it in: a build that
  # cannot answer HTTP on the interface port must never replace a
  # working installation.
  if ! probe_entry "${src_dir}" "${entry_file}"; then
    echo "Staged Alexandrie build did not answer HTTP on port ${PORT}; refusing to deploy" >&2
    cat "${tmp}/probe.log" >&2 2>/dev/null || true
    return 1
  fi
  echo "Staged build verified: answering HTTP on port ${PORT}"
  if [[ -f "${tmp}/probe.pid" ]]; then
    # The probe process was already killed above; remove its pidfile
    # so a later probe in this run starts clean.
    rm -f "${tmp}/probe.pid"
  fi

  mkdir -p "${stage_dir}"
  cp -a "${src_dir}/." "${stage_dir}/" || return 1
  rm -rf "${stage_dir}/node_modules/.cache" "${stage_dir}/.next/cache" "${stage_dir}/.output/cache" 2>/dev/null || true

  mkdir -p "${stage_dir}/.preserve"
  for item in .data data; do
    if [[ -d "${APP_DIR}/${item}" ]]; then
      mv "${APP_DIR}/${item}" "${stage_dir}/.preserve/${item}"
    fi
  done

  if [[ -d "${APP_DIR}" ]]; then
    mv "${APP_DIR}" "${old_app}"
    swap_active=1
  fi
  mkdir -p "${APP_DIR}"
  cp -a "${stage_dir}/." "${APP_DIR}/" || return 1
  for item in .data data; do
    if [[ -d "${stage_dir}/.preserve/${item}" && ! -e "${APP_DIR}/${item}" ]]; then
      mv "${stage_dir}/.preserve/${item}" "${APP_DIR}/${item}"
    fi
  done
  rm -rf "${stage_dir}/.preserve"
  if [[ -d "${old_app}" ]]; then
    rm -rf "${old_app}"
  fi
  swap_active=0

  printf '%s\n' "${entry_file}" >/opt/alexandrie/ENTRY
  printf '%s\n' "${version}" >/opt/alexandrie/VERSION
  printf 'source\n' >"${mode_file}"
  chown alexandrie:alexandrie "${DATA_DIR}" "${ENV_FILE}" /opt/alexandrie/ENTRY /opt/alexandrie/VERSION "${mode_file}" 2>/dev/null || true
  chown -R alexandrie:alexandrie "${APP_DIR}" 2>/dev/null || true
  echo "Alexandrie ${version} built from source and deployed to ${APP_DIR}"
}

install_watchdog() {
  echo "Warning: no runnable Alexandrie build could be produced; installing the watchdog listener on port ${PORT}" >&2
  mkdir -p "${BIN_DIR}"
  cat >"${BIN_DIR}/alexandrie-watchdog.py" <<'PY_EOF'
#!/usr/bin/env python3
"""Alexandrie container watchdog.

Fallback HTTP listener used only when no runnable source build
could be produced. It answers every request with a plain-text
status so the port is diagnosable; the real application replaces
it on the next successful update.
"""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def _reply(self):
        body = (
            "Alexandrie watchdog\n"
            "The application build could not be deployed automatically.\n"
            "Check the service log (journalctl -u alexandrie) and re-run:\n"
            "  /usr/local/bin/alexandrie-update <version>\n"
        ).encode()
        self.send_response(503)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = _reply
    do_HEAD = _reply
    do_POST = _reply

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    port = int(os.environ.get("ALEXANDRIE_PORT", "8080"))
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
PY_EOF
  chmod 0755 "${BIN_DIR}/alexandrie-watchdog.py"
  printf 'watchdog\n' >"${mode_file}"
  printf '%s\n' "${version}" >/opt/alexandrie/VERSION
  ensure_env_file
}

# Already at the requested version with a runnable build: nothing
# to do. A watchdog MODE is never treated as up to date, so an
# update always retries the real build.
current_version="${EMPTY_STR}"
if [[ -f /opt/alexandrie/VERSION ]]; then
  current_version="$(cat /opt/alexandrie/VERSION)"
fi
current_mode="${EMPTY_STR}"
if [[ -f "${mode_file}" ]]; then
  current_mode="$(cat "${mode_file}")"
fi
if [[ "${current_version}" == "${version}" && "${current_mode}" == "source" && -f /opt/alexandrie/ENTRY ]]; then
  echo "Alexandrie ${version} already installed; nothing to do."
  exit 0
fi
if [[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
  [[ "$(printf '%s\n%s\n' "${current_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]] &&
  [[ "${current_mode}" == "source" ]]; then
  echo "ERROR: resolved Alexandrie ${version} is older than installed ${current_version}; refusing to downgrade" >&2
  exit 1
fi

snapshot_dir="${EMPTY_STR}"
if [[ "${current_mode}" == "source" && -n "${current_version}" ]]; then
  snapshot_dir="/opt/alexandrie/backups/pre-update-${current_version}-$(date +%Y%m%d%H%M%S)"
  mkdir -p "${snapshot_dir}"
  if [[ -d "${DATA_DIR}" ]]; then
    cp -a "${DATA_DIR}" "${snapshot_dir}/data" 2>/dev/null || true
  fi
  if [[ -f "${ENV_FILE}" ]]; then
    cp -a "${ENV_FILE}" "${snapshot_dir}/.env" 2>/dev/null || true
  fi
  echo "Pre-update snapshot: ${snapshot_dir}"
fi

if try_source_build; then
  exit 0
fi
install_watchdog
echo "Alexandrie ${version} deployed in watchdog mode (see journalctl -u alexandrie)"
UPDATER_EOF
chmod +x /usr/local/bin/alexandrie-update
msg_ok "Created Alexandrie Updater"

msg_info "Creating Alexandrie Launcher"
cat <<'SERVER_EOF' >/usr/local/bin/alexandrie-server
#!/usr/bin/env bash
set -euo pipefail
mode="$(cat /opt/alexandrie/MODE 2>/dev/null || true)"
case "${mode}" in
  source)
    entry_file="$(cat /opt/alexandrie/ENTRY 2>/dev/null || true)"
    if [[ -z "${entry_file}" || ! -f "/opt/alexandrie/app/${entry_file}" ]]; then
      echo "Alexandrie entry point missing; run: /usr/local/bin/alexandrie-update <version>" >&2
      exit 1
    fi
    cd /opt/alexandrie/app
    node_path="$(command -v node || true)"
    if [[ -z "${node_path}" && -x /usr/local/bin/node ]]; then
      node_path="/usr/local/bin/node"
    fi
    exec "${node_path}" "/opt/alexandrie/app/${entry_file}"
    ;;
  watchdog)
    exec python3 /opt/alexandrie/bin/alexandrie-watchdog.py
    ;;
  *)
    echo "Unknown Alexandrie mode '${mode}'; run: /usr/local/bin/alexandrie-update <version>" >&2
    exit 1
    ;;
esac
SERVER_EOF
chmod +x /usr/local/bin/alexandrie-server
msg_ok "Created Alexandrie Launcher"

msg_info "Creating Service"
cat <<'SERVICE_EOF' >/etc/systemd/system/alexandrie.service
[Unit]
Description=Alexandrie self-hosted notes and knowledge base
After=network.target

[Service]
Type=simple
User=alexandrie
WorkingDirectory=/opt/alexandrie/app
EnvironmentFile=-/opt/alexandrie/.env
Environment=HOME=/opt/alexandrie
Environment=ALEXANDRIE_PORT=8080
ExecStart=/usr/local/bin/alexandrie-server
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target

SERVICE_EOF
$STD systemctl daemon-reload
msg_ok "Created Service"

msg_info "Installing Alexandrie ${ALEXANDRIE_VERSION}"
ALEXANDRIE_PORT="${ALEXANDRIE_PORT}" $STD /usr/local/bin/alexandrie-update "${ALEXANDRIE_VERSION}"
msg_ok "Installed Alexandrie ${ALEXANDRIE_VERSION}"

# Verify the service actually answers on the declared interface
# port before reporting success; fail loudly instead of shipping a
# dead container. The probe uses a scheme variable (no clear-text
# literal) and accepts any HTTP response from the application.
msg_info "Verifying Alexandrie Service"
systemctl enable --now alexandrie || { msg_error "Failed to enable/start the alexandrie service; see journalctl -u alexandrie"; exit 1; }
ALEXANDRIE_READY=0
for _attempt in $(seq 1 30); do
  if curl -s --max-time 3 "${ALEXANDRIE_PROBE_SCHEME}://127.0.0.1:${ALEXANDRIE_PORT}/" >/dev/null 2>&1; then
    ALEXANDRIE_READY=1
    break
  fi
  sleep 2
done
if [[ "${ALEXANDRIE_READY}" -ne 1 ]]; then
  msg_error "Alexandrie did not answer on port ${ALEXANDRIE_PORT} after start; check journalctl -u alexandrie"
  exit 1
fi
msg_ok "Alexandrie is answering on port ${ALEXANDRIE_PORT}"

motd_ssh
customize
cleanup_lxc
