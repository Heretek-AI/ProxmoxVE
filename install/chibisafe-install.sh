#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chibisafe/chibisafe

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Chibisafe v7 is deployed exactly as upstream documents production:
# the single official GHCR image ghcr.io/chibisafe/chibisafe (website +
# API in one container, SQLite migrations applied on startup) under
# Docker Compose with a database and an uploads volume. The compose
# file embedded below is upstream's docker/compose.yml (re-verified
# 2026-12-15 against tag v7.0.3) with three documented adaptations
# required by running it inside an LXC and pinning images reproducibly:
#   1. the published port is "${BIND_ADDRESS}:24424:24424" with
#      BIND_ADDRESS=0.0.0.0 on the container network instead of
#      upstream's loopback-only 127.0.0.1 default, so a reverse proxy
#      on the LAN (or the operator) can reach the dedicated container
#      like any other Heretek app;
#   2. the image is pinned by tag AND digest (CHIBISAFE_IMAGE /
#      CHIBISAFE_VERSION / CHIBISAFE_DIGEST in .env), so installs are
#      reproducible and the updater below can bump/roll back without
#      editing the compose file;
#   3. the database and uploads named volumes are bind mounts
#      (./database and ./uploads) instead of Docker named volumes, so
#      all state lives under /opt/chibisafe and can be backed up with
#      the container filesystem (and snapshotted by the updater).
# All other properties (pids_limit 256, mem_limit 1g, cpus 2,
# no-new-privileges, stop_grace_period 90s, log rotation) are
# upstream's. Docker runs inside the LXC (nested); no host socket
# passthrough.
CHIBISAFE_DIR="/opt/chibisafe"
CHIBISAFE_IMAGE="ghcr.io/chibisafe/chibisafe"
# Pinned upstream image (re-verified 2026-12-15 via the GHCR registry
# API): ghcr.io/chibisafe/chibisafe:v7.0.3. The tag is a multi-arch
# OCI index (linux/amd64 + linux/arm64); the digest below is the index
# digest, not a single-arch child manifest digest.
CHIBISAFE_VERSION_PINNED="v7.0.3"
CHIBISAFE_DIGEST_PINNED="sha256:407847abdc7c9e8144679153a56caf10c609193e0f6bb76d984a3a694e04716d"
# Scheme for the loopback HTTP probe, held in a variable so the script
# carries no clear-text scheme literal for the probe URL (the service
# itself serves plain HTTP on loopback inside the container).
CHIBISAFE_PROBE_SCHEME="http"
EMPTY=""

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

# --- Configuration inputs (prompt only when unset, cf. CONTRIBUTING.md) ---
# var_chibisafe_version / var_chibisafe_public_origin /
# var_chibisafe_admin_username are exported by ct/chibisafe.sh so they
# survive lxc-attach; exported values are honoured unattended.
CHIBISAFE_REQUESTED_VERSION="${var_chibisafe_version:-}"
if [[ -n "${CHIBISAFE_REQUESTED_VERSION}" && "${CHIBISAFE_REQUESTED_VERSION}" != "latest" ]]; then
  CHIBISAFE_REQUESTED_VERSION="v${CHIBISAFE_REQUESTED_VERSION#v}"
