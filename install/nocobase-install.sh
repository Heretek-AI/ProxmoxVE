#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/nocobase/nocobase

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh, install/sim-studio-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here. The
# COMMUNITY_SCRIPTS_URL default below keeps this file aligned with the
# fixed new-installer header (AGENTS.md) without sourcing the
# host-side build.func inside the container, where lxc/platform.func
# detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# NocoBase is a no-code/low-code platform for building business systems
# (data models, pages, workflows, permissions). Upstream documents
# production deployment as Docker (docs/docs/en/get-started/deployment/
# production.md in the v2.2.53 tree recommends Docker for production),
# and ships a PostgreSQL Compose variant (docker/app-postgres plus the
# docker.mdx install guide): the nocobase/nocobase image (its internal
# nginx listens on container port 80 and proxies to the app on
# APP_PORT 13000; the host publishes 13000:80) plus a postgres service
# started with wal_level=logical, published on no host port, with
# ./storage bind-mounted at /app/nocobase/storage. This installer
# deploys that same stack with Docker Compose inside the LXC, with
# only these adaptations:
#   1. every image is pinned by tag AND digest (upstream leaves
#      nocobase/nocobase:latest and postgres:10/16 floating); the app
#      image takes its tag/digest from .env so the updater can bump
#      and roll back the pin without editing the compose file, and
#      PostgreSQL is pinned at major 17 (the upstream installer
#      generation) instead of upstream Compose's older floating tag;
#   2. the slim nocobase/nocobase image is used (the
#      docker/app-postgres variant upstream ships), not the -full
#      image: the extra LibreOffice, Oracle Instant Client and
#      duplicate database-client payloads that serve some preset
#      plugins (office file preview, template printing, backup
#      helpers) are not bundled - see the notes in the frontend JSON;
#   3. state lives in the named volumes postgres_data and app_storage
#      instead of upstream bind mounts under ./storage, so replacing
#      the compose file or the .env never touches the data;
#   4. APP_HOST=127.0.0.1 and APP_PORT=13000 are set inside the app
#      container (the Node gateway then binds the container loopback
#      only, which is exactly where the image nginx proxies to it),
#      and the only published port is the app port (13000:80, exactly
#      upstream's mapping; override NOCOBASE_APP_PUBLISH in .env to
#      127.0.0.1:13000 when a TLS proxy on this same host fronts it).
#      PostgreSQL publishes no host port, exactly as upstream;
#   5. every secret is generated per install (openssl rand -hex) into
#      /opt/nocobase/.env (mode 0600, never committed, never printed):
#      APP_KEY and ENCRYPTION_FIELD_KEY (upstream Compose requires
#      both), the database password, and the INIT_ROOT_* bootstrap
#      administrator (username nocobase, email
#      admin@nocobase.com, generated password). On the first boot of
#      an empty database the image entrypoint runs the quickstart
#      install, which seeds that root user from INIT_ROOT_* - there
#      is no upstream default password left in place.
# Docker runs inside this unprivileged LXC (nesting/keyctl are enabled
# by ct/nocobase.sh); no host Docker socket is passed through.
#
# License caution, honestly: GitHub reports the NocoBase repository
# license as NOASSERTION (Other). The governing LICENSE.txt is a
# custom NocoBase License Agreement that incorporates Apache-2.0 but
# provides that its supplementary terms prevail on inconsistency,
# including no removal of NocoBase branding/version/license
# information and no providing to the public any no-code/low-code/AI
# SaaS/PaaS product using the software. That is not plain
# Apache-2.0, whatever package.json declares, and this installer does
# not label it as such. It runs upstream's own published image,
# unmodified, inside your own LXC for your own use.
NOCOBASE_DIR="/opt/nocobase"

# Pinned to NocoBase 2.2.53 (the newest upstream GitHub release at the
# time of writing, and the release the packaging assessment was made
# against; re-verified 2026-12-15 against Docker Hub: the 2.2.53 tag
# carries the manifest digest below, and is a real upstream tag - the
# Docker Hub tags carry no leading v). PostgreSQL 17 is pinned by the
# digest of its current 17 tag in the compose file below. Re-verify
# every digest before bumping: nocobase/nocobase:2.2.53 (Docker Hub),
# postgres:17 (Docker Hub).
NOCOBASE_VERSION="2.2.53"
NOCOBASE_PINNED_DIGEST="sha256:f82799c4f2241cf5b2302043d7a4e52983bfffb789c66c7b8c6b9460625e1fde"

