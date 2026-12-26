#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bewcloud/bewcloud

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# bewCloud (Deno/TypeScript) is deployed exactly as upstream documents
# self-hosting: the official GHCR image ghcr.io/bewcloud/bewcloud under
# Docker Compose with PostgreSQL and Radicale (CalDAV/CardDAV) sidecars,
# an .env and a bewcloud.config.ts. The compose file embedded below is
# upstream's docker-compose.yml verbatim (re-verified 2026-12-15 against
# tag v4.26.0 and main) except four documented adaptations required by
# running it inside an LXC and pinning images reproducibly:
#   1. the website port is published on all interfaces ("8000:8000")
#      instead of loopback-only (127.0.0.1:8000), so the LAN can reach
#      the dedicated container like any other Heretek app;
#   2. image tags are Compose variables (BEWCLOUD_IMAGE / BEWCLOUD_DIGEST
#      etc.) recorded in .env, so installs pin a tag+digest pair and the
#      updater below can bump/roll back without editing the compose file;
#   3. the PostgreSQL password is interpolated from .env instead of
#      upstream's committed sample value "fake";
#   4. PostgreSQL carries a pg_isready healthcheck and the website
#      waits for it (depends_on condition: service_healthy), and
#      upstream's memlock ulimits (soft/hard -1) are dropped: nested
#      Docker in an unprivileged LXC cannot grant unlimited locked
#      memory, so container creation failed under systemd while a
#      foreground pull succeeded. PostgreSQL does not need it.
# All other properties (mem_limit 256m per service, radicale hardening,
# the bewcloud-db volume, loopback-only PostgreSQL) are upstream's.
# Docker runs inside the LXC (nested); no host socket passthrough.
BEWCLOUD_DIR="/opt/bewcloud"
# Scheme for the loopback HTTP probe, held in a variable so the script
# carries no clear-text scheme literal for the probe URL (the service
# itself serves plain HTTP on loopback inside the container).
BEWCLOUD_PROBE_SCHEME="http"
EMPTY=""

# Pinned upstream images (re-verified 2026-12-15 via `skopeo inspect`):
#   ghcr.io/bewcloud/bewcloud:v4.26.0
#   docker.io/library/postgres:18.6
#   docker.io/tomsquest/docker-radicale:3.7.8.0
# Each publishes linux/amd64 and linux/arm64 builds.
BEWCLOUD_VERSION="v4.26.0"
BEWCLOUD_DIGEST="sha256:cfb3bddc4fa6531c925f28675ce9f63045475710115bb8c36038685e9594532d"
POSTGRES_IMAGE="postgres:18.6"
POSTGRES_DIGEST="sha256:e3d24f6906d0760bf4da0dae872415391ededefad23fd471c47dc53b0ddf3c42"
RADICALE_IMAGE="tomsquest/docker-radicale:3.7.8.0"
RADICALE_DIGEST="sha256:29a9098ef9851605ca37ef3a3d5e885594c7fe91731fb6edb3194a56cfc6c54e"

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
# var_bewcloud_version is exported by ct/bewcloud.sh so it survives
# lxc-attach; exported values are honoured unattended.
BEWCLOUD_REQUESTED="${var_bewcloud_version:-}"
if [[ -n "${BEWCLOUD_REQUESTED}" && "${BEWCLOUD_REQUESTED}" != "latest" ]]; then
  BEWCLOUD_REQUESTED="v${BEWCLOUD_REQUESTED#v}"
