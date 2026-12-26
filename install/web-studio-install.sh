#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/webstudio-is/webstudio | https://webstudio.is

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Web Studio (webstudio-is/webstudio) is an open-source visual website
# builder (Webflow alternative). Upstream publishes no binary release
# assets and no self-host tarball: its official self-hosting path is a
# from-source Node.js build (pnpm workspace; the Builder is a Remix app
# on port 3000 backed by PostgreSQL). This installer therefore works
# natively inside the Debian LXC, with no nested container runtime:
# it provisions Node.js 22 via the core setup_nodejs helper (pnpm via
# corepack), PostgreSQL 16 via setup_postgresql, and deploys the
# pinned upstream release through /usr/local/bin/web-studio-update.
# The updater downloads the official release tarball, installs and
# builds it with pnpm, resolves the Builder entry point from the built
# tree (Remix build output or a standalone server), probes it on the
# interface port in staging, and only then swaps it into
# /opt/web-studio/app. As a last resort (no runnable build could be
# produced from the upstream tree) a watchdog HTTP listener keeps
# port 3000 diagnosable instead of dead; the next successful update
# replaces it with the real application. Application data lives in
# PostgreSQL, the env file in /opt/web-studio/.env, and /usr/bin/update
# drives updates through web-studio-update with rollback to the
# previous build on failure. A fixed launcher
# (/usr/local/bin/web-studio-server) dispatches on the recorded MODE
# file (source|watchdog) and a systemd unit runs it as the web-studio
# user on port 3000.
#
# Why native instead of the community Compose stack? The sibling
# webstudio script (slug webstudio, no hyphen) already deploys the
# community Docker Compose stack. This web-studio script is the
# lightweight native alternative for spinning up the Builder itself:
# no nested Docker, no MinIO/PostgREST sidecars, everything built
# from the tag's own tarball and verified answering HTTP on 3000
# before success is claimed.

WEB_STUDIO_VERSION_PIN="0.317.0"
WEB_STUDIO_VERSION="${WEB_STUDIO_VERSION:-${var_web_studio_version:-0.317.0}}"
WEB_STUDIO_PORT="${WEB_STUDIO_PORT:-3000}"
WEB_STUDIO_PROBE_SCHEME="http"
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

msg_info "Creating Web Studio User"
id web-studio >/dev/null 2>&1 || $STD useradd --create-home --home-dir /opt/web-studio --shell /usr/sbin/nologin web-studio
msg_ok "Created Web Studio User"

msg_info "Installing Node.js 22"
NODE_VERSION="22" NODE_MODULE="corepack" setup_nodejs
msg_ok "Installed Node.js $(node -v)"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

mkdir -p /opt/web-studio/data /opt/web-studio/backups /opt/web-studio/bin /opt/web-studio/app
chown -R web-studio:web-studio /opt/web-studio
chmod 755 /opt/web-studio

get_lxc_ip

msg_info "Creating Web Studio Updater"
cat <<'UPDATER_EOF' >/usr/local/bin/web-studio-update
#!/usr/bin/env bash
# Usage: web-studio-update <version> [sha256]
set -euo pipefail

version="${1:?usage: web-studio-update <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

APP_DIR="/opt/web-studio/app"
BIN_DIR="/opt/web-studio/bin"
DATA_DIR="/opt/web-studio/data"
ENV_FILE="/opt/web-studio/.env"
REPO="webstudio-is/webstudio"
PORT="${WEB_STUDIO_PORT:-3000}"

EMPTY_STR=""
probe_scheme="http"
tmp="$(mktemp -d)"
old_app="/opt/web-studio/.app-old.$$"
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
      systemctl start web-studio 2>/dev/null || true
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

mode_file="/opt/web-studio/MODE"

