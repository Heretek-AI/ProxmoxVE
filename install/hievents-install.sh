#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/HiEventsDev/Hi.Events

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Hi.Events (Laravel + React SSR) is deployed exactly as upstream
# documents its all-in-one Docker install (re-verified 2026-12-15
# against tag v2.2.0, docker/all-in-one/docker-compose.yml and
# docker/all-in-one/README.md): one all-in-one application image
# (frontend + backend behind nginx/supervisor, published on 8123:80,
# database migrations run by the image entrypoint on every start)
# backed by PostgreSQL 17 and Redis 7 sidecar services. There is no
# MySQL in the current upstream stack.
#
# The compose file embedded below is upstream's verbatim except four
# documented adaptations required by running it inside an LXC and
# pinning images reproducibly:
#   1. the application image is upstream's published production image
#      (docker.io/daveearley/hi.events-all-in-one, which upstream's
#      all-in-one README recommends for production over building from
#      source) instead of a local `build:` of Dockerfile.all-in-one;
#   2. every image is pinned by tag + digest via .env interpolation
#      (HIEVENTS_IMAGE/HIEVENTS_VERSION/HIEVENTS_DIGEST and the
#      PostgreSQL/Redis POSTGRES_IMAGE/POSTGRES_DIGEST and
#      REDIS_IMAGE/REDIS_DIGEST), so installs are reproducible and the
#      updater below can bump/roll back without editing the compose
#      file;
#   3. the public URLs upstream samples at http://localhost:8123
#      (VITE_FRONTEND_URL, VITE_API_URL_CLIENT, APP_FRONTEND_URL,
#      APP_CDN_URL) are seeded with this container's LAN address so
#      the dedicated container is reachable out of the box; edit them
#      in .env when the app is reached under a different name;
#   4. only the upload directories are bind-mounted, from
#      /opt/hievents/storage/app (seeded with public/ and private/),
#      so uploaded event media survives container recreations, which
#      the upstream compose file — having no storage volume — would
#      lose. The rest of Laravel's storage (framework cache/sessions/
#      views, logs) deliberately stays in the image layer: the image
#      ships it owned by its www-data user and its entrypoint runs
#      unprivileged, so bind-mounting the whole tree from the host
#      (root-owned in the LXC) leaves the cache unwritable and the
#      API returns 500s.
# All other properties (postgres/redis healthchecks gating startup,
# pgdata/redisdata volumes, the full environment passthrough) are
# upstream's. Docker runs inside the LXC (nested); no host socket
# passthrough.
HIEVENTS_DIR="/opt/hievents"

# Pinned upstream images (re-verified 2026-12-15 via `skopeo inspect`
# and Docker Hub):
#   docker.io/daveearley/hi.events-all-in-one:v2.2.0
#   docker.io/library/postgres:17-alpine
#   docker.io/library/redis:7-alpine
# Each publishes linux/amd64 and linux/arm64 builds. The PostgreSQL
# and Redis tags are the floating tags upstream's compose file uses;
# the digests below freeze the exact images they resolved to.
HIEVENTS_IMAGE="docker.io/daveearley/hi.events-all-in-one"
HIEVENTS_VERSION="v2.2.0"
HIEVENTS_DIGEST="sha256:435728539250541d69f4161804056aeb52e5b9d99ecd44960f7a1a2fb44e3b74"
POSTGRES_IMAGE="postgres:17-alpine"
POSTGRES_DIGEST="sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67"
REDIS_IMAGE="redis:7-alpine"
REDIS_DIGEST="sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe"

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

# --- Container LAN address (seeds the public URLs in .env) -------------------
HIEVENTS_IP="${LOCAL_IP:-}"
if [[ -z "${HIEVENTS_IP}" ]]; then
  HIEVENTS_IP="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
fi
if [[ -z "${HIEVENTS_IP}" ]]; then
  msg_error "Could not determine this container's IP address; set LOCAL_IP and re-create."
  exit 1
fi

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_hievents_version is exported by ct/hievents.sh so it survives
# lxc-attach; exported values are honoured unattended.
HIEVENTS_REQUESTED="${var_hievents_version:-}"
if [[ -n "${HIEVENTS_REQUESTED}" && "${HIEVENTS_REQUESTED}" != "latest" ]]; then
  HIEVENTS_REQUESTED="v${HIEVENTS_REQUESTED#v}"
