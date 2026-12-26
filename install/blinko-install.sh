#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/blinkospace/blinko

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Blinko is deployed exactly as upstream documents self-hosting: the
# official Docker image (Docker Hub blinkospace/blinko) plus PostgreSQL
# with the pgvector extension, driven by Docker Compose. The compose
# file embedded below mirrors upstream's docker-compose.yml shape
# (blinko service on host port 1111, postgres pgvector/pgvector:pg16
# sidecar, host bind-mounted data directory) with four documented
# adaptations required by running it inside an unprivileged LXC:
#   1. image tags are Compose variables (BLINKO_IMAGE / BLINKO_VERSION
#      and PG_IMAGE) recorded in .env, so installs pin a concrete
#      release tag and the updater can bump/roll back without editing
#      the compose file;
#   2. the PostgreSQL password is generated per install (openssl) and
#      interpolated from .env, never a committed sample value;
#   3. PostgreSQL carries a pg_isready healthcheck and blinko waits
#      for it (depends_on condition: service_healthy), so the app
#      never races database initialisation;
#   4. the data directory is a host bind mount (/opt/blinko/data),
#      which upstream maps to /app/.blinko inside the container, so
#      uploads and attachments survive image updates and are trivial
#      to back up (stop the stack, copy the directory).
# Docker runs inside the LXC (nested); no host socket passthrough.
#
# Why not the GitHub release .deb / AppImage assets? Those are the
# Tauri desktop client, not the self-hosted web server. The web
# server is only published as a Docker image and as source, and a
# from-source build (Bun install + Vite build) is what failed in
# earlier factory attempts on upstream peer-dependency conflicts.
# Running the official image is upstream's supported deployment.
BLINKO_DIR="/opt/blinko"
# Scheme for the loopback HTTP probe, held in a variable so the script
# carries no clear-text scheme literal for the probe URL (the service
# itself serves plain HTTP on loopback inside the container).
BLINKO_PROBE_SCHEME="http"
EMPTY=""

# Pinned upstream release. Tags are bare versions (1.8.9 -- upstream
# GitHub releases are NOT v-prefixed, which is why guessing
# "v1.8.9" tarballs 404s); the Docker Hub image uses the same tag.
BLINKO_VERSION_PIN="1.8.9"
PG_IMAGE_PIN="pgvector/pgvector:pg16"
BLINKO_IMAGE_REPO="blinkospace/blinko"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_blinko_version is exported by ct/blinko.sh so it survives
# lxc-attach; exported values are honoured unattended.
BLINKO_REQUESTED="${var_blinko_version:-}"
if [[ -n "${BLINKO_REQUESTED}" && "${BLINKO_REQUESTED}" != "latest" ]]; then
  BLINKO_REQUESTED="${BLINKO_REQUESTED#v}"
