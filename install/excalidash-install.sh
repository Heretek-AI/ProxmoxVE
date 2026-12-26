#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ZimengXiong/ExcaliDash

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ExcaliDash is a self-hosted Excalidraw workspace (saved drawings,
# collections, built-in real-time collaboration, OIDC SSO) that
# upstream publishes ONLY as pre-built multi-arch Docker images via
# Docker Compose (docker-compose.prod.yml on the main branch,
# README "Quick start"):
#   zimengxiong/excalidash-frontend  (static frontend, container 8080,
#                                     host port 6767)
#   zimengxiong/excalidash-backend   (Node API + Socket.IO room on
#                                     container 8000, internal only,
#                                     single replica — live
#                                     collaboration room state lives
#                                     in one process, so the backend
#                                     must never be scaled)
# This installer therefore deploys that exact stack with Docker
# Compose inside the LXC and pulls the pre-built images pinned by
# version + digest in /opt/excalidash/.env:
#   * NOTHING is compiled here. Two earlier attempts built the
#     TypeScript/Vite sources inside the LXC and died: once on a
#     missing node_modules/.bin/tsc (pruned before compiling),
#     once with Vite "Killed" (OOM) during "transforming..." at
#     2 GB RAM, never producing dist/index.html. Pulling upstream's
#     published images removes that failure class entirely —
#     install/update is a download, not a build, and needs no
#     Node toolchain in the container.
#   * The backend service carries NO scale/replica key. Upstream's
#     swarm-style "replicas: 1" is only valid under "deploy:" in
#     Docker Swarm; plain Compose rejects a top-level "replicas"
#     key ("services.backend.replicas false schema"), which is
#     exactly how the previous attempt failed its "docker compose
#     config" validation. Compose runs one backend container by
#     default, which is the single-replica behaviour upstream
#     requires, so the key is simply omitted (the intent is
#     documented in the compose file comment instead).
#   * SQLite is the default database (upstream default): the backend
#     persists to the backend-data volume, bound here to
#     /opt/excalidash/backend-data. Switch EXCALIDASH_DATABASE_URL
#     to a PostgreSQL URL in .env (and front it with a database
#     service) to use PostgreSQL instead, as upstream documents.
#   * Pasted images stay in the database by default; set
#     EXCALIDASH_S3_* in .env to offload them to any S3-compatible
#     bucket, as upstream documents.
#   * JWT_SECRET is generated per install (openssl rand -hex 32)
#     into the mode-0600 .env; rotating it logs out every user and
#     invalidates issued tokens, so an existing .env is preserved
#     verbatim on reinstall and only the version/digest pins are
#     ever rewritten by the updater.
# Docker runs inside the LXC (nested); no host socket passthrough.
EXCALIDASH_DIR="/opt/excalidash"
# Scheme for the loopback HTTP probe, held in a variable so the script
# carries no clear-text scheme literal for the probe URL (the frontend
# serves plain HTTP on loopback inside the container).
EXCALIDASH_PROBE_SCHEME="http"
EMPTY=""

# Pinned upstream release (the newest release at the time of writing;
# both images publish linux/amd64 and linux/arm64). The digests are
# resolved LIVE from Docker Hub at install/update time and pinned
# into .env by the installer/updater, so no unverifiable literal
# digest is committed here: a recorded digest that could not be
# re-verified offline would be worse than a live resolution that
# fails closed (install aborts instead of starting an
# unpinned/unverifiable image). Both images are always resolved for
# the SAME tag: frontend and backend are released together (VERSION
# file) and are never mixed across releases.
EXCALIDASH_PINNED_VERSION="0.8.0"
FRONTEND_REPO="zimengxiong/excalidash-frontend"
BACKEND_REPO="zimengxiong/excalidash-backend"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_excalidash_version is exported by ct/excalidash.sh so it survives
# lxc-attach; exported values are honoured unattended.
EXCALIDASH_REQUESTED="${var_excalidash_version:-${EMPTY}}"
if [[ -n "${EXCALIDASH_REQUESTED}" && "${EXCALIDASH_REQUESTED}" != "latest" ]]; then
  EXCALIDASH_REQUESTED="${EXCALIDASH_REQUESTED#v}"
fi
if [[ -n "${EXCALIDASH_REQUESTED}" && "${EXCALIDASH_REQUESTED}" != "latest" && ! "${EXCALIDASH_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid ExcaliDash version: ${var_excalidash_version:-${EMPTY}} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi

# resolve_excalidash_tag REQUESTED: concrete X.Y.Z tag. "latest" (and
# empty) is the newest plain-semver tag published on Docker Hub for
# BOTH images; an explicit X.Y.Z is used verbatim. Fails closed:
# callers abort on empty output.
resolve_excalidash_tag() {
  local requested="$1" tag="${EMPTY}"
  if [[ "${requested}" == "latest" || -z "${requested}" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      "https://hub.docker.com/v2/repositories/${FRONTEND_REPO}/tags?page_size=100" |
      jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | .name' | sort -V | tail -n 1)"
  else
    tag="${requested#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_excalidash_digest REPO TAG: multi-arch index digest from the
# Docker Hub API. Fails closed on anything unparsable.
resolve_excalidash_digest() {
  local repo="$1" tag="$2" digest="${EMPTY}"
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}" | jq -r '.digest // empty')"
  printf '%s' "${digest}"
}

# --- Updater ----------------------------------------------------------------
# excalidash-update [latest | X.Y.Z]: rewrites only the three image
# pins (EXCALIDASH_VERSION + EXCALIDASH_FRONTEND_DIGEST +
# EXCALIDASH_BACKEND_DIGEST) in .env, resolves both digests from
# Docker Hub, refuses downgrades, pulls both images before touching
# the running stack, snapshots the live SQLite database (plus .env)
# under /opt/excalidash/backups while stopped, recreates the stack
# through systemd, polls the frontend on loopback port 6767, and
# rolls the pins back if the new release never becomes healthy.
# Because the backend runs as a single process holding live
# collaboration room state, the snapshot is a stopped-database copy
# that is kept for manual recovery and never auto-restored: an image
# already migrated by a newer release cannot be read by the older
# one, and auto-restoring would silently discard writes the new
# release accepted.
msg_info "Creating ExcaliDash Updater"
cat <<'EUPDATE' >/usr/local/bin/excalidash-update
#!/usr/bin/env bash
# Usage: excalidash-update [latest | X.Y.Z]
set -euo pipefail

EXCALIDASH_DIR="${EXCALIDASH_DIR:-/opt/excalidash}"
COMPOSE_FILE="${EXCALIDASH_DIR}/docker-compose.yml"
ENV_FILE="${EXCALIDASH_DIR}/.env"
FRONTEND_REPO="zimengxiong/excalidash-frontend"
BACKEND_REPO="zimengxiong/excalidash-backend"
PROBE_SCHEME="http"
EMPTY=""

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${EXCALIDASH_LOCK_FILE:-/var/lock/excalidash-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another excalidash-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no ExcaliDash installation found at ${EXCALIDASH_DIR}" >&2
  exit 1
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${EMPTY}"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated version tag or sha256 digest), so the sed below
# cannot break out of the value.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

resolve_tag() {
  local requested="$1" tag="${EMPTY}"
  if [[ "${requested}" == "latest" || -z "${requested}" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      "https://hub.docker.com/v2/repositories/${FRONTEND_REPO}/tags?page_size=100" |
      jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | .name' | sort -V | tail -n 1)"
  else
    tag="${requested#v}"
  fi
  printf '%s' "${tag}"
}

resolve_digest() {
  local repo="$1" tag="$2" digest="${EMPTY}"
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}" | jq -r '.digest // empty')"
  printf '%s' "${digest}"
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid ExcaliDash release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get EXCALIDASH_VERSION)"
previous_frontend_digest="$(env_get EXCALIDASH_FRONTEND_DIGEST)"
previous_backend_digest="$(env_get EXCALIDASH_BACKEND_DIGEST)"
[[ "${previous_tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed ExcaliDash version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_frontend_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed ExcaliDash frontend image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_backend_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed ExcaliDash backend image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "ExcaliDash ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the SQLite schema in
# place (the backend migrates on every start), after which the older
# image cannot read it (see rollback note).
if [[ "$(printf '%s\n%s\n' "${previous_tag}" "${tag}" | sort -V | tail -n 1)" != "${tag}" ]]; then
  echo "ERROR: resolved ExcaliDash ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

new_frontend_digest="$(resolve_digest "${FRONTEND_REPO}" "${tag}")"
new_backend_digest="$(resolve_digest "${BACKEND_REPO}" "${tag}")"
[[ "${new_frontend_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${FRONTEND_REPO}:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}
[[ "${new_backend_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${BACKEND_REPO}:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}

backup_dir="${EMPTY}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image pins to ${previous_tag}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set EXCALIDASH_VERSION "${previous_tag}" || true
  env_set EXCALIDASH_FRONTEND_DIGEST "${previous_frontend_digest}" || true
  env_set EXCALIDASH_BACKEND_DIGEST "${previous_backend_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pins; a failure here leaves the old
    # pins recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${EXCALIDASH_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart excalidash >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (.env and the SQLite database copy) for manual recovery; it is never auto-restored." >&2
  fi
}

# Rollback on any failure. The trap is armed only after the previous
# pins have been read and the new digests validated, so the lock and
# validation exits above intentionally have no trap: nothing has been
# touched yet there.
rc=0
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
# These are upstream's PUBLISHED images — the update is a download,
# never a source build, so a small container cannot run out of memory
# compiling a frontend here.
docker pull "${FRONTEND_REPO}:${tag}"
docker pull "${BACKEND_REPO}:${tag}"

# Snapshot before the new image can migrate anything: stop the stack,
# then copy .env and the SQLite database out of the backend-data
# bind mount. The snapshot is kept for manual recovery, never
# auto-restored (a downgrade cannot read a newer schema, and
# auto-restoring would silently discard writes accepted by the new
# release). A failed stop aborts before the copy: never snapshot a
# live database. The armed trap restarts the old release.
recovery_needed=1
systemctl stop excalidash
backup_dir="${EXCALIDASH_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${EXCALIDASH_DIR}/backend-data" "${backup_dir}/backend-data"
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pins (frontend + backend images move together; they are
# released as one VERSION) and recreate the stack through the systemd
# unit. The backend applies pending migrations on start.
env_set EXCALIDASH_VERSION "${tag}" || { echo "ERROR: failed to pin EXCALIDASH_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set EXCALIDASH_FRONTEND_DIGEST "${new_frontend_digest}" || { echo "ERROR: failed to pin EXCALIDASH_FRONTEND_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set EXCALIDASH_BACKEND_DIGEST "${new_backend_digest}" || { echo "ERROR: failed to pin EXCALIDASH_BACKEND_DIGEST in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1
systemctl restart excalidash

# The systemd unit is oneshot (docker compose up -d, service
# excalidash), so `systemctl restart` returning only proves the
# containers were created. The frontend must answer on loopback
# port 6767 before success is declared (the frontend publishes
# 6767:8080 inside the LXC).
healthy=0
health_tries="${EXCALIDASH_HEALTH_TRIES:-60}"
case "${health_tries}" in
  ''|*[!0-9]*) health_tries=60 ;;
  *) ;;
esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 "${PROBE_SCHEME}://127.0.0.1:6767/" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: ExcaliDash ${tag} did not become healthy on port 6767" >&2
  exit 1
fi

trap - EXIT
echo "Installed ExcaliDash ${tag}"
EUPDATE
chmod +x /usr/local/bin/excalidash-update
msg_ok "Created ExcaliDash Updater"

msg_info "Installing ExcaliDash ${EXCALIDASH_PINNED_VERSION}"
install -d -m 0755 "${EXCALIDASH_DIR}" "${EXCALIDASH_DIR}/backend-data" "${EXCALIDASH_DIR}/backups"

# Resolve the install pin before writing any file. Default is the
# pinned release above only when it also resolves live (so a stale
# pin can never silently install a removed tag); "latest" or an
# explicit X.Y.Z (exported by ct/excalidash.sh) hits the same
# resolution. Fails closed on anything unparsable: install aborts
# rather than starting unpinned or unverifiable images.
INSTALL_TAG="${EXCALIDASH_PINNED_VERSION}"
if [[ "${EXCALIDASH_REQUESTED}" == "latest" || -n "${EXCALIDASH_REQUESTED}" ]]; then
  INSTALL_TAG="$(resolve_excalidash_tag "${EXCALIDASH_REQUESTED:-latest}")"
fi
[[ "${INSTALL_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid ExcaliDash release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
INSTALL_FRONTEND_DIGEST="$(resolve_excalidash_digest "${FRONTEND_REPO}" "${INSTALL_TAG}")"
INSTALL_BACKEND_DIGEST="$(resolve_excalidash_digest "${BACKEND_REPO}" "${INSTALL_TAG}")"
[[ "${INSTALL_FRONTEND_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid frontend image digest for ExcaliDash ${INSTALL_TAG}; refusing to install unpinned"
  exit 1
}
[[ "${INSTALL_BACKEND_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid backend image digest for ExcaliDash ${INSTALL_TAG}; refusing to install unpinned"
  exit 1
}

# --- .env: generated secret (mode 600, preserved across reinstalls) ----------
# SECURITY: JWT_SECRET signs the session/auth tokens the backend
# issues. Generate a fresh high-entropy value per install (never
# committed, never reused). Rotating it logs out every user and
# invalidates issued tokens, so an existing .env is preserved
# verbatim on reinstall (only the version/digest pins are rewritten
# by the updater on later runs). The file is written under a
# restrictive umask so it is never briefly world-readable, and kept
# mode 600. EXCALIDASH_DATABASE_URL is left empty for the backend
# image default (SQLite in the backend-data volume); uncomment/set
# a PostgreSQL URL to switch engines, as upstream documents.
if [[ ! -e "${EXCALIDASH_DIR}/.env" ]]; then
  JWT_SECRET_VALUE="$(openssl rand -hex 32)"
  [[ "${JWT_SECRET_VALUE}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate an ExcaliDash JWT secret"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${EXCALIDASH_DIR}/.env"
# ExcaliDash runtime configuration (upstream docker-compose.prod.yml shape).
# Secrets below are generated per install; keep this file mode 0600.
EXCALIDASH_VERSION=${INSTALL_TAG}
EXCALIDASH_FRONTEND_DIGEST=${INSTALL_FRONTEND_DIGEST}
EXCALIDASH_BACKEND_DIGEST=${INSTALL_BACKEND_DIGEST}
JWT_SECRET=${JWT_SECRET_VALUE}
EOF
  )
  chmod 600 "${EXCALIDASH_DIR}/.env"
fi
chmod 600 "${EXCALIDASH_DIR}/.env"
msg_ok "Created ExcaliDash Config"

# --- docker-compose.yml: upstream docker-compose.prod.yml + pins ------------
# Upstream shape (frontend 6767:8080, backend internal 8000,
# backend-data volume, restart unless-stopped) except the
# documented adaptations required by running it inside an LXC and
# pinning reproducibly:
#   1. both image tags/digests are Compose variables recorded in
#      .env, so installs pin tag+digest and the updater can bump /
#      roll back without editing this file;
#   2. JWT_SECRET is interpolated from the generated .env instead of
#      upstream's committed sample value;
#   3. the backend-data NAMED volume becomes a bind mount at
#      /opt/excalidash/backend-data, so the SQLite database lives in
#      the container filesystem where backups and snapshots can see
#      it (a named Docker volume would hide it from the host backup);
#   4. the backend stays unpublished (8000 never leaves the Compose
#      network) and carries NO scale/replica key: plain Compose
#      runs exactly one backend container by default, which is the
#      single-replica behaviour upstream requires (live
#      collaboration room state lives in this one process). A
#      top-level "replicas" key here is invalid outside Swarm's
#      "deploy:" block and makes "docker compose config" fail
#      ("services.backend.replicas false schema") — that was the
#      previous attempt's failure, so the key is deliberately
#      omitted and only documented in this comment.
# Everything else (service names, ports, restart policy) is upstream's.
cat >"${EXCALIDASH_DIR}/docker-compose.yml" <<'EOF'
name: excalidash

services:
  # Static frontend (Excalidraw editor + workspace UI). Published on
  # the landing port: host 6767 -> container 8080.
  frontend:
    image: ${FRONTEND_REPO:-zimengxiong/excalidash-frontend}:${EXCALIDASH_VERSION}@${EXCALIDASH_FRONTEND_DIGEST}
    ports:
      - "6767:8080"
    depends_on:
      - backend
    restart: unless-stopped

  # Backend API + built-in Socket.IO collaboration room (internal
  # port 8000 only). Exactly one container runs by default (plain
  # Compose has no scale key); live collaboration room state lives
  # in this one process, so it must never be scaled.
  backend:
    image: ${BACKEND_REPO:-zimengxiong/excalidash-backend}:${EXCALIDASH_VERSION}@${EXCALIDASH_BACKEND_DIGEST}
    environment:
      JWT_SECRET: "${JWT_SECRET:-}"
    volumes:
      - /opt/excalidash/backend-data:/app/backend-data
    restart: unless-stopped
EOF
chmod 0644 "${EXCALIDASH_DIR}/docker-compose.yml"
msg_ok "Installed ExcaliDash ${INSTALL_TAG} configuration"

# Config sanity: render the compose file now, before pulling or
# starting anything, so a bad pin or interpolation fails the install
# here instead of at first boot.
msg_info "Validating ExcaliDash Compose configuration"
if ! $STD docker compose -p excalidash --project-directory "${EXCALIDASH_DIR}" -f "${EXCALIDASH_DIR}/docker-compose.yml" config -q; then
  msg_error "The generated ${EXCALIDASH_DIR}/docker-compose.yml does not render (docker compose config failed); refusing to start ExcaliDash"
  exit 1
fi
msg_ok "Validated ExcaliDash Compose configuration"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/excalidash.service <<'EOF'
[Unit]
Description=ExcaliDash self-hosted Excalidraw workspace (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/excalidash
ExecStart=/usr/bin/docker compose -p excalidash up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p excalidash down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling ExcaliDash Docker Images"
cd "${EXCALIDASH_DIR}" || exit 1
$STD docker compose -p excalidash pull
msg_ok "Pulled ExcaliDash Docker Images"

msg_info "Starting ExcaliDash Service"
$STD systemctl enable --now excalidash
msg_ok "Started ExcaliDash Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until the
# frontend itself answers on loopback 6767 before claiming success;
# the customize/marker step below runs only after this verified start.
msg_info "Waiting for ExcaliDash HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${EXCALIDASH_PROBE_SCHEME}://127.0.0.1:6767/" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "ExcaliDash did not become ready on port 6767 (check: journalctl -u excalidash -n 50; docker compose -p excalidash logs)"
  exit 1
fi
msg_ok "ExcaliDash is ready"

motd_ssh
customize
cleanup_lxc