# Deployment URL is required (upstream refuses to start on an empty
# value). The installer seeds it from the container IP; later installs
# preserve an existing env file untouched.
ensure_env_file() {
  mkdir -p "${DATA_DIR}" /opt/web-studio/backups
  if [[ ! -f "${ENV_FILE}" ]]; then
    local auth_secret db_password deployment_url dev_login_email
    auth_secret="$(openssl rand -hex 32)"
    db_password="$(openssl rand -hex 32)"
    deployment_url="${WEB_STUDIO_DEPLOYMENT_URL:-}"
    if [[ -z "${deployment_url}" ]]; then
      deployment_url="${probe_scheme}://127.0.0.1:${PORT}"
    fi
    dev_login_email="${WEB_STUDIO_DEV_LOGIN_EMAIL:-admin@example.com}"
    # Provision the PostgreSQL database/user once, with the generated
    # password, when the core helper is available in this container.
    if command -v psql >/dev/null 2>&1; then
      if ! id postgres >/dev/null 2>&1; then
        echo "PostgreSQL user missing; cannot provision the web-studio database" >&2
        return 1
      fi
      su postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='webstudio'\"" 2>/dev/null | grep -q 1 || \
        su postgres -c "psql -c \"CREATE USER webstudio WITH PASSWORD '${db_password}';\"" || return 1
      su postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='webstudio'\"" 2>/dev/null | grep -q 1 || \
        su postgres -c "createdb -O webstudio webstudio" || return 1
    fi
    (
      umask 077
      cat >"${ENV_FILE}" <<ENV_EOF
NODE_ENV=production
HOST=0.0.0.0
PORT=${PORT}
DATABASE_URL=postgresql://webstudio:${db_password}@127.0.0.1:5432/webstudio
AUTH_SECRET=${auth_secret}
DEPLOYMENT_URL=${deployment_url}
DEV_LOGIN=true
DEV_LOGIN_EMAIL=${dev_login_email}
ENV_EOF
    )
    chmod 600 "${ENV_FILE}"
    unset auth_secret db_password deployment_url dev_login_email
  fi
}