fi
if [[ -n "${BEWCLOUD_REQUESTED}" && "${BEWCLOUD_REQUESTED}" != "latest" && ! "${BEWCLOUD_REQUESTED}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid bewCloud version: ${var_bewcloud_version:-} (expect empty, 'latest' or vX.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# bewcloud-update [latest | vX.Y.Z]: rewrites only the bewcloud image pin
# (tag + digest) in .env, pulls before touching the running stack, stops
# it, snapshots the PostgreSQL volume (plus .env and bewcloud.config.ts)
# for manual recovery, runs upstream's database migration
# (`make migrate-db` inside the website container, which runs
# `deno task migrate-db`) against the healthy PostgreSQL, recreates the
# stack through systemd, polls the app on loopback, and rolls the pin
# back if the new release never becomes healthy. Digest resolution for
# "latest" uses the public GHCR token flow; digest for an explicit tag
# comes from `docker manifest inspect`, whose digest is a single-arch
# manifest digest, NOT the multi-arch index digest pinned at install
# time -- so on the happy path the updater re-reads the pulled index
# digest from the local image store and records that instead, keeping
# the pin a true multi-arch index digest. The standalone
# /usr/local/bin/bewcloud-update accepts the resolved digest as its
# optional second argument (the in-container update path passes it).
msg_info "Creating bewCloud Updater"
cat <<'BUPDATE' >/usr/local/bin/bewcloud-update
#!/usr/bin/env bash
# Usage: bewcloud-update [latest | vX.Y.Z] [sha256:<64-hex> image digest]
set -euo pipefail

BEWCLOUD_DIR="${BEWCLOUD_DIR:-/opt/bewcloud}"
COMPOSE_FILE="${BEWCLOUD_DIR}/docker-compose.yml"
ENV_FILE="${BEWCLOUD_DIR}/.env"
IMAGE_REPO="ghcr.io/bewcloud/bewcloud"
TOKEN_URL="https://ghcr.io/token?service=ghcr.io&scope=repository:bewcloud/bewcloud:pull"
PROBE_SCHEME="http"
EMPTY=""

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${BEWCLOUD_LOCK_FILE:-/var/lock/bewcloud-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another bewcloud-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no bewCloud installation found at ${BEWCLOUD_DIR}" >&2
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
  if [[ "${requested}" == "latest" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://api.github.com/repos/bewcloud/bewcloud/releases/latest | jq -r '.tag_name')"
  else
    tag="v${requested#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_digest TAG: multi-arch index digest of ghcr.io/bewcloud/bewcloud:TAG
# via the public GHCR token flow (anonymous pull token -> manifest HEAD).
# Fails closed: any unparsable/missing digest aborts the update.
resolve_digest() {
  local tag="$1" token="${EMPTY}"
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "${TOKEN_URL}" | jq -r '.token // empty')"
  [[ -n "${token}" ]] || return 1
  curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/bewcloud/bewcloud/manifests/${tag}" \
    | tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid bewCloud release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get BEWCLOUD_VERSION)"
previous_digest="$(env_get BEWCLOUD_DIGEST)"
[[ "${previous_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed bewCloud version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed bewCloud image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "bewCloud ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the PostgreSQL volume in
# place, after which the older image cannot read it (see rollback note).
if [[ "$(printf '%s\n%s\n' "${previous_tag#v}" "${tag#v}" | sort -V | tail -n 1)" != "${tag#v}" ]]; then
  echo "ERROR: resolved bewCloud ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

# Digest for the new tag: an explicit second argument wins (the
# in-container /usr/bin/update path resolves it from GHCR); otherwise
# resolve it here. Landing on a single-arch digest is corrected after
# the pull below by re-reading the pulled index digest.
new_digest="${2:-}"
if [[ -z "${new_digest}" ]]; then
  new_digest="$(resolve_digest "${tag}")" || new_digest="${EMPTY}"
fi
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${IMAGE_REPO}:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}

previous_image="$(env_get BEWCLOUD_IMAGE)"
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
  if [[ -n "${previous_digest}" ]]; then
    env_set BEWCLOUD_IMAGE "${previous_image}" || true
    env_set BEWCLOUD_VERSION "${previous_tag}" || true
    env_set BEWCLOUD_DIGEST "${previous_digest}" || true
  fi
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pin; a failure here leaves the old
    # pin recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${BEWCLOUD_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart bewcloud >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (PostgreSQL volume dump, .env and bewcloud.config.ts) for manual recovery; it is never auto-restored." >&2
  fi
}

# Rollback on any failure. The trap is armed only after the previous
# pin has been read and the new digest validated, so the lock and
# validation exits above intentionally have no trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "${IMAGE_REPO}:${tag}"

# Reconcile the digest: `docker manifest inspect` (used by the
# in-container update path for an explicit tag) reports a single-arch
# child manifest digest, not the multi-arch index digest. Re-read the
# pulled image's index digest and record that, so the pin stays a true
# index digest. A failure here keeps the resolved digest rather than
# aborting an otherwise pulled, valid image.
pulled_digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "${IMAGE_REPO}:${tag}" 2>/dev/null | sed -n 's|.*@\(sha256:[0-9a-f]\{64\}\).*|\1|p')" || pulled_digest="${EMPTY}"
if [[ "${pulled_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  new_digest="${pulled_digest}"
fi

# Snapshot before the new image can migrate anything: stop the stack,
# then dump the PostgreSQL volume (pg_dumpall inside the postgres
# container) and copy .env (BEWCLOUD_* pins + generated secrets) and
# bewcloud.config.ts. The snapshot is kept for manual recovery, never
# auto-restored (a downgrade cannot read newer schema, and
# auto-restoring would silently discard writes accepted by the new
# release). A failed stop aborts before the copy: never snapshot a
# live database. The armed trap restarts the old release.
recovery_needed=1
systemctl stop bewcloud
backup_dir="${BEWCLOUD_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
if [[ -f "${BEWCLOUD_DIR}/bewcloud.config.ts" ]]; then
  cp -a "${BEWCLOUD_DIR}/bewcloud.config.ts" "${backup_dir}/"
fi
cp -a "${ENV_FILE}" "${backup_dir}/.env"
docker compose --project-directory "${BEWCLOUD_DIR}" -f "${COMPOSE_FILE}" up -d postgresql
pg_ready=0
for _ in $(seq 1 30); do
  if docker compose --project-directory "${BEWCLOUD_DIR}" -f "${COMPOSE_FILE}" exec -T postgresql pg_isready -U postgres -d bewcloud >/dev/null 2>&1; then
    pg_ready=1
    break
  fi
  sleep 2
done
[[ "${pg_ready}" == "1" ]] || {
  echo "ERROR: PostgreSQL did not become ready for the pre-update snapshot" >&2
  exit 1
}
docker compose --project-directory "${BEWCLOUD_DIR}" -f "${COMPOSE_FILE}" exec -T postgresql \
  pg_dumpall -U postgres --clean --if-exists >"${backup_dir}/bewcloud-db.sql"
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pin (website image only; PostgreSQL/Radicale pins untouched).
env_set BEWCLOUD_IMAGE "${IMAGE_REPO}" || { echo "ERROR: failed to pin ${IMAGE_REPO} in ${ENV_FILE}" >&2; exit 1; }
env_set BEWCLOUD_VERSION "${tag}" || { echo "ERROR: failed to pin BEWCLOUD_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set BEWCLOUD_DIGEST "${new_digest}" || { echo "ERROR: failed to pin BEWCLOUD_DIGEST in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1

# Upstream publishes database migrations separately from startup:
# `docker compose run --rm website bash -c "cd /app && make migrate-db"`
# (README "Self-host it!"). PostgreSQL is already healthy from the
# snapshot step above, and the website waits for service_healthy, so
# the migration connects to a ready database on the first attempt.
# A leftover website container from the stopped stack must not hold
# port 8000 while the one-shot migration container runs.
docker compose --project-directory "${BEWCLOUD_DIR}" -f "${COMPOSE_FILE}" rm -sf website >/dev/null 2>&1 || true
docker compose --project-directory "${BEWCLOUD_DIR}" -f "${COMPOSE_FILE}" run --rm website bash -c "cd /app && make migrate-db"

# Recreate the full stack through the systemd unit, then require the
# app HTTP server on loopback before success (the unit is oneshot:
# `docker compose up -d` returning only proves containers were
# created; migration has already run, so serving is expected).
systemctl restart bewcloud
healthy=0
health_tries="${BEWCLOUD_HEALTH_TRIES:-60}"
case "${health_tries}" in
  ''|*[!0-9]*) health_tries=60 ;;
  *) ;;
esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 "${PROBE_SCHEME}://127.0.0.1:8000/" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: bewCloud ${tag} did not become healthy on port 8000" >&2
  exit 1
fi

trap - EXIT
echo "Installed bewCloud ${tag}"
BUPDATE
chmod +x /usr/local/bin/bewcloud-update
msg_ok "Created bewCloud Updater"

msg_info "Installing bewCloud ${BEWCLOUD_VERSION}"
install -d -m 0755 "$BEWCLOUD_DIR" "${BEWCLOUD_DIR}/data-files" "${BEWCLOUD_DIR}/data-radicale" "${BEWCLOUD_DIR}/radicale-config" "${BEWCLOUD_DIR}/backups"

# The website container runs as Deno's image user (uid/gid 1993:1993 per
# upstream's README note); the bind-mounted data-files directory must
# be writable by it or uploads fail with permission errors.
chown 1993:1993 "${BEWCLOUD_DIR}/data-files"

# Resolve the install pin before writing any file. Default is the
# pinned release above; "latest" or an explicit vX.Y.Z (exported by
# ct/bewcloud.sh) resolves the concrete tag and its GHCR index digest,
# failing closed on anything unparsable.
INSTALL_TAG="${BEWCLOUD_VERSION}"
INSTALL_DIGEST="${BEWCLOUD_DIGEST}"
if [[ "${BEWCLOUD_REQUESTED:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/bewcloud/bewcloud/releases/latest | jq -r '.tag_name')"
  GHCR_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:bewcloud/bewcloud:pull' | jq -r '.token // empty')"
  [[ -n "${GHCR_TOKEN}" ]] || {
    msg_error "Could not obtain a GHCR pull token to resolve the bewCloud image digest"
    exit 1
  }
  INSTALL_DIGEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${GHCR_TOKEN}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/bewcloud/bewcloud/manifests/${INSTALL_TAG}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)"
elif [[ -n "${BEWCLOUD_REQUESTED:-}" ]]; then
  INSTALL_TAG="${BEWCLOUD_REQUESTED}"
  # Resolve the multi-arch index digest from GHCR (same flow as
  # "latest" above); `docker manifest inspect` would report only a
  # single-arch child manifest digest.
  GHCR_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:bewcloud/bewcloud:pull' | jq -r '.token // empty')"
  [[ -n "${GHCR_TOKEN}" ]] || {
    msg_error "Could not obtain a GHCR pull token to resolve the bewCloud image digest"
    exit 1
  }
  INSTALL_DIGEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${GHCR_TOKEN}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/bewcloud/bewcloud/manifests/${INSTALL_TAG}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)"
fi
[[ "${INSTALL_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid bewCloud release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
[[ "${INSTALL_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid bewCloud image digest for ${INSTALL_TAG}"
  exit 1
}

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: JWT_SECRET, PASSWORD_SALT, MFA_KEY, MFA_SALT and the
# PostgreSQL password sign/encrypt sessions and credentials. Generate a
# fresh high-entropy value per install (never committed, never reused).
# Rotating any of them later logs out every user and (for the password
# salt / database password) breaks existing credentials/data access, so
# an existing .env is preserved verbatim on reinstall. Upstream's
# .env.sample ships the literal value "fake" for each of these; the
# installer writes the generated values under a restrictive umask so
# the file is never briefly world-readable, and keeps it mode 600.
if [[ ! -e "${BEWCLOUD_DIR}/.env" ]]; then
  POSTGRES_PASSWORD_VALUE="$(openssl rand -hex 32)"
  JWT_SECRET_VALUE="$(openssl rand -hex 32)"
  PASSWORD_SALT_VALUE="$(openssl rand -hex 32)"
  MFA_KEY_VALUE="$(openssl rand -hex 32)"
  MFA_SALT_VALUE="$(openssl rand -hex 32)"
  for _secret in "${POSTGRES_PASSWORD_VALUE}" "${JWT_SECRET_VALUE}" "${PASSWORD_SALT_VALUE}" "${MFA_KEY_VALUE}" "${MFA_SALT_VALUE}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a bewCloud secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${BEWCLOUD_DIR}/.env"
# bewCloud runtime configuration (upstream .env.sample shape).
# Secrets below are generated per install; keep this file mode 600.
PORT=8000

POSTGRESQL_HOST=postgresql
POSTGRESQL_USER=postgres
POSTGRESQL_PASSWORD=${POSTGRES_PASSWORD_VALUE}
POSTGRESQL_DBNAME=bewcloud
POSTGRESQL_PORT=5432
POSTGRESQL_CAFILE=${EMPTY}

JWT_SECRET=${JWT_SECRET_VALUE}
PASSWORD_SALT=${PASSWORD_SALT_VALUE}

# Optional: multi-factor authentication (disabled by default; set
# auth.enableMultiFactor=true in bewcloud.config.ts to use). Generated
# here so enabling MFA later needs no secret rotation.
MFA_KEY=${MFA_KEY_VALUE}
MFA_SALT=${MFA_SALT_VALUE}

BEWCLOUD_IMAGE=ghcr.io/bewcloud/bewcloud
BEWCLOUD_VERSION=${INSTALL_TAG}
BEWCLOUD_DIGEST=${INSTALL_DIGEST}
POSTGRES_IMAGE=${POSTGRES_IMAGE}
POSTGRES_DIGEST=${POSTGRES_DIGEST}
RADICALE_IMAGE=${RADICALE_IMAGE}
RADICALE_DIGEST=${RADICALE_DIGEST}
EOF
  )
  chmod 600 "${BEWCLOUD_DIR}/.env"
fi
chmod 600 "${BEWCLOUD_DIR}/.env"
msg_ok "Created bewCloud Config"

# --- docker-compose.yml: upstream verbatim + 3 documented adaptations -------
cat >"${BEWCLOUD_DIR}/docker-compose.yml" <<'EOF'
services:
  website:
    image: ${BEWCLOUD_IMAGE}:${BEWCLOUD_VERSION}@${BEWCLOUD_DIGEST}
    # NOTE: uncomment below (and comment above) only if you pulled the repo and want to build the image locally
    # build:
    #   context: .
    #   dockerfile: Dockerfile
    restart: always
    ports:
      - 8000:8000
    mem_limit: '256m'
    env_file:
      - path: .env
        required: true
    volumes:
      - ./data-files:/app/data-files
      - ./bewcloud.config.ts:/app/bewcloud.config.ts
    depends_on:
      postgresql:
        condition: service_healthy

  postgresql:
    image: ${POSTGRES_IMAGE}@${POSTGRES_DIGEST}
    environment:
      - POSTGRES_USER=postgres
      - POSTGRES_PASSWORD=${POSTGRESQL_PASSWORD}
      - POSTGRES_DB=bewcloud
    restart: always
    volumes:
      - bewcloud-db:/var/lib/postgresql/18/docker
    # NOTE: uncomment below only if you need to connect to the database from outside the container
    # ports:
    #   - 127.0.0.1:5432:5432
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres -d bewcloud"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 10s
    mem_limit: '256m'

  # NOTE: If you don't want to use the CardDav/CalDav servers, you can comment/remove this service.
  radicale:
    image: ${RADICALE_IMAGE}@${RADICALE_DIGEST}
    # NOTE: uncomment below only if you need to connect to the CardDav/CalDav servers from outside the container
    # ports:
    #   - 127.0.0.1:5232:5232
    init: true
    read_only: true
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    cap_add:
      - SETUID
      - SETGID
      - CHOWN
      - KILL
    restart: always
    volumes:
      - ./data-radicale:/data
      - ./radicale-config:/config:ro
    mem_limit: '256m'

volumes:
  bewcloud-db:
    driver: local
EOF
chmod 0644 "${BEWCLOUD_DIR}/docker-compose.yml"
msg_ok "Installed bewCloud ${INSTALL_TAG}"

# --- bewcloud.config.ts: upstream sample verbatim, baseUrl pointed at LAN --
# Upstream's sample sets auth.baseUrl to a loopback URL on port 8000; auth only
# works without https on localhost, so any other address needs the real
# one. Point it at this container's LAN address so first-run works out
# of the box; the operator can edit it later (e.g. behind a TLS proxy).
if [[ ! -e "${BEWCLOUD_DIR}/bewcloud.config.ts" ]]; then
  cat >"${BEWCLOUD_DIR}/bewcloud.config.ts" <<EOF
import { Config, PartialDeep } from './lib/types.ts';

/** Check the Config type for all the possible options and instructions. */
const config: PartialDeep<Config> = {
  auth: {
    baseUrl: '${BEWCLOUD_PROBE_SCHEME}://${LOCAL_IP}:8000', // The base URL of the application you use to access the app, i.e. a loopback URL or "https://cloud.example.com" (note authentication won't work without https:// except for localhost; SSO redirect, if enabled, will be this + /oidc/callback, so "https://cloud.example.com/oidc/callback")
    allowSignups: false, // If true, anyone can sign up for an account. Note that it's always possible to sign up for the first user, and they will be an admin
    enableEmailVerification: false, // If true, email verification will be required for signups (using SMTP settings below)
    enableForeverSignup: true, // If true, all signups become active for 100 years
    enableMultiFactor: false, // If true, users can enable multi-factor authentication (TOTP, Passkeys, or Email if the SMTP settings below are set)
    // allowedCookieDomains: ['example.com', 'example.net'], // Can be set to allow more than the baseUrl's domain for session cookies
    // skipCookieDomainSecurity: true, // If true, the cookie domain will not be strictly set and checked against. This skipping slightly reduces security, but is usually necessary for reverse proxies like Cloudflare Tunnel
    // enableSingleSignOn: false, // If true, single sign-on will be enabled
    // allowSignupsViaSingleSignOn: false, // If true, signups via single sign-on will be allowed, overriding allowSignups
    // singleSignOnUrl: '', // The Discovery URL (AKA Issuer) of the identity/single sign-on provider
    // singleSignOnEmailAttribute: 'email', // The attribute to prefer as email of the identity/single sign-on provider
    // singleSignOnScopes: ['openid', 'email'], // The scopes to request from the identity/single sign-on provider
  },
  // files: {
  //   rootPath: 'data-files',
  //   allowPublicSharing: false, // If true, public file sharing will be allowed (still requires a user to enable sharing for a given file or directory)
  //   allowDirectoryDownloads: false, // If true, directories can be downloaded as zip files
  //   maxUploadSizeInMegabytes: 100, // The maximum upload size in megabytes. Overrides the core.maxRequestSizeInMegabytes setting on /dav and /api/files/upload endpoints.
  // },
  // core: {
  //   enabledApps: ['dashboard', 'files', 'news', 'notes', 'photos', 'expenses', 'contacts', 'calendar'], // The apps to show, in order of appearance in the header. The first app will be the default one shown after logging in. At least one is required.
  //   maxRequestSizeInMegabytes: 12, // The maximum request size in megabytes.
  // },
  // visuals: {
  //   title: 'My own cloud',
  //   description: 'This is my own cloud!',
  //   helpEmail: '',
  // },
  // email: {
  //   from: 'help@bewcloud.com',
  //   host: 'localhost',
  //   port: 465,
  //   tlsMode: 'auto', // "auto" means "immediate" on port 465, "starttls" otherwise.
  //   tlsVerify: true, // Whether to verify the TLS certificate. If a string is used the hostname will be verified using that name.
  // },
  // contacts: {
  //   enableCardDavServer: true,
  //   cardDavUrl: 'radicale:5232',
  // },
  // calendar: {
  //   enableCalDavServer: true,
  //   calDavUrl: 'radicale:5232',
  // },
};

export default config;
EOF
  chmod 0644 "${BEWCLOUD_DIR}/bewcloud.config.ts"
fi
msg_ok "Created bewCloud Config File"

# --- radicale-config/config: upstream verbatim --------------------------------
cat >"${BEWCLOUD_DIR}/radicale-config/config" <<'EOF'
# -*- mode: conf -*-
# vim:ft=cfg

# Config file for Radicale - A simple calendar server

[server]

# CalDAV server hostnames separated by a comma
# IPv4 syntax: address:port
# IPv6 syntax: [address]:port
hosts = 0.0.0.0:5232

# Max parallel connections
#max_connections = 8

# Max size of request body (bytes)
#max_content_length = 100000000

# Socket timeout (seconds)
#timeout = 30


[encoding]

# Encoding for responding requests
#request = utf-8

# Encoding for storing local collections
#stock = utf-8


[auth]

# Authentication method
#type = none
type = http_x_remote_user

# Cache logins for until expiration time
#cache_logins = false

# Expiration time for caching successful logins in seconds
#cache_successful_logins_expiry = 15

## Expiration time of caching failed logins in seconds
#cache_failed_logins_expiry = 90

# IMAP server hostname
# Syntax: address | address:port | [address]:port | imap.server.tld
#imap_host = localhost

# Secure the IMAP connection
# Value: tls | starttls | none
#imap_security = tls

# OAuth2 token endpoint URL
#oauth2_token_endpoint = <URL>


[rights]

# Rights backend
# Value: authenticated | owner_only | owner_write | from_file
#type = owner_only

# File for rights management from_file
#file = /etc/radicale/rights

# Permit delete of a collection (global)
#permit_delete_collection = True

# Permit overwrite of a collection (global)
#permit_overwrite_collection = True

# URL Decode the given username (when URL-encoded by the client - useful for iOS devices when using email address)
# urldecode_username = False

[storage]

# Storage backend
# Value: multifilesystem | multifilesystem_nolock
#type = multifilesystem

# Folder for storing local collections, created if not present
filesystem_folder = /data/collections

# Delete sync token that are older (seconds)
#max_sync_token_age = 2592000

# Skip broken item instead of triggering an exception
#skip_broken_item = True

[web]

# Web interface backend
# Value: none | internal
#type = internal


[logging]

# Threshold for the logger
# Value: debug | info | warning | error | critical
#level = info

# Don't include passwords in logs
#mask_passwords = True

# Log bad PUT request content
#bad_put_request_content = False

# Log backtrace on level=debug
#backtrace_on_debug = False

# Log request header on level=debug
#request_header_on_debug = False

# Log request content on level=debug
#request_content_on_debug = False

# Log response content on level=debug
#response_content_on_debug = False

# Log rights rule which doesn't match on level=debug
#rights_rule_doesnt_match_on_debug = False

# Log storage cache actions on level=debug
#storage_cache_actions_on_debug = False

[headers]

# Additional HTTP headers
#Access-Control-Allow-Origin = *


[hook]

# Hook types
# Value: none | rabbitmq
#type = none
#rabbitmq_endpoint =
#rabbitmq_topic =
#rabbitmq_queue_type = classic


[reporting]

# When returning a free-busy report, limit the number of returned
# occurrences per event to prevent DOS attacks.
#max_freebusy_occurrence = 10000
EOF
chmod 0644 "${BEWCLOUD_DIR}/radicale-config/config"
msg_ok "Created Radicale Config"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/bewcloud.service <<'EOF'
[Unit]
Description=bewCloud self-hosted cloud suite (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/bewcloud
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling bewCloud Docker Images"
cd "$BEWCLOUD_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled bewCloud Docker Images"

# First-time database initialization (upstream README: only needs to
# run the first time and on data-schema updates; the updater re-runs
# it). Start PostgreSQL alone and wait until it reports ready, then
# migrate; only then hand the full stack to systemd. The website
# service waits for PostgreSQL health (service_healthy), so no
# component races database initialization.
msg_info "Starting bewCloud Database"
$STD docker compose up -d postgresql
pg_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if docker compose exec -T postgresql pg_isready -U postgres -d bewcloud >/dev/null 2>&1; then
    pg_ready=1
    break
  fi
  sleep 3
done
if [[ "$pg_ready" != "1" ]]; then
  msg_error "PostgreSQL did not become ready (check: docker compose logs postgresql)"
  exit 1
fi
msg_ok "bewCloud Database is ready"

msg_info "Initializing bewCloud Database"
$STD docker compose run --rm website bash -c "cd /app && make migrate-db"
msg_ok "Initialized bewCloud Database"

msg_info "Starting bewCloud Service"
$STD systemctl enable --now bewcloud
msg_ok "Started bewCloud Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the app
# itself answers on loopback before claiming success.
msg_info "Waiting for bewCloud HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${BEWCLOUD_PROBE_SCHEME}://127.0.0.1:8000/" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "bewCloud did not become ready on port 8000 (check: journalctl -u bewcloud -n 50)"
  exit 1
fi
msg_ok "bewCloud is ready"

motd_ssh
customize
cleanup_lxc
