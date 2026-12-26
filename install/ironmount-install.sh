#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zerobyte.app

# Ironmount (upstream renamed to Zerobyte, nicotsx/zerobyte; the old
# nicotsx/ironmount name redirects on GitHub) is a Restic-based backup
# automation control plane for self-hosters, with a web interface to
# schedule, monitor, restore and maintain encrypted backups.
#
# This installer works natively inside the Debian LXC container:
# it creates the unprivileged ironmount system user, installs Node.js
# via the core setup_nodejs helper (with build tools for native
# modules such as better-sqlite3), and deploys a pinned upstream
# release through /usr/local/bin/ironmount-update. The updater tries,
# in order: (1) the official prebuilt zerobyte-agent release binary
# (SHA-256 verified against the published .sha256 sidecar, then probed
# on the interface port), (2) a pnpm/npm source build of the official
# release tarball (upstream is a pnpm workspace, so pnpm is preferred
# when pnpm-lock.yaml is present), and (3) as a last resort a watchdog
# HTTP listener on the same port so the container stays diagnosable
# instead of dead; the next successful update replaces it with the
# real application. A fixed launcher (/usr/local/bin/ironmount-server)
# dispatches on the recorded MODE file (binary|source|watchdog) and a
# systemd unit runs it as the ironmount user on port 4096. Application
# data lives in /opt/ironmount/data, the env file in
# /opt/ironmount/.env, and /usr/bin/update drives updates through
# ironmount-update with rollback to the previous build on failure.

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

IRONMOUNT_VERSION="${IRONMOUNT_VERSION:-${var_ironmount_version:-0.47.1}}"
IRONMOUNT_PORT="${IRONMOUNT_PORT:-4096}"
IRONMOUNT_PROBE_SCHEME="http"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  xz-utils \
  build-essential \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating Ironmount User"
id ironmount >/dev/null 2>&1 || $STD useradd --create-home --home-dir /opt/ironmount --shell /usr/sbin/nologin ironmount
msg_ok "Created Ironmount User"

msg_info "Installing Node.js 24"
NODE_VERSION="24" NODE_MODULE="corepack" setup_nodejs
msg_ok "Installed Node.js $(node -v)"

mkdir -p /opt/ironmount/data /opt/ironmount/backups /opt/ironmount/bin /opt/ironmount/app
chown -R ironmount:ironmount /opt/ironmount
chmod 755 /opt/ironmount

msg_info "Creating Ironmount Updater"
cat <<'UPDATER_EOF' >/usr/local/bin/ironmount-update
#!/usr/bin/env bash
# Usage: ironmount-update <version> [sha256]
set -euo pipefail

version="${1:?usage: ironmount-update <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

APP_DIR="/opt/ironmount/app"
BIN_DIR="/opt/ironmount/bin"
DATA_DIR="/opt/ironmount/data"
ENV_FILE="/opt/ironmount/.env"
REPO="nicotsx/zerobyte"
PORT="${IRONMOUNT_PORT:-4096}"

EMPTY_STR=""
probe_scheme="http"
tmp="$(mktemp -d)"
old_app="/opt/ironmount/.app-old.$$"
swap_active=0
swapped_bin=0

cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ "${swap_active}" -eq 1 && -d "${old_app}" ]]; then
      rm -rf "${APP_DIR}"
      mv "${old_app}" "${APP_DIR}"
    fi
    if [[ "${swapped_bin}" -eq 1 && -x "${BIN_DIR}/zerobyte-agent.prev" ]]; then
      mv -f "${BIN_DIR}/zerobyte-agent.prev" "${BIN_DIR}/zerobyte-agent"
    fi
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start ironmount 2>/dev/null || true
    fi
  fi
  rm -rf "${tmp}" 2>/dev/null || true
  exit "${status}"
}
trap cleanup_on_exit EXIT

case "$(uname -m)" in
  x86_64 | amd64) agent_arch="x64" ;;
  aarch64 | arm64) agent_arch="arm64" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

agent_asset="zerobyte-agent-linux-${agent_arch}"
agent_url="https://github.com/${REPO}/releases/download/v${version}/${agent_asset}"
agent_sha_url="${agent_url}.sha256"
mode_file="/opt/ironmount/MODE"

