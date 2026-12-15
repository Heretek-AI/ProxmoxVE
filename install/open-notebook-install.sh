#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lfnovo/open-notebook

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Native install, mirroring upstream's own production image (Dockerfile +
# supervisord.conf on main): SurrealDB v2 binary + uv/Python 3.12 venv
# (API + worker) + Next.js standalone frontend. Upstream's Docker variant
# pins surrealdb/surrealdb:v2; no v2.x floating tag exists, so the last
# 2.x release (v2.7.0) is pinned here and both linux assets are verified
# against the SHA-256 digests upstream publishes on that release.
# PyPI (>=3.11.5,<3.13 per pyproject.toml) and the npm registry ride the
# upstream uv.lock / package-lock.json, which is what `uv sync --frozen`
# and `npm ci` resolve.
SURREALDB_VERSION="2.7.0"
APP_DIR="/opt/open-notebook"
DATA_DIR="/opt/open-notebook/data"
SURREALDB_BIN="/usr/local/bin/surreal"
SURREALDB_DATA_DIR="/var/lib/open-notebook/surrealdb"
ONB_ENV_FILE="${APP_DIR}/.env"
UV_BIN="/usr/local/bin/uv"

case "$(uname -m)" in
x86_64) SURREALDB_ASSET="surreal-v${SURREALDB_VERSION}.linux-amd64.tgz" ;;
aarch64) SURREALDB_ASSET="surreal-v${SURREALDB_VERSION}.linux-arm64.tgz" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac
case "$SURREALDB_ASSET" in
surreal-v2.7.0.linux-amd64.tgz) SURREALDB_SHA256="c5f53be46e287d15302d3467c629ad8df016c96fcf15451077633949dadb2028" ;;
surreal-v2.7.0.linux-arm64.tgz) SURREALDB_SHA256="cebf189d06baed895bce02db64f42a136edfa440ad38a56725db4d410cbf317e" ;;
*)
  msg_error "No pinned SurrealDB checksum for asset ${SURREALDB_ASSET}."
  exit 1
  ;;
esac

# Dedicated system user (no login shell, no home directory). The app runs
# from /opt/open-notebook, which it must be able to write (uploads, podcast
# output, tiktoken cache all live under ./data relative to that directory).
msg_info "Creating User"
id -u open-notebook >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin open-notebook
msg_ok "Created User"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  file \
  git \
  coreutils \
  jq \
  openssl
msg_ok "Installed Dependencies"

# Python 3.12 via uv. Debian 13 ships Python 3.13, which upstream
# pyproject.toml rejects (>=3.11.5,<3.13); uv installs a managed 3.12 and
# `uv sync --python 3.12` selects it. Build tools above cover any wheel
# that has to compile instead of downloading.
msg_info "Installing uv"
if [[ ! -x "$UV_BIN" ]]; then
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL https://astral.sh/uv/install.sh | sh
  install -m 0755 "$HOME/.local/bin/uv" "$UV_BIN"
  if [[ -x "$HOME/.local/bin/uvx" ]]; then
    install -m 0755 "$HOME/.local/bin/uvx" /usr/local/bin/uvx
  fi
fi
"$UV_BIN" --version >/dev/null
msg_ok "Installed uv"

# Node 22: upstream requires >=22.12.0 (frontend/package.json engines).
msg_info "Installing Node.js 22"
NODE_VERSION="22" setup_nodejs
case "$(node -v 2>/dev/null)" in
v22.*) ;;
*)
  msg_error "Installed Node.js ($(node -v 2>/dev/null || echo none)) is not the required v22 runtime."
  exit 1
  ;;
esac
msg_ok "Installed Node.js 22"

msg_info "Installing SurrealDB ${SURREALDB_VERSION}"
surreal_workdir="$(mktemp -d)"
# catch_errors (above) installed the core on_exit as the EXIT trap; it
# writes the host-visible install markers and must keep running. Chain the
# cleanup in front of it instead of replacing the trap, preserving the exit
# status on_exit reads on entry ($?): save it, clean up with errexit off,
# restore it as $? via the subshell, then call on_exit (convex pattern).
_onb_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${surreal_workdir}"
  (exit "$_rc")
  on_exit
}
trap _onb_install_exit EXIT
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${surreal_workdir}/${SURREALDB_ASSET}" \
  "https://github.com/surrealdb/surrealdb/releases/download/v${SURREALDB_VERSION}/${SURREALDB_ASSET}"