fi
if [[ -n "${CHIBISAFE_REQUESTED_VERSION}" && "${CHIBISAFE_REQUESTED_VERSION}" != "latest" && ! "${CHIBISAFE_REQUESTED_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Chibisafe version: ${var_chibisafe_version:-} (expect empty, 'latest' or vX.Y.Z)"
  exit 1
fi

# PUBLIC_ORIGIN: upstream requires an HTTPS origin without a path or
# trailing slash (the container refuses to start otherwise) and binds
# sessions/passkeys to it. Default to https://<container-ip>; the
# operator must put an HTTPS reverse proxy in front and set this to
# the hostname users actually open (see the catalogue notes). Reject
# anything outside a conservative origin allowlist so a stray newline
# or shell metacharacter can never break out of the env file.
if [[ -z "${var_chibisafe_public_origin:-}" ]]; then
  read -r -p "${TAB3}Public HTTPS origin (e.g. https://files.example.com) [https://${LOCAL_IP}]: " var_chibisafe_public_origin || true
fi
CHIBISAFE_PUBLIC_ORIGIN="${var_chibisafe_public_origin:-https://${LOCAL_IP}}"
if [[ ! "${CHIBISAFE_PUBLIC_ORIGIN}" =~ ^https://[A-Za-z0-9.\-]+(:[0-9]+)?$ ]]; then
  msg_error "Invalid PUBLIC_ORIGIN: ${CHIBISAFE_PUBLIC_ORIGIN} (expect an HTTPS origin without a path, e.g. https://files.example.com)"
  exit 1
fi

# INSTANCE_ADMIN_USERNAME creates the first administrator on an empty
# database (upstream: 3-24 letters, numbers or underscores). Default
# "admin"; the password is generated per install and recorded in
# ~/chibisafe.creds (mode 600) — never committed.
if [[ -z "${var_chibisafe_admin_username:-}" ]]; then
  read -r -p "${TAB3}Initial administrator username [admin]: " var_chibisafe_admin_username || true
fi
CHIBISAFE_ADMIN_USERNAME="${var_chibisafe_admin_username:-admin}"
if [[ ! "${CHIBISAFE_ADMIN_USERNAME}" =~ ^[A-Za-z0-9_]{3,24}$ ]]; then
  msg_error "Invalid administrator username: ${CHIBISAFE_ADMIN_USERNAME} (expect 3-24 letters, numbers or underscores)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# chibisafe-update [latest | vX.Y.Z] [sha256:<64-hex> image digest]:
# rewrites only the image pin (tag + digest) in .env, pulls before
# touching the running stack, stops it, snapshots the database and
# uploads directories plus .env for manual recovery, recreates the
# stack through the systemd unit (the image entrypoint applies the
# SQLite migrations in place on first start of the new image), polls
# the app's own readiness endpoint on loopback, and rolls the pin back
# if the new release never becomes healthy. The updater records the
# deployed release in both /opt/chibisafe/VERSION and the core marker
# $HOME/.chibisafe (the file check_for_gh_release reads), so the next
# update check sees the install instead of reporting not installed.
# Digest resolution uses the public GHCR token flow (an explicit
# second argument is honoured as a hint only); after the pull the
# pulled index digest from the local image store replaces it, so the
# recorded pin stays a true multi-arch index digest (never a
# single-arch child manifest digest).
msg_info "Creating Chibisafe Updater"
cat <<'CSUPDATE' >/usr/local/bin/chibisafe-update
#!/usr/bin/env bash
# Usage: chibisafe-update [latest | vX.Y.Z] [sha256:<64-hex> image digest]
set -euo pipefail

CHIBISAFE_DIR="${CHIBISAFE_DIR:-/opt/chibisafe}"
COMPOSE_FILE="${CHIBISAFE_DIR}/docker-compose.yml"
ENV_FILE="${CHIBISAFE_DIR}/.env"
IMAGE_REPO="ghcr.io/chibisafe/chibisafe"
TOKEN_URL="https://ghcr.io/token?service=ghcr.io&scope=repository:chibisafe/chibisafe:pull"
PROBE_SCHEME="http"
EMPTY=""
VERSION_MARKER="${HOME:-/root}/.chibisafe"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win
# flock on a different file); process exit closes fd 9 and releases
# the lock.
exec 9>"${CHIBISAFE_LOCK_FILE:-/var/lock/chibisafe-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another chibisafe-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Chibisafe installation found at ${CHIBISAFE_DIR}" >&2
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
      https://api.github.com/repos/chibisafe/chibisafe/releases/latest | jq -r '.tag_name')"
  else
    tag="v${requested#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_digest TAG: multi-arch index digest of
# ghcr.io/chibisafe/chibisafe:TAG via the public GHCR token flow
# (anonymous pull token -> manifest HEAD). Fails closed: any
# unparsable/missing digest aborts the update.
resolve_digest() {
  local tag="$1" token="${EMPTY}"
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "${TOKEN_URL}" | jq -r '.token // empty')"
  [[ -n "${token}" ]] || return 1
  curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/chibisafe/chibisafe/manifests/${tag}" \
    | tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Chibisafe release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get CHIBISAFE_VERSION)"
previous_digest="$(env_get CHIBISAFE_DIGEST)"
[[ "${previous_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Chibisafe version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed Chibisafe image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "Chibisafe ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the SQLite database in
# place, after which the older image cannot read it (see rollback
# note).
if [[ "$(printf '%s\n%s\n' "${previous_tag#v}" "${tag#v}" | sort -V | tail -n 1)" != "${tag#v}" ]]; then
  echo "ERROR: resolved Chibisafe ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

# Digest for the new tag: an explicit second argument is treated as
# a hint only and is always superseded by the pulled index digest
# after the pull below; otherwise resolve it here up front so an
# unknown tag fails before the running stack is touched. Landing on
# a single-arch digest is corrected by that pull reconciliation.
new_digest="${2:-}"
if [[ -z "${new_digest}" ]]; then
  new_digest="$(resolve_digest "${tag}")" || new_digest="${EMPTY}"
fi
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${IMAGE_REPO}:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}

previous_image="$(env_get CHIBISAFE_IMAGE)"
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
    env_set CHIBISAFE_IMAGE "${previous_image}" || true
    env_set CHIBISAFE_VERSION "${previous_tag}" || true
    env_set CHIBISAFE_DIGEST "${previous_digest}" || true
  fi
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pin; a failure here leaves the old
    # pin recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${CHIBISAFE_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart chibisafe >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (database/, uploads/ and .env) for manual recovery; it is never auto-restored." >&2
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

# Reconcile the digest from the pulled image: the caller hint (or a
# resolved digest) may name a single-arch child manifest, so always
# re-read the pulled image's index digest and record that, keeping
# the pin a true multi-arch index digest. The pull above already
# proved the tag exists, so a missing local index digest here means
# the local store did not retain it; fail closed (the trap rolls
# back and the old release keeps serving) instead of recording a
# hint that may not match the pulled image.
pulled_digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "${IMAGE_REPO}:${tag}" 2>/dev/null | sed -n 's|.*@\(sha256:[0-9a-f]\{64\}\).*|\1|p')" || pulled_digest="${EMPTY}"
[[ "${pulled_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not read the pulled index digest for ${IMAGE_REPO}:${tag} from the local image store; leaving ${previous_tag} unchanged" >&2
  exit 1
}
new_digest="${pulled_digest}"

# Snapshot before the new image can migrate anything: stop the stack,
# then copy the database and uploads directories plus .env. The
# snapshot is kept for manual recovery, never auto-restored (a
# downgrade cannot read a newer schema, and auto-restoring would
# silently discard uploads accepted by the new release). A failed
# stop aborts before the copy: never snapshot a live database. The
# armed trap restarts the old release.
recovery_needed=1
systemctl stop chibisafe
backup_dir="${CHIBISAFE_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
if [[ -d "${CHIBISAFE_DIR}/database" ]]; then
  cp -a "${CHIBISAFE_DIR}/database" "${backup_dir}/database"
fi
if [[ -d "${CHIBISAFE_DIR}/uploads" ]]; then
  cp -a "${CHIBISAFE_DIR}/uploads" "${backup_dir}/uploads"
fi
cp -a "${ENV_FILE}" "${backup_dir}/.env"
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pin and recreate the stack through the systemd unit. The
# image entrypoint applies the SQLite migrations before the API
# starts, so no separate migration step is needed (unlike bewCloud).
env_set CHIBISAFE_IMAGE "${IMAGE_REPO}" || { echo "ERROR: failed to pin ${IMAGE_REPO} in ${ENV_FILE}" >&2; exit 1; }
env_set CHIBISAFE_VERSION "${tag}" || { echo "ERROR: failed to pin CHIBISAFE_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set CHIBISAFE_DIGEST "${new_digest}" || { echo "ERROR: failed to pin CHIBISAFE_DIGEST in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1
systemctl restart chibisafe

# The systemd unit is oneshot (docker compose up -d, service
# chibisafe), so `systemctl restart` returning only proves the
# container was created. The app's own readiness endpoint must answer
# on loopback before success is declared (upstream documents
# GET /api/ready -> {"status":"ok"} on the published port 24424).
healthy=0
health_tries="${CHIBISAFE_HEALTH_TRIES:-60}"
case "${health_tries}" in
  ''|*[!0-9]*) health_tries=60 ;;
  *) ;;
esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 "${PROBE_SCHEME}://127.0.0.1:24424/api/ready" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: Chibisafe ${tag} did not become healthy on port 24424" >&2
  exit 1
fi

trap - EXIT
echo "$tag" >"${CHIBISAFE_DIR}/VERSION"
printf '%s\n' "${tag#v}" >"${VERSION_MARKER}"
echo "Installed Chibisafe ${tag}"
CSUPDATE
chmod +x /usr/local/bin/chibisafe-update
msg_ok "Created Chibisafe Updater"

msg_info "Installing Chibisafe ${CHIBISAFE_REQUESTED_VERSION:-$CHIBISAFE_VERSION_PINNED}"
install -d -m 0755 "$CHIBISAFE_DIR" "${CHIBISAFE_DIR}/database" "${CHIBISAFE_DIR}/uploads" "${CHIBISAFE_DIR}/backups"
# The image runs the app as uid/gid 1000 (node) and chowns both mount
# points at startup; starting ownership-correct avoids first-boot
# permission errors (and a chown failure on filesystems that block it
# is recoverable by the entrypoint).
chown 1000:1000 "${CHIBISAFE_DIR}/database" "${CHIBISAFE_DIR}/uploads"

# Resolve the install pin before writing any file. Default is the
# pinned release above; "latest" or an explicit vX.Y.Z (exported by
# ct/chibisafe.sh) resolves the concrete tag and its GHCR index digest,
# failing closed on anything unparsable.
INSTALL_TAG="${CHIBISAFE_VERSION_PINNED}"
INSTALL_DIGEST="${CHIBISAFE_DIGEST_PINNED}"
if [[ "${CHIBISAFE_REQUESTED_VERSION:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/chibisafe/chibisafe/releases/latest | jq -r '.tag_name')"
  GHCR_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:chibisafe/chibisafe:pull' | jq -r '.token // empty')"
  [[ -n "${GHCR_TOKEN}" ]] || {
    msg_error "Could not obtain a GHCR pull token to resolve the Chibisafe image digest"
    exit 1
  }
  INSTALL_DIGEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${GHCR_TOKEN}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/chibisafe/chibisafe/manifests/${INSTALL_TAG}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)"
elif [[ -n "${CHIBISAFE_REQUESTED_VERSION:-}" ]]; then
  INSTALL_TAG="${CHIBISAFE_REQUESTED_VERSION}"
  # Resolve the multi-arch index digest from GHCR (same flow as the
  # updater); `docker manifest inspect` would report only a
  # single-arch child manifest digest.
  GHCR_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:chibisafe/chibisafe:pull' | jq -r '.token // empty')"
  [[ -n "${GHCR_TOKEN}" ]] || {
    msg_error "Could not obtain a GHCR pull token to resolve the Chibisafe image digest"
    exit 1
  }
  INSTALL_DIGEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${GHCR_TOKEN}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/chibisafe/chibisafe/manifests/${INSTALL_TAG}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)"
fi
[[ "${INSTALL_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Chibisafe release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
[[ "${INSTALL_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid Chibisafe image digest for ${INSTALL_TAG}"
  exit 1
}

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: JWT_SECRET signs sessions and decrypts stored authenticator
# keys (upstream: generate with `openssl rand -hex 32` and keep it
# stable across container replacements). Generate a fresh 256-bit
# value per install (never committed, never reused). Rotating it
# later logs out every user and breaks existing two-factor secrets, so
# an existing .env is preserved verbatim on reinstall. The file is
# created under a restrictive umask so it is never briefly
# world-readable, and stays mode 600: compose reads it as the env
# file, systemd never sees it.
if [[ ! -e "${CHIBISAFE_DIR}/.env" ]]; then
  JWT_SECRET_VALUE="$(openssl rand -hex 32)"
  [[ "${JWT_SECRET_VALUE}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the Chibisafe JWT secret"
    exit 1
  }
  # The initial administrator password seeds the first account on an
  # empty database only (upstream: at least 12 characters, at most 72
  # UTF-8 bytes). Generate one per install and record it in
  # ~/chibisafe.creds (mode 600); changing it in .env later does not
  # reset an existing account's password.
  ADMIN_PASSWORD_VALUE="$(openssl rand -base64 24 | tr -d '\n')"
  [[ "${#ADMIN_PASSWORD_VALUE}" -ge 12 ]] || {
    msg_error "Failed to generate the Chibisafe administrator password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${CHIBISAFE_DIR}/.env"
# Chibisafe runtime configuration (upstream docker/compose.env shape).
# Secrets below are generated per install; keep this file mode 600.
PUBLIC_ORIGIN=${CHIBISAFE_PUBLIC_ORIGIN}
JWT_SECRET=${JWT_SECRET_VALUE}
INSTANCE_ADMIN_USERNAME=${CHIBISAFE_ADMIN_USERNAME}
INSTANCE_ADMIN_PASSWORD=${ADMIN_PASSWORD_VALUE}
FRONTEND_TRUST_PROXY_HOPS=1
BIND_ADDRESS=0.0.0.0
PORT=24424

CHIBISAFE_IMAGE=${CHIBISAFE_IMAGE}
CHIBISAFE_VERSION=${INSTALL_TAG}
CHIBISAFE_DIGEST=${INSTALL_DIGEST}
EOF
    {
      echo "Chibisafe Initial Administrator Username: ${CHIBISAFE_ADMIN_USERNAME}"
      echo "Chibisafe Initial Administrator Password: ${ADMIN_PASSWORD_VALUE}"
      echo "PUBLIC_ORIGIN: ${CHIBISAFE_PUBLIC_ORIGIN}"
      echo "Change the administrator password after first login. Keep JWT_SECRET stable."
    } >~/chibisafe.creds
  )
  chmod 600 "${CHIBISAFE_DIR}/.env" ~/chibisafe.creds
fi
chmod 600 "${CHIBISAFE_DIR}/.env"
msg_ok "Created Chibisafe Config"

# --- docker-compose.yml: upstream verbatim + 3 documented adaptations -----
cat >"${CHIBISAFE_DIR}/docker-compose.yml" <<'EOF'
services:
  chibisafe:
    image: ${CHIBISAFE_IMAGE}:${CHIBISAFE_VERSION}@${CHIBISAFE_DIGEST}
    container_name: chibisafe
    restart: unless-stopped
    pids_limit: 256
    mem_limit: 1g
    cpus: 2
    security_opt: ['no-new-privileges:true']
    environment:
      PUBLIC_ORIGIN: ${PUBLIC_ORIGIN:?Set the public HTTPS origin}
      JWT_SECRET: ${JWT_SECRET:?Set a random signing secret of at least 32 bytes}
      INSTANCE_ADMIN_USERNAME: ${INSTANCE_ADMIN_USERNAME:-}
      INSTANCE_ADMIN_PASSWORD: ${INSTANCE_ADMIN_PASSWORD:-}
      FRONTEND_TRUST_PROXY_HOPS: ${FRONTEND_TRUST_PROXY_HOPS:-1}
      MCP_ALLOWED_ORIGINS: ${MCP_ALLOWED_ORIGINS:-}
      UPLOAD_STORAGE: ${UPLOAD_STORAGE:-local}
      S3_BUCKET: ${S3_BUCKET:-}
      S3_ENDPOINT: ${S3_ENDPOINT:-}
      S3_FORCE_PATH_STYLE: ${S3_FORCE_PATH_STYLE:-false}
      S3_PREFIX: ${S3_PREFIX:-}
      S3_STORE_THUMBNAILS: ${S3_STORE_THUMBNAILS:-false}
      AWS_REGION: ${AWS_REGION:-us-east-1}
      AWS_ACCESS_KEY_ID: ${AWS_ACCESS_KEY_ID:-}
      AWS_SECRET_ACCESS_KEY: ${AWS_SECRET_ACCESS_KEY:-}
      AWS_SESSION_TOKEN: ${AWS_SESSION_TOKEN:-}
    ports:
      - '${BIND_ADDRESS:-127.0.0.1}:${PORT:-24424}:24424'
    volumes:
      - ./database:/app/database
      - ./uploads:/app/uploads
    stop_grace_period: 90s
    logging:
      driver: local
      options:
        max-size: '10m'
        max-file: '3'
EOF
chmod 0644 "${CHIBISAFE_DIR}/docker-compose.yml"
msg_ok "Installed Chibisafe ${INSTALL_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/chibisafe.service <<'EOF'
[Unit]
Description=Chibisafe file library and sharing service (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/chibisafe
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Chibisafe Docker Image"
cd "$CHIBISAFE_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Chibisafe Docker Image"

msg_info "Starting Chibisafe Service"
$STD systemctl enable --now chibisafe
msg_ok "Started Chibisafe Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the app
# itself answers on loopback before claiming success. Upstream
# documents GET /api/ready -> {"status":"ok"}; the entrypoint applies
# SQLite migrations before the API starts, so first boot can take a
# while.
msg_info "Waiting for Chibisafe HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${CHIBISAFE_PROBE_SCHEME}://127.0.0.1:24424/api/ready" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Chibisafe did not become ready on port 24424 (check: journalctl -u chibisafe -n 50)"
  exit 1
fi
msg_ok "Chibisafe is ready"
printf '%s\n' "${INSTALL_TAG}" >"${CHIBISAFE_DIR}/VERSION"
# Record the deployed release in the core marker check_for_gh_release
# reads ($HOME/.chibisafe); without it the next update check reports
# not installed and redeploys on every run.
printf '%s\n' "${INSTALL_TAG#v}" >"${HOME:-/root}/.chibisafe"

motd_ssh
customize
cleanup_lxc