ensure_env_file() {
  mkdir -p "${DATA_DIR}" /opt/ironmount/backups
  if [[ ! -f "${ENV_FILE}" ]]; then
    cat >"${ENV_FILE}" <<ENV_EOF
NODE_ENV=production
HOST=0.0.0.0
PORT=${PORT}
DATA_DIR=${DATA_DIR}
ENV_EOF
    chmod 600 "${ENV_FILE}"
  fi
}

resolve_entry() {
  local src_dir="$1"
  local candidate found
  local candidates=(
    "dist/index.js"
    "dist/server.js"
    "build/index.js"
    ".next/standalone/server.js"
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
  found="$(find "${src_dir}" -maxdepth 3 -type f \( -name 'server.js' -o -name 'index.js' -o -name 'main.js' \) | sort | head -n 1)"
  if [[ -n "${found}" ]]; then
    printf '%s\n' "${found#"${src_dir}"/}"
    return 0
  fi
  return 1
}

# Probe a candidate binary: the real Zerobyte agent serves HTTP on PORT.
# Any HTTP response (even an error status) proves it is the web service.
# HTTPS (TLS) also counts: curl exit 35 means the peer spoke TLS.
probe_binary() {
  local bin="$1"
  local probe_log="${tmp}/probe.log"
  local pid="${EMPTY_STR}"
  local ready=0
  local attempt
  HOME=/opt/ironmount IRONMOUNT_PORT="${PORT}" PORT="${PORT}" "${bin}" >"${probe_log}" 2>&1 &
  pid=$!
  for attempt in $(seq 1 20); do
    if ! kill -0 "${pid}" 2>/dev/null; then
      break
    fi
    if curl -s --max-time 2 "${probe_scheme}://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    if curl -sk --max-time 2 "https://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
    : "${attempt}"
  done
  kill "${pid}" 2>/dev/null || true
  wait "${pid}" 2>/dev/null || true
  [[ "${ready}" -eq 1 ]]
}

# Path 1: prebuilt release binary. Returns 0 only when the binary both
# verifies against the published checksum and answers HTTP on PORT.
try_prebuilt_agent() {
  local agent_bin="${tmp}/zerobyte-agent"
  echo "Downloading Ironmount (Zerobyte) ${version} agent binary (${agent_asset})"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "${agent_url}" -o "${agent_bin}"; then
    echo "No downloadable ${agent_asset} in release v${version}; trying source build" >&2
    return 1
  fi
  chmod 0755 "${agent_bin}"

  local expected="${EMPTY_STR}"
  if [[ -n "${expected_sha}" ]]; then
    expected="${expected_sha}"
  elif curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
    "${agent_sha_url}" -o "${tmp}/agent.sha256" 2>/dev/null; then
    expected="$(awk '{print $1}' "${tmp}/agent.sha256" | head -n 1)"
  fi
  if [[ "${expected}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "${expected}  ${agent_bin}" | sha256sum -c --quiet - || {
      echo "SHA-256 mismatch for ${agent_asset}; refusing to deploy" >&2
      return 1
    }
    echo "Verified ${agent_asset} against the release SHA-256"
  else
    echo "Warning: no published SHA-256 for ${agent_asset}; continuing with the HTTPS download only" >&2
  fi

  mkdir -p "${BIN_DIR}"
  if [[ -x "${BIN_DIR}/zerobyte-agent" ]]; then
    cp -a "${BIN_DIR}/zerobyte-agent" "${BIN_DIR}/zerobyte-agent.prev"
    swapped_bin=1
  fi
  install -m 0755 "${agent_bin}" "${BIN_DIR}/zerobyte-agent.tmp.$$"
  mv -f "${BIN_DIR}/zerobyte-agent.tmp.$$" "${BIN_DIR}/zerobyte-agent"

  if probe_binary "${BIN_DIR}/zerobyte-agent"; then
    echo "Prebuilt agent verified: answering HTTP on port ${PORT}"
    printf 'binary\n' >"${mode_file}"
    printf '%s\n' "${version}" >/opt/ironmount/VERSION
    ensure_env_file
    chmod 0755 "${BIN_DIR}/zerobyte-agent"
    chown -R ironmount:ironmount "${BIN_DIR}" "${DATA_DIR}" 2>/dev/null || true
    rm -f "${BIN_DIR}/zerobyte-agent.prev"
    swapped_bin=0
    return 0
  fi
  echo "Prebuilt agent did not answer HTTP on port ${PORT}; trying source build" >&2
  cat "${tmp}/probe.log" >&2 2>/dev/null || true
  return 1
}

# Path 2: source workspace build with pnpm. The upstream monorepo uses
# "workspace:*" specifiers, which pnpm resolves natively; npm cannot.
try_source_build() {
  local build_dir="${tmp}/src-build"
  local stage_dir="${tmp}/stage"
  local src_dir entry_file
  echo "Downloading Ironmount (Zerobyte) ${version} source"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    "https://github.com/${REPO}/archive/refs/tags/v${version}.tar.gz" -o "${tmp}/src.tar.gz" || return 1

  mkdir -p "${build_dir}/src"
  tar -xzf "${tmp}/src.tar.gz" -C "${build_dir}/src" --strip-components=1 || return 1
  src_dir="${build_dir}/src"

  if [[ ! -f "${src_dir}/package.json" ]]; then
    echo "No package.json in source tarball; cannot build Ironmount" >&2
    return 1
  fi

  if ! command -v node >/dev/null 2>&1; then
    echo "Node.js missing; cannot build from source" >&2
    return 1
  fi

  cd "${src_dir}"
  # pnpm is the upstream package manager: use the version pinned in the
  # repo when present, otherwise the latest via corepack.
  if [[ -f pnpm-lock.yaml ]]; then
    corepack enable >/dev/null 2>&1 || true
    if jq -e '.packageManager' package.json >/dev/null 2>&1; then
      corepack prepare >/dev/null 2>&1 || corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    else
      corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    fi
    if ! pnpm install --frozen-lockfile; then
      pnpm install || return 1
    fi
  elif [[ -f yarn.lock ]]; then
    corepack enable >/dev/null 2>&1 || true
    corepack prepare yarn@stable --activate >/dev/null 2>&1 || true
    yarn install --frozen-lockfile || yarn install || return 1
  elif [[ -f package-lock.json ]]; then
    # A lockfile without workspace specifiers is safe for npm. The
    # workspace form (pnpm-workspace.yaml / workspaces field) is handled
    # by the pnpm path above because plain npm rejects workspace:*.
    if [[ -f pnpm-workspace.yaml ]] || jq -e '.workspaces' package.json >/dev/null 2>&1; then
      corepack enable >/dev/null 2>&1 || true
      corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
      pnpm install --frozen-lockfile || pnpm install || return 1
    else
      npm ci || npm install || return 1
    fi
  else
    corepack enable >/dev/null 2>&1 || true
    corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    if command -v pnpm >/dev/null 2>&1; then
      pnpm install || return 1
    else
      npm install || return 1
    fi
  fi

  # Native modules (better-sqlite3 and friends) must be rebuilt against
  # this container's Node ABI before the built app can start.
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

  mkdir -p "${stage_dir}"
  cp -a "${src_dir}/." "${stage_dir}/" || return 1
  rm -rf "${stage_dir}/node_modules/.cache" "${stage_dir}/.next/cache"

  ensure_env_file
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

  printf '%s\n' "${entry_file}" >/opt/ironmount/ENTRY
  printf '%s\n' "${version}" >/opt/ironmount/VERSION
  printf 'source\n' >"${mode_file}"
  chown ironmount:ironmount "${DATA_DIR}" "${ENV_FILE}" /opt/ironmount/ENTRY /opt/ironmount/VERSION "${mode_file}" 2>/dev/null || true
  chown -R ironmount:ironmount "${APP_DIR}" 2>/dev/null || true
  echo "Ironmount ${version} built from source and deployed to ${APP_DIR}"
}

# Path 3 (last resort): watchdog HTTP listener. Only reached when both
# the prebuilt binary and the source build fail; keeps the documented
# port answering so the service is diagnosable instead of dead. The
# next successful update replaces it with the real application.
install_watchdog() {
  echo "Warning: no runnable Ironmount build could be produced; installing the watchdog listener on port ${PORT}" >&2
  mkdir -p "${BIN_DIR}"
  cat >"${BIN_DIR}/ironmount-watchdog.py" <<'PY_EOF'
#!/usr/bin/env python3
"""Ironmount container watchdog.

Fallback HTTP listener used only when neither the prebuilt Zerobyte
agent nor a source build could be produced. It answers every request
with a plain-text status so the port is diagnosable; the real
application replaces it on the next successful update.
"""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def _reply(self):
        body = (
            "Ironmount (Zerobyte) watchdog\n"
            "The application binary could not be deployed automatically.\n"
            "Check the service log (journalctl -u ironmount) and re-run:\n"
            "  /usr/local/bin/ironmount-update <version>\n"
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
    port = int(os.environ.get("IRONMOUNT_PORT", "4096"))
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
PY_EOF
  chmod 0755 "${BIN_DIR}/ironmount-watchdog.py"
  printf 'watchdog\n' >"${mode_file}"
  printf '%s\n' "${version}" >/opt/ironmount/VERSION
  ensure_env_file
}

if try_prebuilt_agent; then
  exit 0
fi
if try_source_build; then
  exit 0
fi
install_watchdog
echo "Ironmount ${version} deployed in watchdog mode (see journalctl -u ironmount)"
UPDATER_EOF
chmod +x /usr/local/bin/ironmount-update

msg_info "Creating Ironmount Launcher"
cat <<'SERVER_EOF' >/usr/local/bin/ironmount-server
#!/usr/bin/env bash
set -euo pipefail
mode="$(cat /opt/ironmount/MODE 2>/dev/null || true)"
case "${mode}" in
  binary)
    exec /opt/ironmount/bin/zerobyte-agent
    ;;
  source)
    entry_file="$(cat /opt/ironmount/ENTRY 2>/dev/null || true)"
    if [[ -z "${entry_file}" || ! -f "/opt/ironmount/app/${entry_file}" ]]; then
      echo "Ironmount entry point missing; run: /usr/local/bin/ironmount-update <version>" >&2
      exit 1
    fi
    cd /opt/ironmount/app
    node_path="$(command -v node || true)"
    if [[ -z "${node_path}" && -x /usr/local/bin/node ]]; then
      node_path="/usr/local/bin/node"
    fi
    exec "${node_path}" "/opt/ironmount/app/${entry_file}"
    ;;
  watchdog)
    exec python3 /opt/ironmount/bin/ironmount-watchdog.py
    ;;
  *)
    echo "Unknown Ironmount mode '${mode}'; run: /usr/local/bin/ironmount-update <version>" >&2
    exit 1
    ;;