if ! echo "${SURREALDB_SHA256}  ${surreal_workdir}/${SURREALDB_ASSET}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded SurrealDB archive failed SHA-256 verification; refusing to install."
  exit 1
fi
$STD tar -xzf "${surreal_workdir}/${SURREALDB_ASSET}" -C "${surreal_workdir}"
if [[ ! -f "${surreal_workdir}/surreal" ]] || ! file "${surreal_workdir}/surreal" | grep -q "ELF"; then
  msg_error "Downloaded surreal binary is not an ELF binary; refusing to install."
  exit 1
fi
install -m 0755 "${surreal_workdir}/surreal" "$SURREALDB_BIN"
if [[ "$("$SURREALDB_BIN" version 2>/dev/null)" != "${SURREALDB_VERSION} for linux on $(uname -m)" ]]; then
  msg_error "Installed SurrealDB reports an unexpected version: $("$SURREALDB_BIN" version 2>/dev/null || echo unknown)"
  exit 1
fi
install -d -m 0750 -o open-notebook -g open-notebook "$SURREALDB_DATA_DIR"
msg_ok "Installed SurrealDB ${SURREALDB_VERSION}"

# fetch_and_deploy_gh_release records the new version in
# ~/.open-notebook immediately; hold it back until the venv + frontend
# build succeed, so a failed install is retried instead of being mistaken
# for a completed one (blinko pattern).
fetch_and_deploy_gh_release "open-notebook" "lfnovo/open-notebook" "tarball"
ONB_VERSION_FILE="$HOME/.open-notebook"
ONB_NEW_VERSION=""
if [[ -f "$ONB_VERSION_FILE" ]]; then
  ONB_NEW_VERSION="$(cat "$ONB_VERSION_FILE")"
  rm -f "$ONB_VERSION_FILE"
fi
chown -R open-notebook:open-notebook "$APP_DIR"
install -d -m 0755 -o open-notebook -g open-notebook "$DATA_DIR"