# Bounded probe: GET /api/app:getInfo through the published port 13000
# (container nginx on 80) must answer HTTP 2xx before success is
# claimed. The image nginx serves the root path as static client
# files before Node starts (its entrypoint starts nginx before
# yarn start --quickstart), so HTTP 2xx/3xx from the root proves
# nothing about the app or the database. The /api/ prefix is proxied
# to the Node app, app:getInfo is a public (ACL-allowed) endpoint
# whose handler reads system settings from the database, and the
# gateway answers 503
# while the app is preparing, installing/upgrading or otherwise not
# yet running - so only a 2xx here proves the quickstart
# install/upgrade finished and the database answers. First boot
# installs the schema and seeds the root user (the quickstart
# install) inside this window. A plain connection refusal while the
# entrypoint sequences postinstall/db auth/nginx generation simply
# keeps the probe waiting.
nocobase_wait_for_health() {
  local deadline=$((SECONDS + 600))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s --proto '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:13000/api/app:getInfo 2>/dev/null || true)"
    case "${code}" in
    2*) return 0 ;;
    *)
      # Not serving yet (still starting, or nginx failed); keep probing.
      ;;
    esac
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- NocoBase version input --------------------------------------------------
# VAR_NOCOBASE_VERSION is exported by ct/nocobase.sh so it reaches this
# script through lxc-attach. The initial install always installs the
# pinned release above (its digest is recorded here and verified); a
# non-empty VAR_NOCOBASE_VERSION is honoured later by /usr/bin/update
# (nocobase-update resolves that release and its digest live), never
# silently ignored. A malformed value fails the install here instead
# of failing obscurely at update time. Docker Hub tags carry no
# leading v; a leading v is accepted and stripped.
if [[ -n "${VAR_NOCOBASE_VERSION:-}" && "${VAR_NOCOBASE_VERSION}" != "latest" ]]; then
  NOCOBASE_REQUESTED="${VAR_NOCOBASE_VERSION#v}"
  if [[ ! "${NOCOBASE_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid VAR_NOCOBASE_VERSION: ${VAR_NOCOBASE_VERSION} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "VAR_NOCOBASE_VERSION=${VAR_NOCOBASE_VERSION} is honoured by /usr/bin/update after install; this install always deploys the pinned NocoBase ${NOCOBASE_VERSION}, then run update to move to ${NOCOBASE_REQUESTED}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing NocoBase ${NOCOBASE_VERSION}"
install -d -m 0755 "${NOCOBASE_DIR}" "${NOCOBASE_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: APP_KEY signs/encrypts tokens (changing it invalidates
# existing tokens), ENCRYPTION_FIELD_KEY seals encrypted fields,
# DB_PASSWORD guards the database, and INIT_ROOT_PASSWORD is the
# bootstrap administrator password seeded on the first quickstart
# install. Generate a fresh high-entropy value per secret (openssl
# rand -hex; never committed, never reused, never printed by this
# installer). APP_KEY/ENCRYPTION_FIELD_KEY cannot be rotated without
# invalidating what they protect, and DB_PASSWORD is applied by
# PostgreSQL only when it creates the volume, so an existing .env is
# preserved verbatim on reinstall and only chmodded. The file is
# written under a restrictive umask so it is never briefly
# world-readable. INIT_ROOT_NICKNAME is left unset on purpose: the
# installer code defaults it to Super Admin.
if [[ ! -e "${NOCOBASE_DIR}/.env" ]]; then
  app_key="$(openssl rand -hex 32)"
  encryption_field_key="$(openssl rand -hex 32)"
  db_password="$(openssl rand -hex 24)"
  init_root_password="$(openssl rand -hex 24)"
  for _secret in "${app_key}" "${encryption_field_key}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a NocoBase secret"
      exit 1
    }
  done
  for _secret in "${db_password}" "${init_root_password}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{48}$ ]] || {
      msg_error "Failed to generate a NocoBase secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${NOCOBASE_DIR}/.env"
# NocoBase runtime configuration (upstream production Compose .env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe - APP_KEY cannot be recovered.
NOCOBASE_VERSION=${NOCOBASE_VERSION}
NOCOBASE_DIGEST=${NOCOBASE_PINNED_DIGEST}
NOCOBASE_APP_PUBLISH=13000
APP_ENV=production
APP_HOST=127.0.0.1
APP_PORT=13000
TZ=Etc/UTC

# Secrets pertaining to the system (generated; do not commit)
APP_KEY=${app_key}
ENCRYPTION_FIELD_KEY=${encryption_field_key}
DB_DIALECT=postgres
DB_HOST=postgres
DB_PORT=5432
DB_DATABASE=nocobase
DB_USER=nocobase
DB_PASSWORD=${db_password}
INIT_ROOT_USERNAME=nocobase
INIT_ROOT_EMAIL=admin@nocobase.com
INIT_ROOT_PASSWORD=${init_root_password}
EOF
  )
  chmod 0600 "${NOCOBASE_DIR}/.env"