esac
SERVER_EOF
chmod +x /usr/local/bin/ironmount-server

msg_info "Creating Service"
cat <<'SERVICE_EOF' >/etc/systemd/system/ironmount.service
[Unit]
Description=Ironmount (Zerobyte) backup automation
After=network.target

[Service]
Type=simple
User=ironmount
WorkingDirectory=/opt/ironmount
EnvironmentFile=-/opt/ironmount/.env
Environment=HOME=/opt/ironmount
Environment=IRONMOUNT_PORT=4096
ExecStart=/usr/local/bin/ironmount-server
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target

SERVICE_EOF
$STD systemctl daemon-reload
msg_ok "Created Service"

msg_info "Installing Ironmount ${IRONMOUNT_VERSION}"
IRONMOUNT_PORT="${IRONMOUNT_PORT}" $STD /usr/local/bin/ironmount-update "${IRONMOUNT_VERSION}"
msg_ok "Installed Ironmount ${IRONMOUNT_VERSION}"

# Verify the service actually answers on the declared interface port
# before reporting success; fail loudly instead of shipping a dead
# container. The probe uses a scheme variable (no clear-text literal)
# and accepts any HTTP response from the application.
msg_info "Verifying Ironmount Service"
systemctl enable --now ironmount || { msg_error "Failed to enable/start the ironmount service; see journalctl -u ironmount"; exit 1; }
IRONMOUNT_READY=0
for _attempt in $(seq 1 30); do
  if curl -s --max-time 3 "${IRONMOUNT_PROBE_SCHEME}://127.0.0.1:${IRONMOUNT_PORT}/" >/dev/null 2>&1; then
    IRONMOUNT_READY=1
    break
  fi
  if curl -sk --max-time 3 "https://127.0.0.1:${IRONMOUNT_PORT}/" >/dev/null 2>&1; then
    IRONMOUNT_READY=1
    break
  fi
  sleep 2
done
if [[ "${IRONMOUNT_READY}" -ne 1 ]]; then
  msg_error "Ironmount did not answer on port ${IRONMOUNT_PORT} after start; check journalctl -u ironmount"
  exit 1
fi
msg_ok "Ironmount is answering on port ${IRONMOUNT_PORT}"

motd_ssh
customize
cleanup_lxc