# Secrets. OPEN_NOTEBOOK_ENCRYPTION_KEY encrypts every provider API key
# stored in the UI: changing it later makes those keys undecryptable.
# SURREAL_PASSWORD is the SurrealDB root password (the compose file's
# root/root defaults are never used here). Both are generated under a
# restrictive umask so .env is never briefly world-readable, stored 0600,
# and printed nowhere. OPEN_NOTEBOOK_PASSWORD stays empty (auth off) on a
# trusted LAN, matching upstream's default; set it in .env (and restart)
# before exposing the container to an untrusted network.
# Parse a systemd-style EnvironmentFile literally: values are exported
# without shell expansion, so a password containing a literal '$' (valid
# for EnvironmentFile) cannot abort under `set -u` the way `source`
# would. Surrounding single/double quotes are stripped.
load_env_file() {
  local env_file="$1" line key value
  [[ -r "$env_file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    case "$key" in
    export[[:space:]]*)
      key="${key#export}"
      key="${key#"${key%%[![:space:]]*}"}"
      ;;
    *) ;;
    esac
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ ${#value} -ge 2 && "${value:0:1}" == "${value: -1}" ]] &&
      [[ "${value:0:1}" == '"' || "${value:0:1}" == "'" ]]; then
      value="${value:1:-1}"
    fi
    export "${key}=${value}"
  done <"$env_file"
}
msg_info "Creating Configuration"
_old_umask="$(umask)"
umask 077
if [[ -f "$ONB_ENV_FILE" ]]; then
  load_env_file "$ONB_ENV_FILE"
fi
OPEN_NOTEBOOK_ENCRYPTION_KEY_VALUE="${OPEN_NOTEBOOK_ENCRYPTION_KEY:-}"
SURREAL_PASSWORD_VALUE="${SURREAL_PASSWORD:-}"
if [[ ! "$OPEN_NOTEBOOK_ENCRYPTION_KEY_VALUE" =~ ^[0-9a-f]{64}$ ]]; then
  OPEN_NOTEBOOK_ENCRYPTION_KEY_VALUE="$(openssl rand -hex 32)"
fi
if [[ ! "$SURREAL_PASSWORD_VALUE" =~ ^[0-9a-f]{64}$ ]]; then
  SURREAL_PASSWORD_VALUE="$(openssl rand -hex 32)"
fi
cat >"$ONB_ENV_FILE" <<EOF
OPEN_NOTEBOOK_ENCRYPTION_KEY=${OPEN_NOTEBOOK_ENCRYPTION_KEY_VALUE}
OPEN_NOTEBOOK_PASSWORD=
SURREAL_URL=ws://127.0.0.1:8000/rpc
SURREAL_USER=root
SURREAL_PASSWORD=${SURREAL_PASSWORD_VALUE}
SURREAL_NAMESPACE=open_notebook
SURREAL_DATABASE=open_notebook
API_HOST=0.0.0.0
API_PORT=5055
API_RELOAD=false
TIKTOKEN_CACHE_DIR=/opt/open-notebook/data/tiktoken-cache
UV_CACHE_DIR=/opt/open-notebook/data/.cache/uv
PLAYWRIGHT_BROWSERS_PATH=/opt/open-notebook/data/.cache/playwright
HF_HOME=/opt/open-notebook/data/.cache/huggingface
EOF
chmod 0600 "$ONB_ENV_FILE"
chown open-notebook:open-notebook "$ONB_ENV_FILE"
umask "$_old_umask"
msg_ok "Created Configuration"

# Build the Python venv and the Next.js frontend exactly as upstream's
# Dockerfile does: `uv sync --frozen --no-dev` (locked deps, no dev group),
# pre-cache the tiktoken encoding so first boot works offline, then
# `npm ci` + `npm run build` producing the standalone output the runtime
# stage copies in. npm ci flags retry transient registry errors the way
# upstream's Dockerfile does (ECONNRESET is common on emulated images).
msg_info "Building Open Notebook (Patience)"
cd "$APP_DIR"
runuser -u open-notebook -- env HOME=/opt/open-notebook UV_CACHE_DIR=/opt/open-notebook/data/.cache/uv \
  "$UV_BIN" sync --frozen --no-dev --python 3.12
runuser -u open-notebook -- env TIKTOKEN_CACHE_DIR=/opt/open-notebook/data/tiktoken-cache \
  .venv/bin/python -c "import tiktoken; tiktoken.get_encoding('o200k_base')"
cd "${APP_DIR}/frontend"
npm config set registry https://registry.npmjs.org/
npm config set fetch-retries 5
npm config set fetch-retry-mintimeout 20000
npm config set fetch-retry-maxtimeout 120000
npm_ci_attempt=0
until npm ci --ignore-scripts; do
  npm_ci_attempt=$((npm_ci_attempt + 1))
  if [[ $npm_ci_attempt -ge 5 ]]; then
    msg_error "npm ci failed after 5 attempts."
    exit 1
  fi
  msg_warn "npm ci attempt ${npm_ci_attempt} failed; retrying in 15s"
  sleep 15
done
$STD npm run build
# Standalone output: server.js at the frontend root, .next/static and
# public/ copied beside it (upstream Dockerfile runtime-base stage).
rm -rf .next/standalone/.next/static .next/standalone/public
cp -r .next/static .next/standalone/.next/static
cp -r public .next/standalone/public
cp -f start-server.js .next/standalone/start-server.js
cd "$APP_DIR"
chown -R open-notebook:open-notebook "$APP_DIR"
msg_ok "Built Open Notebook"

# Build and dependency install succeeded: record the deployed version now.
if [[ -n "$ONB_NEW_VERSION" ]]; then
  printf '%s\n' "$ONB_NEW_VERSION" >"$ONB_VERSION_FILE"
fi

# Updater used by update_script in ct/open-notebook.sh. It preserves live
# .env and data/, fetches the new release tarball alongside the code,
# backs up the previous code tree, builds in staging, stops the three
# units, swaps the code tree (creating the venv at its final path),
# restarts the units and rolls the code back on failure, preserving live
# .env/data/ over the snapshot. Restoring code does not roll back
# SurrealDB migrations the API may already have applied on startup.
msg_info "Installing Updater"
cat >/opt/open-notebook/open-notebook-update-src <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/opt/open-notebook"
ENV_FILE="${APP_DIR}/.env"
UV_BIN="/usr/local/bin/uv"
FRONTEND_DIR="${APP_DIR}/frontend"

latest_url="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/lfnovo/open-notebook/releases/latest")"
tag="${latest_url##*/}"
case "${tag}" in
v[0-9]*.[0-9]*.[0-9]*) ;;
*) printf 'Unexpected latest release tag: %s\n' "${tag}" >&2; exit 1 ;;
esac
version="${tag#v}"