fi
chmod 0600 "${NOCOBASE_DIR}/.env"
msg_ok "Created NocoBase Config"

# The upstream production PostgreSQL stack (see the header comment for
# the five documented adaptations). State lives in the named volumes
# postgres_data and app_storage exactly as defined below; they are
# created by Compose on first start and are never removed by this
# installer or the updater.
cat >"${NOCOBASE_DIR}/docker-compose.yml" <<'EOF'
# NocoBase self-hosted production stack (upstream docker/app-postgres
# shape at 2.2.53, with every image digest-pinned - see install script
# header). The app image's internal nginx listens on container port
# 80 and proxies to the Node app on APP_PORT (13000); the host port
# 13000 is the only published port, exactly as upstream maps it.
services:
  app:
    image: nocobase/nocobase:${NOCOBASE_VERSION}@${NOCOBASE_DIGEST}
    env_file:
      - path: .env
        required: false
    restart: unless-stopped
    init: true
    # Set NOCOBASE_APP_PUBLISH=127.0.0.1:13000 in .env to expose the app
    # only to a proxy on this host. Keep the container side at 80 (the
    # image nginx); the install/update probes use host port 13000.
    ports:
      - '${NOCOBASE_APP_PUBLISH:-13000}:80'
    environment:
      - APP_ENV=${APP_ENV:-production}
      # The Node gateway binds the container loopback only; the image
      # nginx on the same container proxies 127.0.0.1:${APP_PORT} to it.
      - APP_HOST=${APP_HOST:-127.0.0.1}
      - APP_PORT=${APP_PORT:-13000}
      - 'APP_KEY=${APP_KEY:?is required. Create a .env file next to docker-compose.yml and set it to the output of: openssl rand -hex 32}'
      - 'ENCRYPTION_FIELD_KEY=${ENCRYPTION_FIELD_KEY:?is required. Set it in .env to the output of: openssl rand -hex 32}'
      - DB_DIALECT=${DB_DIALECT:-postgres}
      - DB_HOST=${DB_HOST:-postgres}
      - DB_PORT=${DB_PORT:-5432}
      - DB_DATABASE=${DB_DATABASE:-nocobase}
      - DB_USER=${DB_USER:-nocobase}
      - 'DB_PASSWORD=${DB_PASSWORD:?is required. Set it in .env to the output of: openssl rand -hex 24}'
      - INIT_ROOT_USERNAME=${INIT_ROOT_USERNAME:-nocobase}
      - INIT_ROOT_EMAIL=${INIT_ROOT_EMAIL:-admin@nocobase.com}
      - INIT_ROOT_PASSWORD=${INIT_ROOT_PASSWORD:-}
      - TZ=${TZ:-Etc/UTC}
    volumes:
      - app_storage:/app/nocobase/storage
    depends_on:
      postgres:
        condition: service_healthy

  # Not published to the host: the app reaches it over the Compose
  # network as postgres:5432. wal_level=logical is upstream's Compose
  # setting for this service and is kept verbatim.
  postgres:
    image: postgres:17@sha256:2c8b5bd9fc09bfde001dd6a6f7cd19294a20be098d555b64c945a1de8a233a49
    restart: unless-stopped
    command: postgres -c wal_level=logical
    environment:
      - POSTGRES_USER=${DB_USER:-nocobase}
      # Postgres applies this only when it creates the data volume;
      # later changes are ignored (rotate with ALTER ROLE instead).
      - 'POSTGRES_PASSWORD=${DB_PASSWORD:?is required. Set it in .env to the output of: openssl rand -hex 24}'
      - POSTGRES_DB=${DB_DATABASE:-nocobase}
    volumes:
      - postgres_data:/var/lib/postgresql/data
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -U "$${POSTGRES_USER:-nocobase}" -d "$${POSTGRES_DB:-nocobase}"']
      interval: 5s
      timeout: 5s
      retries: 5

volumes:
  postgres_data:
  app_storage:
EOF
chmod 0644 "${NOCOBASE_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (that variable is written into .env from
# the validated constant above and by nocobase-update).
[[ "${NOCOBASE_PINNED_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Invalid pinned image digest constant: ${NOCOBASE_PINNED_DIGEST}"
  exit 1
}
unpinned_images="$(grep -E '^[[:space:]]+image:' "${NOCOBASE_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed NocoBase ${NOCOBASE_VERSION} configuration"

msg_info "Creating NocoBase Updater"
# nocobase-update is the one path install and /usr/bin/update share:
# it resolves the target NocoBase release and the Docker Hub digest
# of the app image, pulls the new image BEFORE touching the running
# stack, stops the stack, snapshots .env/docker-compose.yml, moves
# only the version/digest pins in .env, and restarts the stack,
# verifying that /api/app:getInfo answers HTTP 2xx afterwards (the
# static nginx root answers before Node/DB are ready, so it cannot
# prove readiness).
# On failure after the pin moved, the previous pin is restored and
# the stack is brought back best-effort. The named volumes are never
# copied, removed or auto-restored: the image entrypoint runs the
# new release's quickstart upgrade (with its database migrations) on
# its first boot, so a migrated database cannot be assumed readable
# by the older release - the config snapshot is not a data rollback
# (see the updater). The static PostgreSQL 17 pin is deliberately
# not moved here; bump it in docker-compose.yml manually after
# review (a major-version bump needs a dump/restore into a fresh
# volume, never a bare tag change on an existing data volume).
cat <<'NUPDATE' >/usr/local/bin/nocobase-update
#!/usr/bin/env bash
# Usage: nocobase-update [latest | [v]X.Y.Z]
set -euo pipefail

NOCOBASE_DIR="/opt/nocobase"
COMPOSE_FILE="${NOCOBASE_DIR}/docker-compose.yml"
ENV_FILE="${NOCOBASE_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/nocobase-update.lock"
if ! flock -n 9; then
  echo "ERROR: another nocobase-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no NocoBase installation found at ${NOCOBASE_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p nocobase --project-directory "${NOCOBASE_DIR}" -f "${COMPOSE_FILE}" "$@"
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

# resolve_dockerhub_digest REPO TAG: manifest digest of
# docker.io/REPO:TAG via the public registry token flow (anonymous
# pull token -> manifest HEAD). Fails closed: any unparsable/missing
# digest aborts.
resolve_dockerhub_digest() {
  local repo="$1" tag="$2" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}'
}

# Bounded probe: GET /api/app:getInfo on the published port must
# answer HTTP 2xx. The image nginx serves the root path as static
# client files before Node starts (its entrypoint starts nginx
# before yarn start --quickstart), so the root cannot prove app/DB
# readiness; the /api/ prefix is proxied to Node, app:getInfo is
# public and reads system settings from the database, and the
# gateway answers 503 until the app is running - only a 2xx proves
# the quickstart install/upgrade finished and the database answers.
wait_for_health() {
  local deadline=$((SECONDS + 600))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s --proto '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:13000/api/app:getInfo 2>/dev/null || true)"
    case "${code}" in
    2*) return 0 ;;
    *)
      # Not serving yet (still starting, or nginx failed); keep probing.
      ;;
    esac
    sleep 5
  done
  return 1
}

previous_version="$(env_get NOCOBASE_VERSION)"
previous_digest="$(env_get NOCOBASE_DIGEST)"
[[ "${previous_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed NocoBase version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://api.github.com/repos/nocobase/nocobase/releases/latest |
    jq -r '.tag_name // empty')" || version=""
fi
# GitHub release tags carry a leading v; Docker Hub tags do not.
version="${version#v}"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a NocoBase release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack - or a failed
  # unit, which is not a deliberate stop - is restarted once here.
  if systemctl is-active --quiet nocobase 2>/dev/null; then
    if ! wait_for_health; then
      echo "NocoBase ${version} is installed but /api/app:getInfo is not answering; restarting once"
      systemctl restart nocobase || {
        echo "ERROR: restarting the nocobase service failed; see journalctl -u nocobase" >&2
        exit 1
      }
      wait_for_health || {
        echo "ERROR: NocoBase ${version} did not become ready after restart; see journalctl -u nocobase" >&2
        exit 1
      }
    fi
    echo "NocoBase ${version} is already installed and ready"
  elif systemctl is-failed --quiet nocobase 2>/dev/null; then
    # A failed unit is not a deliberate stop: a failed rollback
    # restart can leave nocobase.service in this state with the pin
    # already matching, and is-active alone would misreport it as
    # intentionally stopped. Restart once and verify readiness
    # instead of reporting success over a dead stack; a deliberately
    # stopped unit (inactive, not failed) still stays stopped below.
    echo "NocoBase ${version} is installed but the service is in a failed state; restarting once"
    systemctl restart nocobase || {
      echo "ERROR: restarting the nocobase service failed; see journalctl -u nocobase" >&2
      exit 1
    }
    wait_for_health || {
      echo "ERROR: NocoBase ${version} did not become ready after restart; see journalctl -u nocobase" >&2
      exit 1
    }
    echo "NocoBase ${version} is already installed and ready"
  else
    echo "NocoBase ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate the database in place, after
# which the older release cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved NocoBase ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new digest BEFORE touching the running stack; anything
# unparsable fails closed and leaves the installed release serving.
new_digest="$(resolve_dockerhub_digest nocobase/nocobase "${version}")" || new_digest=""
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for NocoBase ${version}; leaving ${previous_version} unchanged" >&2
  exit 1
}

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating NocoBase ${previous_version} -> ${version}"
if ! docker pull "nocobase/nocobase:${version}@${new_digest}"; then
  echo "ERROR: pulling nocobase/nocobase:${version}@${new_digest} failed; leaving ${previous_version} unchanged" >&2
  exit 1