fi
if [[ -n "${HIEVENTS_REQUESTED}" && "${HIEVENTS_REQUESTED}" != "latest" && ! "${HIEVENTS_REQUESTED}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Hi.Events version: ${var_hievents_version:-} (expect empty, 'latest' or vX.Y.Z)"
  exit 1
fi

# resolve_hievents_digest TAG: multi-arch index digest of
# docker.io/daveearley/hi.events-all-in-one:TAG via the public Docker
# Hub anonymous-token flow (token -> manifest HEAD). Fails closed: any
# unparseable/missing digest returns non-zero. Used for "latest" and
# explicit-tag installs, which cannot use the recorded pin digest.
resolve_hievents_digest() {
  local tag="$1" token="" digest=""
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:daveearley/hi.events-all-in-one:pull' | jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/daveearley/hi.events-all-in-one/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

# --- Updater ----------------------------------------------------------------
# hievents-update [latest | vX.Y.Z]: rewrites only the application image
# pin (tag + digest) in .env, pulls before touching the running stack,
# snapshots the PostgreSQL volume (plus .env) for manual recovery,
# recreates the stack through the systemd unit (the all-in-one image
# runs `php artisan migrate --force` in its entrypoint on every start),
# and polls the app on loopback. Because that startup migration makes
# a post-start failure one-way (the older release cannot be assumed to
# read a migrated database), a failure after the new image has started
# leaves the new pin live with recovery instructions instead of silently
# downgrading; failures before the recreate roll the pin back and
# restart the old release. The standalone hievents-update accepts the
# resolved digest as its optional second argument (the in-container
# update path passes it).
msg_info "Creating Hi.Events Updater"
cat <<'HUPDATE' >/usr/local/bin/hievents-update
#!/usr/bin/env bash
# Usage: hievents-update [latest | vX.Y.Z] [sha256:<64-hex> image digest]
set -euo pipefail

HIEVENTS_DIR="${HIEVENTS_DIR:-/opt/hievents}"
COMPOSE_FILE="${HIEVENTS_DIR}/docker-compose.yml"
ENV_FILE="${HIEVENTS_DIR}/.env"
IMAGE_REPO="docker.io/daveearley/hi.events-all-in-one"
HUB_REPO="daveearley/hi.events-all-in-one"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${HIEVENTS_LOCK_FILE:-/var/lock/hievents-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another hievents-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Hi.Events installation found at ${HIEVENTS_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p hievents --project-directory "${HIEVENTS_DIR}" -f "${COMPOSE_FILE}" "$@"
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
      "https://api.github.com/repos/HiEventsDev/Hi.Events/releases/latest" | jq -r '.tag_name // empty')"
  else
    tag="v${requested#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_digest TAG: multi-arch index digest of the Hi.Events image via
# the public Docker Hub anonymous-token flow. Fails closed.
resolve_digest() {
  local tag="$1" token="" digest=""
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${HUB_REPO}:pull" | jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/${HUB_REPO}/manifests/${tag}" \
    | tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1)" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s' "${digest}"
}

wait_for_http() {
  local tries="${HIEVENTS_HEALTH_TRIES:-60}"
  case "${tries}" in ''|*[!0-9]*) tries=60 ;; esac
  for _ in $(seq 1 "${tries}"); do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:8123/ 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Hi.Events release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get HIEVENTS_VERSION)"
previous_digest="$(env_get HIEVENTS_DIGEST)"
[[ "${previous_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Hi.Events version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed Hi.Events image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

if [[ "${tag}" == "${previous_tag}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet hievents 2>/dev/null; then
    if ! wait_for_http; then
      echo "Hi.Events ${tag} is installed but the web interface is not answering; restarting once"
      systemctl restart hievents || {
        echo "ERROR: restarting the hievents service failed; see journalctl -u hievents" >&2
        exit 1
      }
      wait_for_http || {
        echo "ERROR: Hi.Events ${tag} did not become ready after restart; see journalctl -u hievents" >&2
        exit 1
      }
    fi
    echo "Hi.Events ${tag} is already installed and ready"
  else
    echo "Hi.Events ${tag} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Refuse downgrades: the new release migrates the PostgreSQL volume in
# place on startup, after which the older image cannot read it (see
# the post-start failure note below).
if [[ "$(printf '%s\n%s\n' "${previous_tag#v}" "${tag#v}" | sort -V | tail -n 1)" != "${tag#v}" ]]; then
  echo "ERROR: resolved Hi.Events ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

# Digest for the new tag: an explicit second argument wins (the
# in-container /usr/bin/update path resolves it from Docker Hub);
# otherwise resolve it here. Landing on a single-arch digest is
# corrected after the pull below by re-reading the pulled index digest.
new_digest="${2:-}"
if [[ -z "${new_digest}" ]]; then
  new_digest="$(resolve_digest "${tag}")" || new_digest=""
fi
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${IMAGE_REPO}:${tag}; leaving ${previous_tag} unchanged" >&2
  exit 1
}

previous_image="$(env_get HIEVENTS_IMAGE)"
[[ -n "${previous_image}" ]] || previous_image="${IMAGE_REPO}"

backup_dir=""
# phase=pre until the new image is started by the systemd unit. A
# pre failure (pull/snapshot/pin write) rolls the pin back and
# restarts the old release; a post failure leaves the new pin live
# because the all-in-one entrypoint has already run migrations
# against the database, so a silent downgrade could corrupt reads.
phase="pre"
recovery_needed=0

rollback_pre() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image pin to ${previous_tag}" >&2
  env_set HIEVENTS_IMAGE "${previous_image}" || true
  env_set HIEVENTS_VERSION "${previous_tag}" || true
  env_set HIEVENTS_DIGEST "${previous_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    compose up -d >/dev/null 2>&1 || true
    systemctl restart hievents >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (PostgreSQL dump and .env) for manual recovery; it is never auto-restored." >&2
  fi
}

post_failure() {
  local why="$1"
  echo "ERROR: ${why}" >&2
  echo "The new Hi.Events ${tag} pin is left live in ${ENV_FILE}: the all-in-one image migrates the database on startup, so the older release cannot be assumed to read it. Restore the pre-update snapshot at ${backup_dir:-<none taken>} (stop hievents, restore the dump into the PostgreSQL volume, set the HIEVENTS_VERSION/HIEVENTS_DIGEST pin back by hand) before downgrading. The snapshot is never auto-restored." >&2
}

# Trap armed only after the previous pin has been read and the new
# digest validated, so the lock and validation exits above
# intentionally have no trap: nothing has been touched yet there.
rc=0
trap 'rc=$?; if [[ $rc -ne 0 ]]; then if [[ "${phase}" == "pre" ]]; then rollback_pre "update failed (exit ${rc})"; else post_failure "update failed (exit ${rc})"; fi; fi' EXIT

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "${IMAGE_REPO}:${tag}"

# Reconcile the digest: a single-arch child manifest digest is not the
# multi-arch index digest pinned at install time. Re-read the pulled
# image's index digest and record that. A failure here keeps the
# resolved digest rather than aborting an otherwise pulled, valid image.
pulled_digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "${IMAGE_REPO}:${tag}" 2>/dev/null | sed -n 's|.*@\(sha256:[0-9a-f]\{64\}\).*|\1|p')" || pulled_digest=""
if [[ "${pulled_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  new_digest="${pulled_digest}"
fi

# Snapshot before the new image can migrate anything: stop the stack,
# then dump the PostgreSQL volume (pg_dumpall inside the postgres
# container) and copy .env (image pins + generated secrets). A failed
# stop aborts before the copy: never snapshot a live database. The
# armed trap restarts the old release. The snapshot is kept for manual
# recovery, never auto-restored (auto-restoring would silently discard
# writes accepted by the new release).
recovery_needed=1
systemctl stop hievents
backup_dir="${HIEVENTS_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
compose up -d postgres
pg_ready=0
for _ in $(seq 1 30); do
  if compose exec -T postgres pg_isready -U postgres -d hi-events >/dev/null 2>&1; then
    pg_ready=1
    break
  fi
  sleep 2
done
[[ "${pg_ready}" == "1" ]] || {
  echo "ERROR: PostgreSQL did not become ready for the pre-update snapshot" >&2
  exit 1
}
compose exec -T postgres pg_dumpall -U postgres --clean --if-exists >"${backup_dir}/hievents-db.sql"
compose down >/dev/null 2>&1 || true
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pin (application image only; PostgreSQL/Redis pins
# untouched) and recreate the stack through the systemd unit. From
# here the entrypoint migration may run, so failures are phase=post.
env_set HIEVENTS_IMAGE "${IMAGE_REPO}" || { echo "ERROR: failed to pin ${IMAGE_REPO} in ${ENV_FILE}" >&2; exit 1; }
env_set HIEVENTS_VERSION "${tag}" || { echo "ERROR: failed to pin HIEVENTS_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
env_set HIEVENTS_DIGEST "${new_digest}" || { echo "ERROR: failed to pin HIEVENTS_DIGEST in ${ENV_FILE}" >&2; exit 1; }
phase="post"
systemctl restart hievents

# The systemd unit is oneshot (docker compose up -d, service hievents),
# so `systemctl restart` returning only proves the containers were
# created. The app's own HTTP server must answer on loopback before
# success is declared (the app publishes 8123:80 inside the LXC).
wait_for_http || {
  echo "ERROR: Hi.Events ${tag} did not become healthy on port 8123" >&2
  exit 1
}

trap - EXIT
echo "Installed Hi.Events ${tag}"
HUPDATE
chmod +x /usr/local/bin/hievents-update
msg_ok "Created Hi.Events Updater"

msg_info "Installing Hi.Events ${HIEVENTS_VERSION}"

# Upload directories bind-mounted below so media survives container
# recreations. Ownership is set to the image's www-data uid/gid after
# the image pull further down (the entrypoint runs unprivileged and
# cannot chown host-owned directories itself).
install -d -m 0775 \
  "${HIEVENTS_DIR}" \
  "${HIEVENTS_DIR}/storage/app/public" \
  "${HIEVENTS_DIR}/storage/app/private" \
  "${HIEVENTS_DIR}/backups"

# Resolve the install pin before writing any file. Default is the
# pinned release above; "latest" or an explicit vX.Y.Z (exported by
# ct/hievents.sh) resolves the concrete tag and its Docker Hub index
# digest, failing closed on anything unparseable.
INSTALL_TAG="${HIEVENTS_VERSION}"
INSTALL_DIGEST="${HIEVENTS_DIGEST}"
if [[ "${HIEVENTS_REQUESTED:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/HiEventsDev/Hi.Events/releases/latest | jq -r '.tag_name // empty')"
elif [[ -n "${HIEVENTS_REQUESTED:-}" ]]; then
  INSTALL_TAG="${HIEVENTS_REQUESTED}"
fi
if [[ "${HIEVENTS_REQUESTED:-}" == "latest" || -n "${HIEVENTS_REQUESTED:-}" ]]; then
  INSTALL_DIGEST="$(resolve_hievents_digest "${INSTALL_TAG}")" || {
    msg_error "Could not resolve the Docker Hub digest for Hi.Events ${INSTALL_TAG}; refusing to install unpinned"
    exit 1
  }
fi
[[ "${INSTALL_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Hi.Events release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}
[[ "${INSTALL_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid Hi.Events image digest for ${INSTALL_TAG}"
  exit 1
}

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: APP_KEY encrypts application data at rest, JWT_SECRET signs
# API/session tokens, POSTGRES_PASSWORD guards the database, and
# APP_SSR_SHARED_SECRET authenticates the SSR boundary inside the
# all-in-one container. Generate fresh high-entropy values per install
# (never committed, never reused from upstream's .env.example sample,
# which ships empty/sample values). Rotating APP_KEY/JWT_SECRET later
# invalidates sessions/encrypted data, and rotating POSTGRES_PASSWORD
# after the volume is initialized breaks database auth unless the
# volume password is changed to match — so an existing .env keeps its
# secrets verbatim on reinstall and only the image pin lines move.
# Stripe and mail credentials are left empty/log by default: set real
# values in this file (mode 600) and restart hievents to enable paid
# ticketing or outgoing mail. DATABASE_URL is deliberately not written
# here; the compose file derives it from POSTGRES_* at startup.
if [[ ! -e "${HIEVENTS_DIR}/.env" ]]; then
  APP_KEY_VALUE="base64:$(openssl rand -base64 32)"
  JWT_SECRET_VALUE="$(openssl rand -base64 32)"
  POSTGRES_PASSWORD_VALUE="$(openssl rand -hex 32)"
  SSR_SECRET_VALUE="$(openssl rand -hex 32)"
  [[ "${APP_KEY_VALUE}" =~ ^base64:[A-Za-z0-9+/]{43}=$ ]] || {
    msg_error "Failed to generate the Hi.Events APP_KEY"
    exit 1
  }
  [[ "${JWT_SECRET_VALUE}" =~ ^[A-Za-z0-9+/]{43}=$ ]] || {
    msg_error "Failed to generate the Hi.Events JWT_SECRET"
    exit 1
  }
  [[ "${POSTGRES_PASSWORD_VALUE}" =~ ^[0-9a-f]{64}$ && "${SSR_SECRET_VALUE}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate a Hi.Events secret"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${HIEVENTS_DIR}/.env"
# Hi.Events runtime configuration (upstream docker/all-in-one
# .env.example shape). Secrets below are generated per install; keep
# this file mode 600 and back it up with your database backups.
APP_KEY=${APP_KEY_VALUE}
JWT_SECRET=${JWT_SECRET_VALUE}
APP_SSR_SHARED_SECRET=${SSR_SECRET_VALUE}

# Frontend variables (always prefixed with VITE_). Seeded with this
# container's LAN address; change them (and APP_FRONTEND_URL /
# APP_CDN_URL) to the scheme+host+port you actually reach Hi.Events
# at, then restart hievents.
VITE_FRONTEND_URL=http://${HIEVENTS_IP}:8123
VITE_API_URL_CLIENT=http://${HIEVENTS_IP}:8123/api
VITE_API_URL_SERVER=http://localhost:80/api
VITE_STRIPE_PUBLISHABLE_KEY=
VITE_APP_NAME=Hi.Events

# Backend variables
LOG_CHANNEL=stderr
QUEUE_CONNECTION=redis

# Application settings
APP_CDN_URL=http://${HIEVENTS_IP}:8123/storage
APP_FRONTEND_URL=http://${HIEVENTS_IP}:8123
APP_DISABLE_REGISTRATION=false
APP_SAAS_MODE_ENABLED=false
APP_LICENCE_KEY=
APP_TRUSTED_PROXIES=*
APP_SAAS_STRIPE_APPLICATION_FEE_PERCENT=0
APP_SAAS_STRIPE_APPLICATION_FEE_FIXED=0
APP_EMAIL_LOGO_URL=
APP_EMAIL_LOGO_LINK_URL=

# Email settings. The log mailer only writes mail to the container
# log; set real SMTP values (and restart) before production use.
MAIL_MAILER=log
MAIL_DRIVER=log
MAIL_HOST=mail.local
MAIL_PORT=1025
MAIL_USERNAME=
MAIL_PASSWORD=
MAIL_ENCRYPTION=
MAIL_AUTO_TLS=true
MAIL_VERIFY_PEER=true
MAIL_FROM_ADDRESS=organizer@example.com
MAIL_FROM_NAME="Hi Events"

# File storage settings
FILESYSTEM_PUBLIC_DISK=public
FILESYSTEM_PRIVATE_DISK=local

# Database settings (the compose file derives DATABASE_URL from these)
POSTGRES_DB=hi-events
POSTGRES_USER=postgres
POSTGRES_PASSWORD=${POSTGRES_PASSWORD_VALUE}

# Stripe settings. Empty until you set real keys: free events work
# without them, paid ticketing needs your own Stripe account keys.
STRIPE_PUBLIC_KEY=
STRIPE_SECRET_KEY=
STRIPE_WEBHOOK_SECRET=

# Google Places address autocomplete. Geo features stay disabled
# until an API key is set.
GEO_PROVIDER=google
GOOGLE_MAPS_API_KEY=

HIEVENTS_IMAGE=docker.io/daveearley/hi.events-all-in-one
HIEVENTS_VERSION=${INSTALL_TAG}
HIEVENTS_DIGEST=${INSTALL_DIGEST}
POSTGRES_IMAGE=${POSTGRES_IMAGE}
POSTGRES_DIGEST=${POSTGRES_DIGEST}
REDIS_IMAGE=${REDIS_IMAGE}
REDIS_DIGEST=${REDIS_DIGEST}
EOF
  )
  chmod 600 "${HIEVENTS_DIR}/.env"
else
  # Preserve every secret verbatim; move only the application pin.
  _pin_tmp="$(mktemp "${HIEVENTS_DIR}/.env.tmp.XXXXXX")"
  sed -E "s|^HIEVENTS_VERSION=.*|HIEVENTS_VERSION=${INSTALL_TAG}|; s|^HIEVENTS_DIGEST=.*|HIEVENTS_DIGEST=${INSTALL_DIGEST}|" \
    "${HIEVENTS_DIR}/.env" >"${_pin_tmp}" && mv -f "${_pin_tmp}" "${HIEVENTS_DIR}/.env"
  chmod 600 "${HIEVENTS_DIR}/.env"
fi
msg_ok "Created Hi.Events Config"

# --- docker-compose.yml: upstream verbatim + 4 documented adaptations -------
cat >"${HIEVENTS_DIR}/docker-compose.yml" <<'EOF'
services:
  all-in-one:
    image: ${HIEVENTS_IMAGE}:${HIEVENTS_VERSION}@${HIEVENTS_DIGEST}
    restart: unless-stopped
    ports:
      - "8123:80"
    volumes:
      - /opt/hievents/storage/app:/app/backend/storage/app
    environment:
      - VITE_FRONTEND_URL=${VITE_FRONTEND_URL}
      - VITE_API_URL_CLIENT=${VITE_API_URL_CLIENT}
      - VITE_API_URL_SERVER=${VITE_API_URL_SERVER}
      - VITE_STRIPE_PUBLISHABLE_KEY=${VITE_STRIPE_PUBLISHABLE_KEY}
      - VITE_APP_NAME=${VITE_APP_NAME}
      - VITE_COOKIE_CONSENT_ENABLED=${VITE_COOKIE_CONSENT_ENABLED:-}
      - VITE_TURNSTILE_SITE_KEY=${VITE_TURNSTILE_SITE_KEY:-}
      - VITE_COOKIE_CONSENT_DOMAIN=${VITE_COOKIE_CONSENT_DOMAIN:-}
      - VITE_COOKIE_CONSENT_TEXT=${VITE_COOKIE_CONSENT_TEXT:-}
      - LOG_CHANNEL=${LOG_CHANNEL}
      - QUEUE_CONNECTION=${QUEUE_CONNECTION}
      - APP_KEY=${APP_KEY}
      - APP_CDN_URL=${APP_CDN_URL}
      - APP_FRONTEND_URL=${APP_FRONTEND_URL}
      - JWT_SECRET=${JWT_SECRET}
      - APP_DISABLE_REGISTRATION=${APP_DISABLE_REGISTRATION}
      - APP_SAAS_MODE_ENABLED=${APP_SAAS_MODE_ENABLED}
      - APP_LICENCE_KEY=${APP_LICENCE_KEY:-}
      - APP_TRUSTED_PROXIES=${APP_TRUSTED_PROXIES:-*}
      - APP_SSR_SHARED_SECRET=${APP_SSR_SHARED_SECRET:-}
      - APP_API_RATE_LIMIT_PER_MINUTE=${APP_API_RATE_LIMIT_PER_MINUTE:-180}
      - APP_PUBLIC_ORDER_RATE_LIMIT_PER_MINUTE=${APP_PUBLIC_ORDER_RATE_LIMIT_PER_MINUTE:-60}
      - APP_PUBLIC_ORDER_RESERVED_QUANTITY_PER_IP=${APP_PUBLIC_ORDER_RESERVED_QUANTITY_PER_IP:-}
      - APP_PUBLIC_PROMO_CODE_RATE_LIMIT_PER_MINUTE=${APP_PUBLIC_PROMO_CODE_RATE_LIMIT_PER_MINUTE:-10}
      - APP_REGISTER_RATE_LIMIT_PER_HOUR=${APP_REGISTER_RATE_LIMIT_PER_HOUR:-10}
      - APP_PUBLIC_PAYMENT_INTENT_RATE_LIMIT_PER_HOUR=${APP_PUBLIC_PAYMENT_INTENT_RATE_LIMIT_PER_HOUR:-120}
      - TURNSTILE_SECRET_KEY=${TURNSTILE_SECRET_KEY:-}
      - SSO_GOOGLE_CLIENT_ID=${SSO_GOOGLE_CLIENT_ID:-}
      - SSO_GOOGLE_CLIENT_SECRET=${SSO_GOOGLE_CLIENT_SECRET:-}
      - SSO_MICROSOFT_CLIENT_ID=${SSO_MICROSOFT_CLIENT_ID:-}
      - SSO_MICROSOFT_CLIENT_SECRET=${SSO_MICROSOFT_CLIENT_SECRET:-}
      - SSO_OIDC_ISSUER=${SSO_OIDC_ISSUER:-}
      - SSO_OIDC_CLIENT_ID=${SSO_OIDC_CLIENT_ID:-}
      - SSO_OIDC_CLIENT_SECRET=${SSO_OIDC_CLIENT_SECRET:-}
      - SSO_OIDC_NAME=${SSO_OIDC_NAME:-}
      - SSO_OIDC_LOGO_URL=${SSO_OIDC_LOGO_URL:-}
      - SSO_OIDC_TRUST_EMAIL=${SSO_OIDC_TRUST_EMAIL:-false}
      - SSO_PASSWORD_LOGIN_DISABLED=${SSO_PASSWORD_LOGIN_DISABLED:-false}
      - SSO_ALLOW_PRIVATE_ISSUERS=${SSO_ALLOW_PRIVATE_ISSUERS:-false}
      - APP_SEAT_MAP_MAX_SEATS=${APP_SEAT_MAP_MAX_SEATS:-3000}
      - CORS_ALLOWED_ORIGINS=${CORS_ALLOWED_ORIGINS:-}
      - APP_SAAS_STRIPE_APPLICATION_FEE_PERCENT=${APP_SAAS_STRIPE_APPLICATION_FEE_PERCENT}
      - APP_SAAS_STRIPE_APPLICATION_FEE_FIXED=${APP_SAAS_STRIPE_APPLICATION_FEE_FIXED}
      - APP_EMAIL_LOGO_URL=${APP_EMAIL_LOGO_URL}
      - APP_EMAIL_LOGO_LINK_URL=${APP_EMAIL_LOGO_LINK_URL}
      - MAIL_MAILER=${MAIL_MAILER}
      - MAIL_DRIVER=${MAIL_DRIVER}
      - MAIL_HOST=${MAIL_HOST}
      - MAIL_PORT=${MAIL_PORT}
      - MAIL_USERNAME=${MAIL_USERNAME}
      - MAIL_PASSWORD=${MAIL_PASSWORD}
      - MAIL_ENCRYPTION=${MAIL_ENCRYPTION}
      - MAIL_AUTO_TLS=${MAIL_AUTO_TLS}
      - MAIL_VERIFY_PEER=${MAIL_VERIFY_PEER}
      - MAIL_FROM_ADDRESS=${MAIL_FROM_ADDRESS}
      - MAIL_FROM_NAME=${MAIL_FROM_NAME}
      - GEO_PROVIDER=${GEO_PROVIDER}
      - GOOGLE_MAPS_API_KEY=${GOOGLE_MAPS_API_KEY}
      - FILESYSTEM_PUBLIC_DISK=${FILESYSTEM_PUBLIC_DISK}
      - FILESYSTEM_PRIVATE_DISK=${FILESYSTEM_PRIVATE_DISK}
      - DB_CONNECTION=pgsql
      - DATABASE_URL=postgresql://${POSTGRES_USER:-postgres}:${POSTGRES_PASSWORD:-}@postgres:5432/${POSTGRES_DB:-hi-events}
      - REDIS_HOST=redis
      - REDIS_PASSWORD=
      - REDIS_PORT=6379
      - STRIPE_PUBLIC_KEY=${STRIPE_PUBLIC_KEY}
      - STRIPE_SECRET_KEY=${STRIPE_SECRET_KEY}
      - STRIPE_WEBHOOK_SECRET=${STRIPE_WEBHOOK_SECRET}
      - WEBHOOK_QUEUE_NAME=webhook-queue
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy

  redis:
    image: ${REDIS_IMAGE}@${REDIS_DIGEST}
    restart: unless-stopped
    healthcheck:
      test: [ "CMD", "redis-cli", "ping" ]
      interval: 10s
      timeout: 5s
      retries: 5
    volumes:
      - redisdata:/data

  postgres:
    image: ${POSTGRES_IMAGE}@${POSTGRES_DIGEST}
    restart: unless-stopped
    healthcheck:
      test: [ "CMD-SHELL", "pg_isready -U $${POSTGRES_USER:-postgres} -d $${POSTGRES_DB:-hi-events}" ]
      interval: 10s
      timeout: 5s
      retries: 5
    environment:
      POSTGRES_DB: ${POSTGRES_DB:-hi-events}
      POSTGRES_USER: ${POSTGRES_USER:-postgres}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:-}
    volumes:
      - pgdata:/var/lib/postgresql/data

volumes:
  pgdata:
  redisdata:
EOF
chmod 0644 "${HIEVENTS_DIR}/docker-compose.yml"
msg_ok "Installed Hi.Events ${INSTALL_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/hievents.service <<'EOF'
[Unit]
Description=Hi.Events event ticketing (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/hievents
ExecStart=/usr/bin/docker compose -p hievents up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p hievents down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Hi.Events Docker Images"
cd "${HIEVENTS_DIR}" || exit 1
$STD docker compose -p hievents pull
msg_ok "Pulled Hi.Events Docker Images"

# The bind-mounted upload directory must be owned by the image's
# www-data user or uploads fail with permission errors (the image
# entrypoint runs unprivileged and cannot chown host-owned trees).
# Derive the uid/gid from the pulled image instead of hard-coding
# them; fail closed if they cannot be read.
msg_info "Setting storage ownership for the application user"
_storage_ids="$(docker run --rm --entrypoint id "${HIEVENTS_IMAGE}:${INSTALL_TAG}@${INSTALL_DIGEST}" www-data 2>/dev/null || true)"
_storage_uid="$(printf '%s' "${_storage_ids}" | sed -n 's/.*uid=\([0-9][0-9]*\).*/\1/p')"
_storage_gid="$(printf '%s' "${_storage_ids}" | sed -n 's/.*gid=\([0-9][0-9]*\).*/\1/p')"
if [[ ! "${_storage_uid}" =~ ^[0-9]+$ || ! "${_storage_gid}" =~ ^[0-9]+$ ]]; then
  msg_error "Could not determine the www-data uid/gid inside the Hi.Events image (got: ${_storage_ids:-<empty>})"
  exit 1
fi
chown -R "${_storage_uid}:${_storage_gid}" "${HIEVENTS_DIR}/storage/app"
chmod 0775 "${HIEVENTS_DIR}/storage" "${HIEVENTS_DIR}/storage/app" \
  "${HIEVENTS_DIR}/storage/app/public" "${HIEVENTS_DIR}/storage/app/private"
msg_ok "Set storage ownership to ${_storage_uid}:${_storage_gid}"

msg_info "Starting Hi.Events Service"
$STD systemctl enable --now hievents
msg_ok "Started Hi.Events Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. The all-in-one
# entrypoint runs database migrations before supervisord serves the
# app, so wait (bounded by an overall deadline, each probe by its own
# timeouts) until the app itself answers on loopback — any HTTP
# response means nginx + supervisors are up.
msg_info "Waiting for Hi.Events HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:8123/ 2>/dev/null; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "${api_ready}" != "1" ]]; then
  msg_error "Hi.Events did not become ready on port 8123 (check: journalctl -u hievents -n 50; docker compose -p hievents -f ${HIEVENTS_DIR}/docker-compose.yml logs)"
  exit 1
fi
msg_ok "Hi.Events is ready"

motd_ssh
customize
cleanup_lxc