workdir="$(mktemp -d)"
backup="${APP_DIR}.bak.$$"
have_backup=0
build_failed=0
cleanup() {
  rm -rf "${workdir}"
}
trap cleanup EXIT

# Parse a systemd-style EnvironmentFile literally: values are exported
# without shell expansion, so a password containing a literal '$' (valid
# for EnvironmentFile) cannot abort under `set -u` the way `source`
# would. Surrounding single/double quotes are stripped.
load_env_file() {
  local env_file="$1" line key value
  [[ -r "$env_file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    case "$key" in
      export[[:space:]]*) key="${key#export}"; key="${key#"${key%%[![:space:]]*}"}" ;;
    esac
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ ${#value} -ge 2 && "${value:0:1}" == "${value: -1}" ]] &&
      [[ "${value:0:1}" == '"' || "${value:0:1}" == "'" ]]; then
      value="${value:1:-1}"
    fi
    export "${key}=${value}"
  done <"$env_file"
}

rollback() {
  printf 'Rolling back Open Notebook code to the previous version...\n' >&2
  # Stop first: `systemctl start` does not restart an already-active
  # unit, so new (possibly unhealthy) processes would otherwise keep
  # running against the restored files. SurrealDB is a separate unit
  # and is left running.
  systemctl stop open-notebook-api open-notebook-worker open-notebook 2>/dev/null || true
  if [[ "$have_backup" == "1" && -d "${backup}/code" ]]; then
    # Preserve live persistent files: .env/.env.surreal/data/ may have
    # changed since the backup snapshot (uploads accepted before the
    # services stopped, config edits). Stash them beside APP_DIR (same
    # filesystem), restore the code tree, then put the live copies back
    # over the snapshot copies.
    local persist="${backup}/live-persist"
    mkdir -p "${persist}"
    if [[ -e "${APP_DIR}/.env" ]]; then mv "${APP_DIR}/.env" "${persist}/.env"; fi
    if [[ -e "${APP_DIR}/.env.surreal" ]]; then mv "${APP_DIR}/.env.surreal" "${persist}/.env.surreal"; fi
    if [[ -e "${APP_DIR}/data" ]]; then mv "${APP_DIR}/data" "${persist}/data"; fi
    rm -rf "${APP_DIR}"
    mv "${backup}/code" "${APP_DIR}" || true
    mkdir -p "${APP_DIR}"
    if [[ -e "${persist}/.env" ]]; then rm -f "${APP_DIR}/.env"; mv "${persist}/.env" "${APP_DIR}/.env"; fi
    if [[ -e "${persist}/.env.surreal" ]]; then rm -f "${APP_DIR}/.env.surreal"; mv "${persist}/.env.surreal" "${APP_DIR}/.env.surreal"; fi
    if [[ -e "${persist}/data" ]]; then rm -rf "${APP_DIR}/data"; mv "${persist}/data" "${APP_DIR}/data"; fi
  fi
  systemctl start open-notebook-api open-notebook-worker open-notebook 2>/dev/null || true
  local restored_ok=0
  for _ in $(seq 1 15); do
    if curl -fsS --max-time 5 http://127.0.0.1:5055/health >/dev/null 2>&1; then
      restored_ok=1
      break
    fi
    sleep 2
  done
  if [[ "$restored_ok" != "1" ]]; then
    printf 'Warning: Open Notebook API did not answer on http://127.0.0.1:5055/health after rollback.\n' >&2
  fi
  printf 'Previous Open Notebook code restored where safe (check: journalctl -u open-notebook -u open-notebook-api -u open-notebook-worker). Restoring code does not roll back database migrations the new version may have applied.\n' >&2
}

# shellcheck disable=SC2034  # NODE_BIN is used by the node --version probe below
NODE_BIN="$(command -v node || true)"
[[ -n "$NODE_BIN" ]] || { printf 'node not found on PATH; aborting update.\n' >&2; exit 1; }
case "$($NODE_BIN --version 2>/dev/null || true)" in
v22.*) ;;
*) printf 'Node.js %s is not the required v22 runtime; aborting update.\n' "$($NODE_BIN --version 2>/dev/null || echo none)" >&2; exit 1 ;;
esac