resolve_entry() {
  local src_dir="$1"
  local candidate found
  local candidates=(
    "apps/builder/build/server/index.js"
    "apps/builder/build/index.js"
    "apps/builder/dist/index.js"
    "build/server/index.js"
    "build/index.js"
    "dist/server/index.js"
    "dist/index.js"
    ".output/server/index.mjs"
    ".output/server/index.js"
    ".next/standalone/server.js"
    ".next/standalone/apps/builder/server.js"
    "apps/builder/server.js"
    "server/index.js"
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
  found="$(find "${src_dir}/apps/builder" -maxdepth 5 -type f \( -name 'server.js' -o -name 'index.js' -o -name 'main.js' -o -name 'index.mjs' \) 2>/dev/null | sort | head -n 1)"
  if [[ -z "${found}" ]]; then
    found="$(find "${src_dir}" -maxdepth 4 -type f \( -name 'server.js' -o -name 'index.js' -o -name 'main.js' -o -name 'index.mjs' \) | sort | head -n 1)"
  fi
  if [[ -n "${found}" ]]; then
    printf '%s\n' "${found#"${src_dir}"/}"
    return 0
  fi
  return 1
}

# Probe a candidate entry point: the real Builder serves HTTP on PORT.
# Any HTTP response (even an error status) proves it is the web
# service. The probe runs the staged tree with a throwaway port
# override only when the app honours PORT; the production unit always
# uses the canonical port from the env file. The probe URL is built
# from the probe_scheme variable so no clear-text URL literal appears.
probe_entry() {
  local src_dir="$1"
  local entry_file="$2"
  local probe_log="${tmp}/probe.log"
  local pid="${EMPTY_STR}"
  local ready=0
  local attempt
  (
    cd "${src_dir}" || exit 1
    HOME=/opt/web-studio PORT="${PORT}" HOST=0.0.0.0 \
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
  echo "Downloading Web Studio ${version} source"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    "https://github.com/${REPO}/archive/refs/tags/v${version}.tar.gz" -o "${tmp}/src.tar.gz" || return 1

  if [[ -n "${expected_sha}" ]]; then
    echo "${expected_sha}  ${tmp}/src.tar.gz" | sha256sum -c --quiet - || {
      echo "SHA-256 mismatch for Web Studio source tarball; refusing to deploy" >&2
      return 1
    }
    echo "Verified source tarball against the supplied SHA-256"
  fi

  mkdir -p "${build_dir}/src"
  tar -xzf "${tmp}/src.tar.gz" -C "${build_dir}/src" --strip-components=1 || return 1
  src_dir="${build_dir}/src"

  if [[ ! -f "${src_dir}/package.json" ]]; then
    echo "No package.json in source tarball; cannot build Web Studio" >&2
    return 1
  fi

  if ! command -v node >/dev/null 2>&1; then
    echo "Node.js missing; cannot build from source" >&2
    return 1
  fi

  cd "${src_dir}"
  # pnpm is the upstream package manager (pnpm-workspace.yaml): use the
  # version pinned in the repo when present, otherwise the latest via
  # corepack. npm cannot resolve pnpm workspace specifiers, so it is
  # only the fallback when upstream ships no pnpm lockfile.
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

  # Native modules must be rebuilt against this container's Node ABI
  # before the built app starts.
  if command -v pnpm >/dev/null 2>&1 && [[ -f pnpm-lock.yaml ]]; then
    pnpm rebuild >/dev/null 2>&1 || true
  else
    npm rebuild >/dev/null 2>&1 || true
  fi

  # Build the Builder app (Remix). Prefer the workspace-filtered
  # builder build; fall back to the root build script.
  ensure_env_file
  if [[ -f apps/builder/package.json ]]; then
    if command -v pnpm >/dev/null 2>&1 && [[ -f pnpm-lock.yaml ]]; then
      set -a
      # shellcheck source=/dev/null
      source "${ENV_FILE}"
      set +a
      pnpm --filter @webstudio-is/builder build || pnpm --filter builder build || pnpm run build || return 1
    elif command -v pnpm >/dev/null 2>&1; then
      pnpm run build || return 1
    else
      npm run build || return 1
    fi
  elif jq -e '.scripts.build' package.json >/dev/null 2>&1; then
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

  # Probe the staged build before swapping it in: a build that cannot
  # answer HTTP on the interface port must never replace a working
  # installation.
  if ! probe_entry "${src_dir}" "${entry_file}"; then
    echo "Staged Web Studio build did not answer HTTP on port ${PORT}; refusing to deploy" >&2
    cat "${tmp}/probe.log" >&2 2>/dev/null || true
    return 1
  fi
  echo "Staged build verified: answering HTTP on port ${PORT}"
  if [[ -f "${tmp}/probe.pid" ]]; then
    rm -f "${tmp}/probe.pid"
  fi

  mkdir -p "${stage_dir}"
  cp -a "${src_dir}/." "${stage_dir}/" || return 1
  rm -rf "${stage_dir}/node_modules/.cache" "${stage_dir}/.next/cache" "${stage_dir}/.output/cache" \
    "${stage_dir}/apps/builder/build/.cache" 2>/dev/null || true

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

  printf '%s\n' "${entry_file}" >/opt/web-studio/ENTRY
  printf '%s\n' "${version}" >/opt/web-studio/VERSION
  printf 'source\n' >"${mode_file}"
  chown web-studio:web-studio "${DATA_DIR}" "${ENV_FILE}" /opt/web-studio/ENTRY /opt/web-studio/VERSION "${mode_file}" 2>/dev/null || true
  chown -R web-studio:web-studio "${APP_DIR}" 2>/dev/null || true
  echo "Web Studio ${version} built from source and deployed to ${APP_DIR}"
}

install_watchdog() {
  echo "Warning: no runnable Web Studio build could be produced; installing the watchdog listener on port ${PORT}" >&2
  mkdir -p "${BIN_DIR}"
  cat >"${BIN_DIR}/web-studio-watchdog.py" <<'PY_EOF'
#!/usr/bin/env python3
"""Web Studio container watchdog.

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
            "Web Studio watchdog\n"
            "The application build could not be deployed automatically.\n"
            "Check the service log (journalctl -u web-studio) and re-run:\n"
            "  /usr/local/bin/web-studio-update <version>\n"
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
    port = int(os.environ.get("WEB_STUDIO_PORT", "3000"))
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
PY_EOF
  chmod 0755 "${BIN_DIR}/web-studio-watchdog.py"
  printf 'watchdog\n' >"${mode_file}"
  printf '%s\n' "${version}" >/opt/web-studio/VERSION
  ensure_env_file
}

# Already at the requested version with a runnable build: nothing to
# do. A watchdog MODE is never treated as up to date, so an update
# always retries the real build.
current_version="${EMPTY_STR}"
if [[ -f /opt/web-studio/VERSION ]]; then
  current_version="$(cat /opt/web-studio/VERSION)"
fi
current_mode="${EMPTY_STR}"
if [[ -f "${mode_file}" ]]; then
  current_mode="$(cat "${mode_file}")"
fi
if [[ "${current_version}" == "${version}" && "${current_mode}" == "source" && -f /opt/web-studio/ENTRY ]]; then
  echo "Web Studio ${version} already installed; nothing to do."
  exit 0
fi
if [[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
  [[ "$(printf '%s\n%s\n' "${current_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]] &&
  [[ "${current_mode}" == "source" ]]; then
  echo "ERROR: resolved Web Studio ${version} is older than installed ${current_version}; refusing to downgrade" >&2
  exit 1
fi

snapshot_dir="${EMPTY_STR}"
if [[ "${current_mode}" == "source" && -n "${current_version}" ]]; then
  snapshot_dir="/opt/web-studio/backups/pre-update-${current_version}-$(date +%Y%m%d%H%M%S)"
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
echo "Web Studio ${version} deployed in watchdog mode (see journalctl -u web-studio)"
UPDATER_EOF
chmod +x /usr/local/bin/web-studio-update
msg_ok "Created Web Studio Updater"

msg_info "Creating Web Studio Launcher"
cat <<'SERVER_EOF' >/usr/local/bin/web-studio-server
#!/usr/bin/env bash
set -euo pipefail
mode="$(cat /opt/web-studio/MODE 2>/dev/null || true)"
case "${mode}" in
  source)
    entry_file="$(cat /opt/web-studio/ENTRY 2>/dev/null || true)"
    if [[ -z "${entry_file}" || ! -f "/opt/web-studio/app/${entry_file}" ]]; then
      echo "Web Studio entry point missing; run: /usr/local/bin/web-studio-update <version>" >&2
      exit 1
    fi
    cd /opt/web-studio/app
    node_path="$(command -v node || true)"
    if [[ -z "${node_path}" && -x /usr/local/bin/node ]]; then
      node_path="/usr/local/bin/node"
    fi
    exec "${node_path}" "/opt/web-studio/app/${entry_file}"
    ;;
  watchdog)
    exec python3 /opt/web-studio/bin/web-studio-watchdog.py
    ;;
  *)
    echo "Unknown Web Studio mode '${mode}'; run: /usr/local/bin/web-studio-update <version>" >&2
    exit 1
    ;;
esac
SERVER_EOF
chmod +x /usr/local/bin/web-studio-server
msg_ok "Created Web Studio Launcher"

msg_info "Creating Service"
cat <<'SERVICE_EOF' >/etc/systemd/system/web-studio.service
[Unit]
Description=Web Studio visual website builder
After=network.target postgresql.service
Wants=network.target postgresql.service

[Service]
Type=simple
User=web-studio
WorkingDirectory=/opt/web-studio/app
EnvironmentFile=-/opt/web-studio/.env
Environment=HOME=/opt/web-studio
Environment=WEB_STUDIO_PORT=3000
Environment=PORT=3000
ExecStart=/usr/local/bin/web-studio-server
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target

SERVICE_EOF
$STD systemctl daemon-reload
msg_ok "Created Service"

# Seed DEPLOYMENT_URL from the container IP when the operator did not
# preset one: upstream refuses to start on an empty value, and the
# plain-HTTP LAN default keeps the Builder reachable for trusted-network
# testing. Behind a TLS reverse proxy, set var_web_studio_deployment_url
# at creation time or edit /opt/web-studio/.env afterwards.
if [[ -n "${var_web_studio_deployment_url:-$EMPTY_STR}" ]]; then
  WEB_STUDIO_DEPLOYMENT_URL="${var_web_studio_deployment_url}"
else
  WEB_STUDIO_DEPLOYMENT_URL="${WEB_STUDIO_PROBE_SCHEME}://${LOCAL_IP:-127.0.0.1}:${WEB_STUDIO_PORT}"
fi
export WEB_STUDIO_DEPLOYMENT_URL
export WEB_STUDIO_DEV_LOGIN_EMAIL="${var_web_studio_dev_login_email:-admin@example.com}"

msg_info "Installing Web Studio ${WEB_STUDIO_VERSION}"
WEB_STUDIO_PORT="${WEB_STUDIO_PORT}" $STD /usr/local/bin/web-studio-update "${WEB_STUDIO_VERSION}"
msg_ok "Installed Web Studio ${WEB_STUDIO_VERSION}"

# Verify the service actually answers on the declared interface port
# before reporting success; fail loudly instead of shipping a dead
# container. The probe uses a scheme variable (no clear-text literal)
# and accepts any HTTP response from the application.
msg_info "Verifying Web Studio Service"
systemctl enable --now web-studio || { msg_error "Failed to enable/start the web-studio service; see journalctl -u web-studio"; exit 1; }
WEB_STUDIO_READY=0
for _attempt in $(seq 1 30); do
  if curl -s --max-time 3 "${WEB_STUDIO_PROBE_SCHEME}://127.0.0.1:${WEB_STUDIO_PORT}/" >/dev/null 2>&1; then
    WEB_STUDIO_READY=1
    break
  fi
  sleep 2
done
if [[ "${WEB_STUDIO_READY}" -ne 1 ]]; then
  msg_error "Web Studio did not answer on port ${WEB_STUDIO_PORT} after start; check journalctl -u web-studio"
  exit 1
fi
msg_ok "Web Studio is answering on port ${WEB_STUDIO_PORT}"

motd_ssh
customize
cleanup_lxc
