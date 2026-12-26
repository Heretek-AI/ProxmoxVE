#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cortezaproject/corteza
# Corteza CRM variant: same proven Corteza 2026.9.1 monolith + PostgreSQL stack as the generic Corteza app, isolated under /opt/corteza-crm with its own systemd unit (corteza-crm.service) and updater (corteza-crm-update) so both apps can coexist. The CRM experience is Corteza built-in CRM workspace (accounts, contacts, deals/pipeline, activities) served by the monolith webapps.

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Corteza (Go monolith server + bundled web frontend) is deployed
# exactly as upstream documents the production Docker path: the
# official cortezaproject/corteza server image under Docker Compose
# with a PostgreSQL sidecar (docs.cortezaproject.org "Multi-Image
# PostgreSQL", re-verified 2026-12-15 against tag 2026.9.1 /
# docs 2026.9). The compose stack embedded below follows upstream's
# example with the adaptations required inside an unprivileged LXC:
#   1. the server port is published on all interfaces ("9000:80")
#      instead of behind upstream's external nginx proxy network +
#      VIRTUAL_HOST/LETSENCRYPT_HOST companion variables, so the
#      LAN can reach the dedicated container like any other Heretek
#      app (upstream's own Dockerfile listens on container port 80
#      and /healthcheck on it);
#   2. image tags are Compose variables (CORTEZA_IMAGE /
#      CORTEZA_VERSION / CORTEZA_DIGEST, POSTGRES_IMAGE /
#      POSTGRES_DIGEST) recorded in .env, so installs pin a
#      tag+digest pair and the updater below can bump/roll back
#      without editing the compose file;
#   3. the PostgreSQL password and AUTH_JWT_SECRET are generated
#      per install (upstream's example ships the literal value
#      "corteza" / a demo JWT secret) instead of the sample values;
#   4. database and server state live in bind-mounted directories
#      under /opt/corteza-crm (data/db, data/server) per upstream's
#      example, so backups are plain filesystem copies of a stopped
#      stack.
# PostgreSQL stays container-internal (no published port, internal
# compose network only); only the Corteza web port 9000 is published.
# CRM preset: after first-run setup, sign in to Corteza Admin and enable/import
# the bundled CRM namespace (accounts, contacts, deals, activities) from the
# app launcher. This dedicated container keeps its own database volume, so the
# generic Corteza app can run side-by-side without sharing CRM data.
# Docker runs inside the LXC (nested); no host socket passthrough.
CORTEZA_DIR="/opt/corteza-crm"

# Pinned upstream images (re-verified 2026-12-15 via the Docker Hub
# registry manifest API):
#   cortezaproject/corteza:2026.9.1       (linux/amd64 single-arch
#     manifest; Corteza publishes no arm64 build — see README.docker)
#   postgres:15                           (upstream's documented
#     version range for 2026.9 is PostgreSQL 13-15)
# Corteza 2026.9.1 is the latest stable GitHub release at install
# time; verify the tags/digests before bumping CORTEZA_VERSION.
CORTEZA_VERSION="2026.9.1"
CORTEZA_DIGEST="sha256:24d6cae58c5cc9c2bb872752a3a06281d30518c72961c1f063fdd9b029d17b08"
POSTGRES_IMAGE="postgres:15"
POSTGRES_DIGEST="sha256:868b5ee219026c0f34c99d696d4494ccb3705cf1a18bed1e0b9de64d9c011ccd"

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
# var_corteza_crm_version is exported by ct/corteza-crm.sh so it survives
# lxc-attach; exported values are honoured unattended.
CORTEZA_REQUESTED="${var_corteza_crm_version:-}"
if [[ -n "${CORTEZA_REQUESTED}" && "${CORTEZA_REQUESTED}" != "latest" ]]; then
  CORTEZA_REQUESTED="${CORTEZA_REQUESTED#v}"