printf 'Updating Open Notebook to %s...\n' "${version}"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/src.tar.gz" \
  "https://github.com/lfnovo/open-notebook/archive/refs/tags/${tag}.tar.gz"
mkdir -p "${workdir}/src"
tar -xzf "${workdir}/src.tar.gz" -C "${workdir}/src" --strip-components=1
chown -R open-notebook:open-notebook "${workdir}"
cd "${workdir}/src"

# Build in the staging tree first; a build failure leaves the running
# install completely untouched.
build_stage() {
  # NOTE: build_stage is invoked in an `if !` condition, which disables
  # errexit inside the function — every command that matters must
  # return failure explicitly (`|| return 1`).
  runuser -u open-notebook -- env HOME=/opt/open-notebook UV_CACHE_DIR=/opt/open-notebook/data/.cache/uv \
    "$UV_BIN" sync --frozen --no-dev --python 3.12 || return 1
  if [[ ! -f "${ENV_FILE}" ]]; then
    printf 'Missing %s; refusing to update.\n' "${ENV_FILE}" >&2
    return 1
  fi
  load_env_file "${ENV_FILE}" || return 1
  runuser -u open-notebook -- env TIKTOKEN_CACHE_DIR=/opt/open-notebook/data/tiktoken-cache \
    .venv/bin/python -c "import tiktoken; tiktoken.get_encoding('o200k_base')" || return 1
  cd "${FRONTEND_DIR}" || return 1
  npm config set registry https://registry.npmjs.org/ || return 1
  npm config set fetch-retries 5 || return 1
  npm config set fetch-retry-mintimeout 20000 || return 1
  npm config set fetch-retry-maxtimeout 120000 || return 1
  npm_ci_attempt=0
  until npm ci --ignore-scripts; do
    npm_ci_attempt=$((npm_ci_attempt + 1))
    if [[ $npm_ci_attempt -ge 5 ]]; then
      printf 'npm ci failed after 5 attempts.\n' >&2
      return 1
    fi
    printf 'npm ci attempt %s failed; retrying in 15s\n' "${npm_ci_attempt}" >&2
    sleep 15
  done
  npm run build || return 1
  rm -rf .next/standalone/.next/static .next/standalone/public || return 1
  cp -r .next/static .next/standalone/.next/static || return 1
  cp -r public .next/standalone/public || return 1
  cp -f start-server.js .next/standalone/start-server.js || return 1
  cd "${workdir}/src" || return 1
}

# The staging build runs as root in ${workdir}; /opt/open-notebook stays
# live throughout, then the freshly built tree replaces it in one move.
FRONTEND_DIR="${workdir}/src/frontend"
if ! build_stage; then
  printf 'Staging build failed; running install left untouched.\n' >&2
  exit 1
fi

# Back up the previous code tree before the swap. The copy is a
# snapshot (it includes .env/data/ as of now), but rollback preserves
# the live .env/data/ over it, so uploads/config accepted after this
# point are not lost. Services are still running here.
mkdir -p "${backup}"
if ! cp -a "${APP_DIR}" "${backup}/code"; then
  printf 'Backing up the previous Open Notebook code failed; aborting update.\n' >&2
  rm -rf "${backup}"
  exit 1
fi
have_backup=1

# Stop the services before mutating the live tree, so no running
# process executes half-replaced files. SurrealDB is separate and
# keeps running.
if ! systemctl stop open-notebook open-notebook-worker open-notebook-api; then
  printf 'Stopping Open Notebook services failed; aborting update, running install left untouched.\n' >&2
  rm -rf "${backup}"
  exit 1
fi