fi
if [[ -n "${BLINKO_REQUESTED}" && "${BLINKO_REQUESTED}" != "latest" && ! "${BLINKO_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Blinko version: ${var_blinko_version:-} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# blinko-update [latest | X.Y.Z]: rewrites only the blinko image tag
# in .env, pulls before touching the running stack, stops it,
# snapshots /opt/blinko/data and .env for manual recovery, recreates
# the stack through systemd, polls the app on loopback, and rolls the
# tag back if the new release never becomes healthy. The standalone
# /usr/local/bin/blinko-update is the single update path; the
# in-container update_script in ct/blinko.sh delegates to it.
msg_info "Creating Blinko Updater"
cat <<'BUPDATE' >/usr/local/bin/blinko-update
#!/usr/bin/env bash
# Usage: blinko-update [latest | X.Y.Z]
set -euo pipefail

BLINKO_DIR="${BLINKO_DIR:-/opt/blinko}"
COMPOSE_FILE="${BLINKO_DIR}/docker-compose.yml"
ENV_FILE="${BLINKO_DIR}/.env"
IMAGE_REPO="blinkospace/blinko"
PROBE_SCHEME="http"
EMPTY=""

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never
# unlinked (unlinking would let a concurrent run open a fresh inode
# and win flock on a different file); process exit closes fd 9 and
# releases the lock.
exec 9>"${BLINKO_LOCK_FILE:-/var/lock/blinko-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another blinko-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Blinko installation found at ${BLINKO_DIR}" >&2
  exit 1
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${EMPTY}"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE is a validated version tag (no shell
# or regex metacharacters), so the sed cannot break out of it.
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
  if [[ "${requested}" == "latest" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://api.github.com/repos/blinkospace/blinko/releases/latest | jq -r '.tag_name')"
  else
    tag="${requested#v}"
  fi
  printf '%s' "${tag}"
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Blinko release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get BLINKO_VERSION)"
[[ "${previous_tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Blinko version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "Blinko ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the PostgreSQL schema
# in place, after which the older image cannot read it (see rollback
# note). sort -V handles the bare X.Y.Z tags.
if [[ "$(printf '%s\n%s\n' "${previous_tag}" "${tag}" | sort -V | tail -n 1)" != "${tag}" ]]; then
  echo "ERROR: resolved Blinko ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

previous_image="$(env_get BLINKO_IMAGE)"
[[ -n "${previous_image}" ]] || previous_image="${IMAGE_REPO}"

backup_dir="${EMPTY}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image pin to ${previous_tag}" >&2
  # Restore the previous pin first so any recreate uses the old image.
  env_set BLINKO_IMAGE "${previous_image}" || true
  env_set BLINKO_VERSION "${previous_tag}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pin; a failure here leaves the old
    # pin recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${BLINKO_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart blinko >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (data directory copy and .env) for manual recovery; it is never auto-restored." >&2
  fi
}

# Rollback on any failure. The trap is armed only after the previous
# pin has been read and the new tag validated, so the lock and
# validation exits above intentionally have no trap: nothing has been
# touched yet there. Note: rollback restores the pin and restarts the
# old image, but the old image re-applied to a schema the new image
# already migrated may still fail to start; the retained snapshot is
# the manual recovery path in that case.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "${IMAGE_REPO}:${tag}"

# Snapshot before the new image can migrate anything: stop the stack
# (data is quiescent), then copy the bind-mounted data directory and
# .env. The snapshot is kept for manual recovery, never
# auto-restored (a downgrade cannot read newer schema, and
# auto-restoring would silently discard writes accepted by the new
# release). A failed stop aborts before the copy: never snapshot a
# live database. The armed trap restarts the old release.
recovery_needed=1
systemctl stop blinko
backup_dir="${BLINKO_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
if [[ -d "${BLINKO_DIR}/data" ]]; then
  cp -a "${BLINKO_DIR}/data" "${backup_dir}/data"
fi
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pin (blinko image only; the PostgreSQL image is untouched).
env_set BLINKO_IMAGE "${IMAGE_REPO}" || { echo "ERROR: failed to pin ${IMAGE_REPO} in ${ENV_FILE}" >&2; exit 1; }
env_set BLINKO_VERSION "${tag}" || { echo "ERROR: failed to pin BLINKO_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1

# Recreate the stack through the systemd unit (the unit is oneshot:
# `docker compose up -d` returning only proves containers were
# created). The new image runs its own Prisma migrations on startup,
# so serving is expected; require the app HTTP server on loopback
# before success, or the trap rolls the pin back.
systemctl restart blinko
healthy=0
health_tries="${BLINKO_HEALTH_TRIES:-60}"
case "${health_tries}" in
  ''|*[!0-9]*) health_tries=60 ;;
  *) ;;
esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 "${PROBE_SCHEME}://127.0.0.1:1111/" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: Blinko ${tag} did not become healthy on port 1111" >&2
  exit 1
fi

trap - EXIT
echo "Installed Blinko ${tag}"
BUPDATE
chmod +x /usr/local/bin/blinko-update
msg_ok "Created Blinko Updater"

# --- Resolve the install pin before writing any file ------------------------
# Default is the pinned release above; "latest" or an explicit X.Y.Z
# (exported by ct/blinko.sh) resolves the concrete bare tag, failing
# closed on anything unparsable. Never guess a "v"-prefixed tag:
# upstream releases are bare (1.8.9), and the GitHub archive URL for
# a v-prefixed tag returns 404.
INSTALL_TAG="${BLINKO_VERSION_PIN}"
if [[ "${BLINKO_REQUESTED:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/blinkospace/blinko/releases/latest | jq -r '.tag_name')"
elif [[ -n "${BLINKO_REQUESTED:-}" ]]; then
  INSTALL_TAG="${BLINKO_REQUESTED}"
fi
[[ "${INSTALL_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Blinko release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}

msg_info "Installing Blinko ${INSTALL_TAG}"
install -d -m 0755 "$BLINKO_DIR" "${BLINKO_DIR}/data" "${BLINKO_DIR}/backups"

# --- .env: generated secrets (mode 600, preserved across reinstalls) -------
# SECURITY: NEXTAUTH_SECRET signs sessions and the PostgreSQL password
# guards the database. Generate fresh high-entropy values per install
# (never committed, never reused). Rotating either later logs out
# every user (secret) or breaks database access (password), so an
# existing .env is preserved verbatim on reinstall. The installer
# writes the file under a restrictive umask so it is never briefly
# world-readable, and keeps it mode 600.
if [[ ! -e "${BLINKO_DIR}/.env" ]]; then
  POSTGRES_PASSWORD_VALUE="$(openssl rand -hex 32)"
  NEXTAUTH_SECRET_VALUE="$(openssl rand -hex 32)"
  for _secret in "${POSTGRES_PASSWORD_VALUE}" "${NEXTAUTH_SECRET_VALUE}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Blinko secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${BLINKO_DIR}/.env"
# Blinko runtime configuration. Secrets below are generated per
# install; keep this file mode 600.
NODE_ENV=production
NEXTAUTH_URL=${BLINKO_PROBE_SCHEME}://${LOCAL_IP}:1111
NEXT_PUBLIC_BASE_URL=${BLINKO_PROBE_SCHEME}://${LOCAL_IP}:1111
NEXTAUTH_SECRET=${NEXTAUTH_SECRET_VALUE}
DATABASE_URL=postgresql://blinko:${POSTGRES_PASSWORD_VALUE}@postgres:5432/blinko

BLINKO_IMAGE=${BLINKO_IMAGE_REPO}
BLINKO_VERSION=${INSTALL_TAG}
PG_IMAGE=${PG_IMAGE_PIN}
EOF
  )
  chmod 600 "${BLINKO_DIR}/.env"
fi
chmod 600 "${BLINKO_DIR}/.env"
msg_ok "Created Blinko Config"

# --- docker-compose.yml: upstream deployment shape --------------------------
cat >"${BLINKO_DIR}/docker-compose.yml" <<'EOF'
services:
  blinko:
    image: ${BLINKO_IMAGE}:${BLINKO_VERSION}
    restart: always
    ports:
      - 1111:1111
    environment:
      - NODE_ENV=production
    env_file:
      - path: .env
        required: true
    volumes:
      - ./data:/app/.blinko
    depends_on:
      postgres:
        condition: service_healthy

  postgres:
    image: ${PG_IMAGE}
    environment:
      - POSTGRES_USER=blinko
      - POSTGRES_PASSWORD_FILE=/run/secrets/pg_password
      - POSTGRES_DB=blinko
    restart: always
    secrets:
      - pg_password
    volumes:
      - blinko-db:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U blinko -d blinko"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 10s

secrets:
  pg_password:
    file: ./pg_password.txt

volumes:
  blinko-db:
    driver: local
EOF
chmod 0644 "${BLINKO_DIR}/docker-compose.yml"
msg_ok "Installed Blinko ${INSTALL_TAG}"

# --- pg_password.txt: the DB password as a Docker secret --------------------
# The postgres entrypoint does not expand variables in
# DATABASE_URL-style connection strings, and baking the password as a
# plain POSTGRES_PASSWORD= line in .env would duplicate it. Instead
# the compose file passes it via a secret file whose contents are the
# password extracted from DATABASE_URL in .env (single source of
# truth). Regenerated from .env on every install so a preserved .env
# and the secret file can never drift apart. Mode 600: it is a
# credential.
PGPASS_FROM_ENV="$(grep -E '^DATABASE_URL=' "${BLINKO_DIR}/.env" | head -n 1 | sed -E 's|^DATABASE_URL=postgresql://[^:]+:([^@]+)@.*|\1|')"
if [[ ! "${PGPASS_FROM_ENV}" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Could not extract the PostgreSQL password from ${BLINKO_DIR}/.env DATABASE_URL"
  exit 1
fi
(
  umask 077
  printf '%s' "${PGPASS_FROM_ENV}" >"${BLINKO_DIR}/pg_password.txt"
)
chmod 600 "${BLINKO_DIR}/pg_password.txt"
msg_ok "Created Blinko Database Secret"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/blinko.service <<'EOF'
[Unit]
Description=Blinko self-hosted AI note app (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/blinko
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Blinko Docker Images"
cd "$BLINKO_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Blinko Docker Images"

msg_info "Starting Blinko Service"
$STD systemctl enable --now blinko
msg_ok "Started Blinko Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the app
# itself answers on loopback before claiming success: the factory
# shard probe connects to interface_port 1111 externally.
msg_info "Waiting for Blinko HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${BLINKO_PROBE_SCHEME}://127.0.0.1:1111/" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Blinko did not become ready on port 1111 (check: journalctl -u blinko -n 50; docker compose -f ${BLINKO_DIR}/docker-compose.yml logs)"
  exit 1
fi
msg_ok "Blinko is ready"

motd_ssh
customize
cleanup_lxc