fi
if [[ -n "${CORTEZA_REQUESTED}" && "${CORTEZA_REQUESTED}" != "latest" && ! "${CORTEZA_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Corteza CRM version: ${var_corteza_crm_version:-} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# corteza-crm-update [latest | X.Y.Z] [sha256:<64-hex> image digest]:
# rewrites only the Corteza image pin (tag + digest) in .env, pulls
# before touching the running stack, stops it, snapshots the
# PostgreSQL data directory plus .env for manual recovery, starts
# the new server (its provisioning/block migrations run at startup:
# PROVISION_ALWAYS semantics per upstream's upgrade guide), polls
# the app on loopback, and rolls the pin back if the new release
# never becomes healthy. Digest resolution for "latest" uses the
# public Docker Hub token flow; digest for an explicit tag comes
# from the same registry flow. The standalone
# /usr/local/bin/corteza-crm-update accepts the resolved digest as its
# optional second argument (the in-container update path passes it).
msg_info "Creating Corteza CRM Updater"
cat <<'CUPDATE' >/usr/local/bin/corteza-crm-update
#!/usr/bin/env bash
# Usage: corteza-crm-update [latest | X.Y.Z] [sha256:<64-hex> image digest]
set -euo pipefail

CORTEZA_DIR="${CORTEZA_DIR:-/opt/corteza-crm}"
COMPOSE_FILE="${CORTEZA_DIR}/docker-compose.yml"
ENV_FILE="${CORTEZA_DIR}/.env"
IMAGE_REPO="cortezaproject/corteza"
TOKEN_URL="https://auth.docker.io/token?service=registry.docker.io&scope=repository:cortezaproject/corteza:pull"
MANIFEST_URL="https://registry-1.docker.io/v2/cortezaproject/corteza/manifests"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${CORTEZA_LOCK_FILE:-/var/lock/corteza-crm-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another corteza-crm-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Corteza CRM installation found at ${CORTEZA_DIR}" >&2
  exit 1
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line=""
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
  local requested="$1" tag=""
  if [[ "${requested}" == "latest" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://api.github.com/repos/cortezaproject/corteza/releases/latest | jq -r '.tag_name')"
    tag="${tag#v}"
  else
    tag="v${requested#v}"
    tag="${tag#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_digest TAG: manifest digest of
# cortezaproject/corteza:TAG via the public Docker Hub token flow
# (anonymous pull token -> manifest HEAD). Fails closed: any
# unparsable/missing digest aborts the update.
resolve_digest() {
  local tag="$1" token=""
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "${TOKEN_URL}" | jq -r '.token // empty')"
  [[ -n "${token}" ]] || return 1
  curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "${MANIFEST_URL}/${tag}" \
    | tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Corteza CRM release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get CORTEZA_VERSION)"
previous_digest="$(env_get CORTEZA_DIGEST)"
[[ "${previous_tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Corteza CRM version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed Corteza CRM image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "Corteza ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the PostgreSQL data
# directory in place, after which the older image cannot read it
# (see rollback note).
if [[ "$(printf '%s\n%s\n' "${previous_tag}" "${tag}" | sort -V | tail -n 1)" != "${tag}" ]]; then
  echo "ERROR: resolved Corteza CRM ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

# Digest for the new tag: an explicit second argument wins (the
# in-container /usr/bin/update path resolves it from Docker Hub);
# otherwise resolve it here.
new_digest="${2:-}"
if [[ -z "${new_digest}" ]]; then
  new_digest="$(resolve_digest "${tag}")" || new_digest=""
fi
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${IMAGE_REPO}:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}

previous_image="$(env_get CORTEZA_IMAGE)"
[[ -n "${previous_image}" ]] || previous_image="${IMAGE_REPO}"

backup_dir=""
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
    env_set CORTEZA_IMAGE "${previous_image}" || true
    env_set CORTEZA_VERSION "${previous_tag}" || true
    env_set CORTEZA_DIGEST "${previous_digest}" || true
  fi
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pin; a failure here leaves the old
    # pin recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${CORTEZA_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart corteza-crm >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (PostgreSQL data directory copy, .env) for manual recovery; it is never auto-restored." >&2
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

# Snapshot before the new image can migrate anything: stop the stack,
# then copy the PostgreSQL data directory and .env. The snapshot is
# kept for manual recovery, never auto-restored (a downgrade cannot
# read newer schema, and auto-restoring would silently discard
# writes accepted by the new release). A failed stop aborts before
# the copy: never snapshot a live database. The armed trap restarts
# the old release.
recovery_needed=1
systemctl stop corteza-crm
backup_dir="${CORTEZA_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
if [[ -d "${CORTEZA_DIR}/data/db" ]]; then
  cp -a "${CORTEZA_DIR}/data/db" "${backup_dir}/db"
fi
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pin (server image only; PostgreSQL pin untouched) and
# recreate the stack through the systemd unit. Corteza's provisioning
# and store migrations run on server startup, so starting the new
# release applies the schema upgrade in place.
env_set CORTEZA_IMAGE "${IMAGE_REPO}" || { echo "ERROR: failed to pin ${IMAGE_REPO} in ${ENV_FILE}" >&2; exit 1; }
env_set CORTEZA_VERSION "${tag}" || { echo "ERROR: failed to pin CORTEZA_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set CORTEZA_DIGEST "${new_digest}" || { echo "ERROR: failed to pin CORTEZA_DIGEST in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1
systemctl restart corteza-crm

# The systemd unit is oneshot (docker compose up -d, service corteza),
# so `systemctl restart` returning only proves the containers were
# created. The app's own HTTP server must answer on loopback before
# success is declared (the server publishes 9000:80 inside the LXC;
# upstream's healthcheck probes /healthcheck on container port 80).
healthy=0
health_tries="${CORTEZA_HEALTH_TRIES:-60}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1:9000/healthcheck >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: Corteza ${tag} did not become healthy on port 9000" >&2
  exit 1
fi

trap - EXIT
echo "Installed Corteza CRM ${tag}"
CUPDATE
chmod +x /usr/local/bin/corteza-crm-update
msg_ok "Created Corteza CRM Updater"

msg_info "Installing Corteza CRM ${CORTEZA_VERSION}"
install -d -m 0755 "$CORTEZA_DIR" "${CORTEZA_DIR}/data/db" "${CORTEZA_DIR}/data/server" "${CORTEZA_DIR}/backups"

# Resolve the install pin before writing any file. Default is the
# pinned release above; "latest" or an explicit X.Y.Z (exported by
# ct/corteza.sh) resolves the concrete tag and its Docker Hub
# manifest digest, failing closed on anything unparsable.
INSTALL_TAG="${CORTEZA_VERSION}"
INSTALL_DIGEST="${CORTEZA_DIGEST}"
if [[ "${CORTEZA_REQUESTED:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/cortezaproject/corteza/releases/latest | jq -r '.tag_name')"
  INSTALL_TAG="${INSTALL_TAG#v}"
  DH_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:cortezaproject/corteza:pull' | jq -r '.token // empty')"
  [[ -n "${DH_TOKEN}" ]] || {
    msg_error "Could not obtain a Docker Hub pull token to resolve the Corteza CRM image digest"
    exit 1
  }
  INSTALL_DIGEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${DH_TOKEN}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/cortezaproject/corteza/manifests/${INSTALL_TAG}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)"
elif [[ -n "${CORTEZA_REQUESTED:-}" ]]; then
  INSTALL_TAG="${CORTEZA_REQUESTED}"
  # Resolve the manifest digest from Docker Hub (same flow as
  # "latest" above).
  DH_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:cortezaproject/corteza:pull' | jq -r '.token // empty')"
  [[ -n "${DH_TOKEN}" ]] || {
    msg_error "Could not obtain a Docker Hub pull token to resolve the Corteza CRM image digest"
    exit 1
  }
  INSTALL_DIGEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${DH_TOKEN}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/cortezaproject/corteza/manifests/${INSTALL_TAG}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)"
fi
[[ "${INSTALL_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Corteza CRM release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
[[ "${INSTALL_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid Corteza CRM image digest for ${INSTALL_TAG}"
  exit 1
}

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: CORTEZA_DB_PASSWORD is the PostgreSQL password embedded
# in DB_DSN; AUTH_JWT_SECRET signs every Corteza session/JWT token.
# Generate a fresh high-entropy value per install (never committed,
# never reused). Rotating either later breaks existing data access
# (database password) or logs out every user (JWT secret), so an
# existing .env is preserved verbatim on reinstall. Upstream's
# examples ship literal sample values ("corteza" for the database
# password, a demo JWT secret); the installer writes the generated
# values under a restrictive umask so the file is never briefly
# world-readable, and keeps it mode 600.
if [[ ! -e "${CORTEZA_DIR}/.env" ]]; then
  CORTEZA_CRM_DB_PASSWORD_VALUE="$(openssl rand -hex 32)"
  AUTH_JWT_SECRET_VALUE="$(openssl rand -hex 32)"
  for _secret in "${CORTEZA_CRM_DB_PASSWORD_VALUE}" "${AUTH_JWT_SECRET_VALUE}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Corteza secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${CORTEZA_DIR}/.env"
# Corteza runtime configuration (upstream .env shape).
# Secrets below are generated per install; keep this file mode 600.
DOMAIN=${LOCAL_IP}
VERSION=${INSTALL_TAG}

# Database connection (PostgreSQL sidecar on the internal network)
DB_DSN=postgres://corteza:${CORTEZA_CRM_DB_PASSWORD_VALUE}@db:5432/corteza?sslmode=disable

# Serve Corteza webapps alongside API
HTTP_WEBAPP_ENABLED=true

# Authentication: secret to use for JWT tokens (signs every session)
AUTH_JWT_SECRET=${AUTH_JWT_SECRET_VALUE}

CORTEZA_IMAGE=cortezaproject/corteza
CORTEZA_VERSION=${INSTALL_TAG}
CORTEZA_DIGEST=${INSTALL_DIGEST}
POSTGRES_IMAGE=${POSTGRES_IMAGE}
POSTGRES_DIGEST=${POSTGRES_DIGEST}
CORTEZA_DB_PASSWORD=${CORTEZA_CRM_DB_PASSWORD_VALUE}
EOF
  )
  chmod 600 "${CORTEZA_DIR}/.env"
fi
chmod 600 "${CORTEZA_DIR}/.env"
msg_ok "Created Corteza CRM Config"

# --- docker-compose.yml: upstream example + documented adaptations --------
cat >"${CORTEZA_DIR}/docker-compose.yml" <<'EOF'
services:
  server:
    image: ${CORTEZA_IMAGE}:${CORTEZA_VERSION}@${CORTEZA_DIGEST}
    networks: [ internal ]
    restart: always
    env_file: [ .env ]
    depends_on: [ db ]
    ports:
      - 9000:80
    # Uses local filesystem paths for data persistence
    volumes: [ "./data/server:/data" ]

  db:
    # PostgreSQL Database
    # See https://hub.docker.com/_/postgres for details
    # Support for postgres 13, 14 and 15 is available in the latest version of Corteza
    image: ${POSTGRES_IMAGE}@${POSTGRES_DIGEST}
    networks: [ internal ]
    restart: always
    volumes: [ "./data/db:/var/lib/postgresql/data" ]
    healthcheck: { test: ["CMD-SHELL", "pg_isready -U corteza"], interval: 10s, timeout: 5s, retries: 5 }
    environment:
      # Warning: these are values that are only used on 1st start
      #          if you want to change it later, you need to do that
      #          manually inside db container
      POSTGRES_USER:     corteza
      POSTGRES_PASSWORD: ${CORTEZA_DB_PASSWORD}
      POSTGRES_DB:       corteza

networks:
  internal: {}
EOF
chmod 0644 "${CORTEZA_DIR}/docker-compose.yml"
msg_ok "Installed Corteza CRM ${INSTALL_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/corteza-crm.service <<'EOF'
[Unit]
Description=Corteza CRM (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/corteza-crm
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Corteza CRM Docker Images"
cd "$CORTEZA_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Corteza CRM Docker Images"

msg_info "Starting Corteza CRM Service"
$STD systemctl enable --now corteza-crm
msg_ok "Started Corteza CRM Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the app
# itself answers on loopback before claiming success. Corteza's
# first-boot provisioning (schema + default settings) runs inside
# this window, so allow several minutes.
msg_info "Waiting for Corteza CRM HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9000/healthcheck >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Corteza CRM did not become ready on port 9000 (check: journalctl -u corteza-crm -n 50)"
  exit 1
fi
msg_ok "Corteza CRM is ready"

motd_ssh
customize
cleanup_lxc