# Swap: keep .env + data/ from the live tree, replace everything else.
# Every failure after mutation begins routes through rollback (the
# EXIT trap only removes staging).
deploy_new_tree() {
  rm -rf "${APP_DIR}/frontend" "${APP_DIR}/.venv" "${APP_DIR}/api" "${APP_DIR}/open_notebook" \
    "${APP_DIR}/commands" "${APP_DIR}/scripts" "${APP_DIR}/pyproject.toml" "${APP_DIR}/uv.lock" || return 1
  local item
  for item in api open_notebook commands scripts pyproject.toml uv.lock run_api.py supervisord.conf; do
    if [[ -e "${workdir}/src/${item}" ]]; then
      cp -a "${workdir}/src/${item}" "${APP_DIR}/${item}" || return 1
    fi
  done
  cp -a "${workdir}/src/frontend" "${APP_DIR}/frontend" || return 1
  # Create the venv at its final path instead of copying the staged
  # one: staged console scripts embed the staging interpreter path in
  # their shebang and break once staging is deleted. The staging
  # build already populated the shared uv cache under data/, so this
  # sync needs no network.
  (cd "${APP_DIR}" && runuser -u open-notebook -- env HOME=/opt/open-notebook UV_CACHE_DIR=/opt/open-notebook/data/.cache/uv \
    "$UV_BIN" sync --frozen --no-dev --python 3.12) || return 1
  [[ -x "${APP_DIR}/.venv/bin/uvicorn" && -x "${APP_DIR}/.venv/bin/surreal-commands-worker" ]] || return 1
  "${APP_DIR}/.venv/bin/uvicorn" --version >/dev/null 2>&1 || return 1
  chown -R open-notebook:open-notebook "${APP_DIR}" || return 1
}
if ! deploy_new_tree; then
  printf 'Replacing the live Open Notebook tree failed; rolling back.\n' >&2
  rollback
  exit 1
fi

# Restart and verify; roll the code back if the new tree does not start.
if ! systemctl start open-notebook-api open-notebook-worker open-notebook; then
  rollback
  exit 1
fi
api_ok=0
for _ in $(seq 1 15); do
  if curl -fsS --max-time 5 http://127.0.0.1:5055/health >/dev/null 2>&1; then
    api_ok=1
    break
  fi
  sleep 2
done
if [[ "$api_ok" != "1" ]]; then
  printf 'Open Notebook API did not answer on http://127.0.0.1:5055/health after update.\n' >&2
  rollback
  exit 1
fi

# Validation succeeded: record the deployed release so the next
# check_for_gh_release does not offer this same release again. On
# failure paths above the marker is left unchanged.
printf '%s\n' "${version}" >"${HOME:-/root}/.open-notebook"
rm -rf "${backup}"
printf 'Open Notebook updated to %s.\n' "${version}"
UPDATEEOF
chmod 0755 /opt/open-notebook/open-notebook-update-src
msg_ok "Installed Updater"

# SurrealDB: bound to loopback only (upstream publishes 127.0.0.1:8000 for
# debugging; the app reaches it over ws://127.0.0.1:8000/rpc). Data lives
# in /var/lib/open-notebook/surrealdb (rocksdb), never in the app tree, so
# code updates cannot touch it. Credentials come from .env so the database
# and the API always stay in sync.
msg_info "Creating SurrealDB Service"
cat >"$ONB_ENV_FILE.surreal" <<EOF
SURREAL_USER=root
SURREAL_PASSWORD=${SURREAL_PASSWORD_VALUE}
EOF
chmod 0600 "$ONB_ENV_FILE.surreal"
chown open-notebook:open-notebook "$ONB_ENV_FILE.surreal"
cat >/etc/systemd/system/open-notebook-surrealdb.service <<EOF
[Unit]
Description=Open Notebook SurrealDB database
After=network.target
Wants=network.target

[Service]
Type=simple
User=open-notebook
Group=open-notebook
EnvironmentFile=${ONB_ENV_FILE}.surreal
Environment=SURREAL_EXPERIMENTAL_GRAPHQL=true
ExecStart=${SURREALDB_BIN} start --log info --bind 127.0.0.1:8000 --user \${SURREAL_USER} --pass \${SURREAL_PASSWORD} rocksdb:${SURREALDB_DATA_DIR}/mydatabase.db
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${SURREALDB_DATA_DIR}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q open-notebook-surrealdb
msg_ok "Created SurrealDB Service"

# API: upstream supervisord runs `uv run --no-sync uvicorn api.main:app
# --host $API_HOST --port 5055`; the native unit calls the venv binary
# directly (same entrypoint, no uv shim at runtime). API_RELOAD=false in
# .env keeps uvicorn out of watch mode.
msg_info "Creating API Service"
cat >/etc/systemd/system/open-notebook-api.service <<EOF
[Unit]
Description=Open Notebook API (FastAPI)
After=network.target open-notebook-surrealdb.service
Wants=open-notebook-surrealdb.service