fi

backup_dir=""
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the NocoBase pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old image.
  env_set NOCOBASE_VERSION "${previous_version}" || true
  env_set NOCOBASE_DIGEST "${previous_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart nocobase >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The postgres_data and app_storage volumes were preserved and never removed. If ${version} migrated the database before failing, the restored ${previous_version} pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digest validated and the image pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file). Honest
# scope: this snapshot does NOT contain the PostgreSQL or app storage
# data - that lives in Docker named volumes, which are preserved
# untouched (never copied here, never removed, no down -v anywhere).
# Back those volumes up yourself (e.g. stop the stack and tar each
# volume) before updating if you need a data-level rollback. A
# failed stop aborts before the copy: never snapshot a live stack.
recovery_needed=1
systemctl stop nocobase
backup_dir="${NOCOBASE_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set NOCOBASE_VERSION "${version}" || { echo "ERROR: failed to pin NOCOBASE_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set NOCOBASE_DIGEST "${new_digest}" || { echo "ERROR: failed to pin NOCOBASE_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart nocobase || {
  echo "ERROR: restarting the nocobase service on ${version} failed; see journalctl -u nocobase" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: NocoBase ${version} did not become ready on port 13000; see journalctl -u nocobase and docker compose -p nocobase --project-directory ${NOCOBASE_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated NocoBase to ${version}"
NUPDATE
chmod +x /usr/local/bin/nocobase-update
msg_ok "Created NocoBase Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/nocobase.service <<'EOF'
[Unit]
Description=NocoBase no-code/low-code platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/nocobase
ExecStart=/usr/bin/docker compose -p nocobase --project-directory /opt/nocobase -f /opt/nocobase/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p nocobase --project-directory /opt/nocobase -f /opt/nocobase/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling NocoBase Docker Images"
$STD docker compose -p nocobase --project-directory "${NOCOBASE_DIR}" -f "${NOCOBASE_DIR}/docker-compose.yml" pull
msg_ok "Pulled NocoBase Docker Images"

msg_info "Starting NocoBase Service"
$STD systemctl enable --now nocobase
msg_ok "Started NocoBase Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until /api/app:getInfo answers on the published port before
# claiming success; first boot runs the quickstart install (schema
# plus root user seeding) inside this window.
msg_info "Waiting for NocoBase app (GET /api/app:getInfo) on port 13000"
if ! nocobase_wait_for_health; then
  msg_error "NocoBase did not become ready on port 13000 (check: journalctl -u nocobase -n 50; docker compose -p nocobase --project-directory ${NOCOBASE_DIR} logs)"
  exit 1
fi
msg_ok "NocoBase is ready"

nocobase_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
if [[ -z "${nocobase_ip}" ]]; then
  nocobase_ip="127.0.0.1"
fi
msg_info "Next step: open ${nocobase_ip}:13000 (plain HTTP; see the exposure warning below) and log in as nocobase (admin@nocobase.com) with the generated INIT_ROOT_PASSWORD in ${NOCOBASE_DIR}/.env (read it there; the installer never prints it), then change the password in the UI."
msg_warn "License caution: NocoBase is under its custom LICENSE.txt (GitHub NOASSERTION; Apache-2.0 incorporated but supplementary terms prevail, including no branding removal and no public no-code SaaS/PaaS provision) - not plain Apache-2.0; this installer runs upstream's image unmodified for your own use."
msg_warn "Exposure: port 13000 serves plain HTTP. Front it with a TLS reverse proxy on its own hostname (cookies are per hostname, shared across ports - never distinguish independent NocoBase services by port on one hostname), or set NOCOBASE_APP_PUBLISH=127.0.0.1:13000 in ${NOCOBASE_DIR}/.env and restart nocobase when the proxy runs on this host."

motd_ssh
customize
cleanup_lxc