[Service]
Type=simple
User=open-notebook
Group=open-notebook
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ONB_ENV_FILE}
Environment=UV_NO_SYNC=1
Environment=VIRTUAL_ENV=${APP_DIR}/.venv
ExecStart=${APP_DIR}/.venv/bin/uvicorn api.main:app --host 0.0.0.0 --port 5055
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${DATA_DIR} ${APP_DIR}/data

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q open-notebook-api
msg_ok "Created API Service"

# Worker: `uv run --no-sync surreal-commands-worker --import-modules
# commands` (Makefile worker-start). Without it new sources stay queued.
msg_info "Creating Worker Service"
cat >/etc/systemd/system/open-notebook-worker.service <<EOF
[Unit]
Description=Open Notebook background worker
After=network.target open-notebook-surrealdb.service open-notebook-api.service
Wants=open-notebook-surrealdb.service open-notebook-api.service

[Service]
Type=simple
User=open-notebook
Group=open-notebook
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ONB_ENV_FILE}
Environment=UV_NO_SYNC=1
Environment=VIRTUAL_ENV=${APP_DIR}/.venv
ExecStart=${APP_DIR}/.venv/bin/surreal-commands-worker --import-modules commands --max-tasks 5
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${DATA_DIR} ${APP_DIR}/data

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q open-notebook-worker
msg_ok "Created Worker Service"

# Frontend: Next.js standalone server, exactly as upstream's supervisord
# runs it (HOSTNAME forced to 0.0.0.0, PORT=8502, node server.js from the
# standalone tree). start-server.js defaults PORT to 8502 when unset.
# INTERNAL_API_URL defaults to http://localhost:5055 (the /api/* rewrite
# in next.config.ts) — same host, same container.
msg_info "Creating Frontend Service"
cat >/etc/systemd/system/open-notebook.service <<EOF
[Unit]
Description=Open Notebook web UI (Next.js)
After=network.target open-notebook-api.service
Wants=open-notebook-api.service

[Service]
Type=simple
User=open-notebook
Group=open-notebook
WorkingDirectory=${APP_DIR}/frontend/.next/standalone
Environment=NODE_ENV=production
Environment=HOSTNAME=0.0.0.0
Environment=PORT=8502
Environment=INTERNAL_API_URL=http://127.0.0.1:5055
Environment=HOME=/opt/open-notebook
ExecStart=/usr/bin/node server.js
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${DATA_DIR} ${APP_DIR}/data

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q open-notebook
msg_ok "Created Frontend Service"

msg_info "Starting Services"
systemctl start open-notebook-surrealdb open-notebook-api open-notebook-worker open-notebook
msg_ok "Started Services"

msg_info "Waiting for Open Notebook API"
# Bounded overall budget (~90s): API migrations run on startup, so first
# boot is slower than steady state. --max-time caps every request so a
# wedged API cannot hang the install before its final cleanup.
onb_health_deadline=$((SECONDS + 90))
onb_api_responding=0
while ((SECONDS < onb_health_deadline)); do
  onb_remaining=$((onb_health_deadline - SECONDS))
  ((onb_remaining <= 0)) && break
  onb_poll_timeout=5
  if ((onb_remaining < onb_poll_timeout)); then
    onb_poll_timeout=$onb_remaining
  fi
  if curl -fs --connect-timeout 2 --max-time "$onb_poll_timeout" http://127.0.0.1:5055/health >/dev/null 2>&1; then
    onb_api_responding=1
    break
  fi
  onb_remaining=$((onb_health_deadline - SECONDS))
  ((onb_remaining <= 0)) && break
  if ((onb_remaining < 2)); then
    sleep "$onb_remaining"
  else
    sleep 2
  fi
done
if ((onb_api_responding)); then
  msg_ok "Open Notebook API Is Responding"
else
  msg_warn "Open Notebook API did not answer on http://127.0.0.1:5055/health within ~90 seconds; check journalctl -u open-notebook-api -u open-notebook-surrealdb."
fi

msg_ok "Open Notebook installed. UI: ${LOCAL_IP:-127.0.0.1}:8502 — connect an AI provider under Manage > Models, then assign Language + Embedding defaults."
motd_ssh
customize
cleanup_lxc
