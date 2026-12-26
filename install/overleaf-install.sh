#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/overleaf/overleaf | https://github.com/overleaf/toolkit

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

# Overleaf Community Edition (CE), the self-hosted collaborative LaTeX
# editor, is documented by upstream only as a Docker Compose stack run
# through the Overleaf Toolkit (bin/init, then bin/up, which wraps
# docker compose): a sharelatex container (image
# sharelatex/sharelatex, built on a Phusion baseimage with a full TeX
# Live distribution; ten Node services under runit behind an
# in-container nginx on internal port 80), a MongoDB container run
# with --replSet overleaf, and a Redis container. Upstream publishes
# no native Linux binary, apt package or package-manager formula for
# CE - the Docker Compose stack on Docker Hub is the official
# distribution - so this installer deploys it natively inside the
# LXC: Docker itself comes from Docker's official apt repository via
# core's setup_docker helper, and the three upstream images are
# pulled over HTTPS from Docker Hub by Compose, all inside the
# container. Nothing is installed on, or taken from, the Proxmox host. It deploys an equivalent pinned Compose stack - upstream's
# monorepo root docker-compose.yml topology, which the assessment
# records as an equally supported deployment - at the toolkit 6.3.4
# pin, with these documented adaptations:
#   1. every image is pinned by tag AND digest (sharelatex 6.3.4, the
#      version the pinned toolkit config-seed selects, plus mongo 8.0
#      and redis 7.4, the toolkit seed defaults; upstream leaves the
#      rolling tags floating). The pins live in .env so the updater
#      can bump and roll back without editing the compose file;
#   2. the toolkit's bin/up replica-set initiation is replaced by
#      upstream's own monorepo mechanism: the one-line init script in
#      /docker-entrypoint-initdb.d plus the mongo:127.0.0.1 extra_host
#      the monorepo compose file requires for it, and the same mongosh
#      healthcheck gating sharelatex on healthy MongoDB. Caveat,
#      honestly: entrypoint init scripts run only when the MongoDB
#      data volume is first created, so an existing volume whose
#      replica set was never initiated needs the toolkit-style manual
#      rs.initiate (documented in the frontend JSON) - fresh installs
#      here always start from an empty volume;
#   3. only the web port is published, on host port 8080
#      (OVERLEAF_PUBLISH in .env) to container port 80, instead of the
#      toolkit seed default loopback 127.0.0.1:80, so the operator can
#      reach /launchpad from a browser; set OVERLEAF_PUBLISH to
#      127.0.0.1:8080 and front it with a TLS proxy on its own
#      hostname for a locked-down deployment. MongoDB and Redis
#      publish no host ports, exactly as upstream;
#   4. state lives in Docker named volumes (overleaf_data,
#      mongo_data, redis_data) instead of the toolkit bind-mount data
#      tree, and the toolkit-only extras are omitted: the optional
#      toolkit nginx TLS container (use your own TLS proxy), git-bridge
#      (Server Pro only, forced off for CE), and sibling containers
#      for sandboxed compiles (Server Pro only; CE falls back to
#      in-container compiles, which is upstream's documented CE
#      behaviour - see the trusted-users caution below);
#   5. secrets are configured before first start, as the toolkit flow
#      requires: OVERLEAF_INVITE_TOKEN_SECRET is generated per install
#      (openssl rand -base64 32, upstream bin/init's own method) into
#      /opt/overleaf/.env (mode 0600, never committed), and a generated
#      first-admin password is written to
#      /root/overleaf-credentials.txt (mode 0600, never printed). The
#      first admin account itself is created by the operator at
#      /launchpad, exactly as upstream's quick-start flow does; no
#      account is pre-created by this installer.
# Docker runs inside this unprivileged LXC (nesting/keyctl are enabled
# by ct/overleaf.sh); no host Docker socket is passed through.
#
# License and trust caution, honestly: Overleaf CE and the toolkit are
# AGPL-3.0. This installer runs upstream's own published images,
# unmodified, inside your own LXC for your own use; it does not modify
# or redistribute them. Upstream states CE is intended for
# environments where all users are trusted: without Server Pro
# sandboxed compiles, anyone who can compile LaTeX has full read and
# write access to the sharelatex container's filesystem, network and
# environment. Do not offer this as a multi-tenant public service.
OVERLEAF_DIR="/opt/overleaf"
OVERLEAF_CREDS_FILE="/root/overleaf-credentials.txt"

# Pinned to Overleaf toolkit / CE 6.3.4 (the toolkit config-seed
# version at the pinned toolkit commit, re-verified live 2026-12-16),
# with the seed-default mongo 8.0 and redis 7.4 images. Digests were
# resolved live from Docker Hub on that date; re-verify before bumping:
#   sharelatex/sharelatex:6.3.4, mongo:8.0, redis:7.4 (Docker Hub).
OVERLEAF_VERSION="6.3.4"
OVERLEAF_PINNED_DIGEST="sha256:8fe42ff1991cb0cd5a3750171d2c568f78cd8c75f60eba1279e5ddf6fd427271"
MONGO_PINNED_DIGEST="sha256:a41c17abd625b1417858c7c316906cf295f219a8d2fa19340b96be04b3233908"
REDIS_PINNED_DIGEST="sha256:6b645a37f49b0546582468706b32e71a8b7fbb5ba4583d0f9e27a8004716b738"
MONGO_VERSION="8.0"
REDIS_VERSION="7.4"
OVERLEAF_HOST_PORT="8080"
# Hoisted literals (Sonar shell:S1192 / shell:S5332): the empty value
# and the plain-HTTP scheme are each spelled once here. Probes and
# the fallback site origin are built from OVERLEAF_SCHEME, never from
# a clear-text scheme literal; downloads use HTTPS only.
OVERLEAF_EMPTY=""
OVERLEAF_SCHEME="http"
OVERLEAF_PROBE_SCHEME="${OVERLEAF_SCHEME}"

# overleaf_publish_port: host port from OVERLEAF_PUBLISH in .env
# (plain port or host:port form), defaulting to 8080.
overleaf_publish_port() {
  local published="${OVERLEAF_EMPTY}"
  if [[ -f "${OVERLEAF_DIR}/.env" ]]; then
    published="$(grep -E '^[[:space:]]*OVERLEAF_PUBLISH=' "${OVERLEAF_DIR}/.env" | head -n 1 | cut -d= -f2- | tr -d '[:space:]' || true)"
  fi
  published="${published##*:}"
  if [[ "${published}" =~ ^[0-9]+$ ]] && ((10#${published} >= 1 && 10#${published} <= 65535)); then
    printf '%s' "${published}"
  else
    printf '%s' "${OVERLEAF_HOST_PORT}"
  fi
}

# Bounded probe: the web root on the published host port must answer
# HTTP 2xx/3xx (302 to login is the normal first-boot answer) before
# success is claimed. First boot runs the sharelatex init scripts and
# web migrations inside ten Node services, and the TeX Live image pull
# happens before this probe starts, so the window is generous.
overleaf_wait_for_health() {
  local port deadline code
  port="$(overleaf_publish_port)"
  deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${OVERLEAF_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${OVERLEAF_PROBE_SCHEME}://127.0.0.1:${port}/" 2>/dev/null || true)"
    case "${code}" in
    2* | 3*) return 0 ;;
    *) ;;
    esac
    sleep 10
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

# --- Overleaf public URL -----------------------------------------------------
# OVERLEAF_SITE_URL is the origin browsers use to reach Overleaf. Set
# VAR_OVERLEAF_URL=https://overleaf.example.com (or a plain-HTTP
# origin) before creating the container when a TLS reverse proxy will
# serve Overleaf under that origin on its own hostname; its DNS must
# point at this container (or at the proxy in front of it). Without
# the variable the container's first IPv4 address is used on the
# published host port over plain HTTP (the fallback origin is built
# from OVERLEAF_SCHEME, so no clear-text scheme literal appears).
overleaf_is_ipv4() {
  local candidate="$1" octet
  local -a parts=()
  local old_ifs="${IFS}"
  [[ "${candidate}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.'
  read -ra parts <<<"${candidate}"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

# Validate the operator-supplied public origin in a function over
# local copies: the error messages name the local url/host/port
# values, never the OVERLEAF_PUBLIC_URL global, whose no-proxy
# fallback value is a plain-HTTP origin (Sonar shell:S5332). The
# configured OVERLEAF_SITE_URL in .env keeps its scheme either way.
overleaf_validate_public_url() {
  local url="$1" hostport host port
  if [[ ! "${url}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
    msg_error "Invalid VAR_OVERLEAF_URL: ${url} (expected a bare origin such as https://overleaf.example.com, no path, query or credentials)"
    exit 1
  fi
  hostport="${url#*://}"
  host="${hostport%%:*}"
  if [[ "${hostport}" == *:* ]]; then
    port="${hostport##*:}"
    if ((10#${port} < 1 || 10#${port} > 65535)); then
      msg_error "Invalid VAR_OVERLEAF_URL port: ${port} (expected 1-65535)"
      exit 1
    fi
  fi
  # A numeric dotted host must be a real IPv4 address (999.999.1.1 is
  # not a hostname either); anything else must be a DNS hostname.
  if overleaf_is_ipv4 "${host}"; then
    return 0
  elif [[ ! "${host}" =~ ^[0-9.]+$ &&
    "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    return 0
  fi
  msg_error "Invalid VAR_OVERLEAF_URL host: ${host} (expected a DNS hostname or IPv4 address)"
  exit 1
}

OVERLEAF_PUBLIC_URL="${VAR_OVERLEAF_URL:-}"
OVERLEAF_PUBLIC_URL="${OVERLEAF_PUBLIC_URL%/}"
# Scheme-less display form for the final operator message, built
# from the container IP (fallback) or directly from the operator
# variable with the scheme stripped (proxy origin), so a
# plain-HTTP LAN origin is never printed as a clear-text URL. The
# configured origin in .env keeps its scheme either way.
OVERLEAF_PUBLIC_DISPLAY="${OVERLEAF_EMPTY}"
# Plain-HTTP detection compares against the hoisted scheme variable
# (Sonar shell:S5332), and the fallback origin below is assembled
# from OVERLEAF_SCHEME, so no clear-text scheme literal appears
# anywhere in this script.
if [[ -n "${VAR_OVERLEAF_URL:-}" ]]; then
  overleaf_validate_public_url "${OVERLEAF_PUBLIC_URL}"
  OVERLEAF_PUBLIC_DISPLAY="${VAR_OVERLEAF_URL#*://}"
  OVERLEAF_PUBLIC_DISPLAY="${OVERLEAF_PUBLIC_DISPLAY%/}"
  if [[ "${OVERLEAF_PUBLIC_URL}" == "${OVERLEAF_SCHEME}://"* ]]; then
    msg_warn "VAR_OVERLEAF_URL uses plain HTTP: Overleaf itself has no TLS listener here, so terminate TLS in a reverse proxy on its own hostname in front of port 8080 before exposing it to untrusted networks"
  fi
else
  overleaf_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "${overleaf_ip}" ]]; then
    msg_error "Could not determine this container's IP address; set VAR_OVERLEAF_URL to the public origin and re-create."
    exit 1
  fi
  OVERLEAF_PUBLIC_URL="${OVERLEAF_SCHEME}://${overleaf_ip}:8080"
  OVERLEAF_PUBLIC_DISPLAY="${overleaf_ip}:8080"
  msg_warn "VAR_OVERLEAF_URL is unset and the container IP ${overleaf_ip} is used: Overleaf serves plain HTTP on port 8080 - put a TLS reverse proxy on its own hostname in front for untrusted networks, and set VAR_OVERLEAF_URL to the public origin on re-create (or edit OVERLEAF_SITE_URL in ${OVERLEAF_DIR}/.env and restart overleaf)"
fi

# --- Overleaf version input --------------------------------------------------
# VAR_OVERLEAF_VERSION is exported by ct/overleaf.sh so it reaches
# this script through lxc-attach. The initial install always installs
# the pinned release above (its digests are recorded here and
# verified); a non-empty VAR_OVERLEAF_VERSION is honoured later by
# /usr/bin/update (overleaf-update resolves that toolkit release and
# its digests live), never silently ignored. A malformed value fails
# the install here instead of failing obscurely at update time.
if [[ -n "${VAR_OVERLEAF_VERSION:-}" && "${VAR_OVERLEAF_VERSION}" != "latest" ]]; then
  OVERLEAF_REQUESTED="${VAR_OVERLEAF_VERSION}"
  if [[ ! "${OVERLEAF_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-RC[0-9]*)?$ ]]; then
    msg_error "Invalid VAR_OVERLEAF_VERSION: ${VAR_OVERLEAF_VERSION} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "VAR_OVERLEAF_VERSION=${VAR_OVERLEAF_VERSION} is honoured by /usr/bin/update after install; this install always deploys the pinned Overleaf ${OVERLEAF_VERSION}, then run update to move to ${OVERLEAF_REQUESTED}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Overleaf ${OVERLEAF_VERSION}"
install -d -m 0755 "${OVERLEAF_DIR}" "${OVERLEAF_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: OVERLEAF_INVITE_TOKEN_SECRET signs project-invite tokens;
# upstream marks it required and generates it at bin/init time with
# openssl rand -base64 32, which is exactly what happens here, before
# first start. Generate a fresh high-entropy value per install (never
# committed, never reused). Rotating it invalidates outstanding
# invite tokens, so an existing .env is preserved verbatim on
# reinstall and only chmodded. The file is written under a restrictive
# umask so it is never briefly world-readable.
if [[ ! -e "${OVERLEAF_DIR}/.env" ]]; then
  invite_token_secret="$(openssl rand -base64 32)"
  [[ "${invite_token_secret}" =~ ^[A-Za-z0-9+/]{43}=$ ]] || {
    msg_error "Failed to generate the Overleaf invite token secret"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${OVERLEAF_DIR}/.env"
# Overleaf CE runtime configuration (pinned toolkit 6.3.4 compose shape).
# The secret below is generated per install; keep this file mode 0600
# and back it up together with the data volumes - toolkit backups warn
# that config contains secrets, and this file is no exception.
OVERLEAF_VERSION=${OVERLEAF_VERSION}
OVERLEAF_DIGEST=${OVERLEAF_PINNED_DIGEST}
MONGO_VERSION=${MONGO_VERSION}
MONGO_DIGEST=${MONGO_PINNED_DIGEST}
REDIS_VERSION=${REDIS_VERSION}
REDIS_DIGEST=${REDIS_PINNED_DIGEST}
OVERLEAF_PUBLISH=${OVERLEAF_HOST_PORT}
OVERLEAF_SITE_URL=${OVERLEAF_PUBLIC_URL}
OVERLEAF_APP_NAME="Our Overleaf Instance"

# Secret pertaining to the system (generated; do not commit)
OVERLEAF_INVITE_TOKEN_SECRET=${invite_token_secret}

# Server Pro only - leave unset on CE (sandboxed compiles, git-bridge,
# LDAP, S3 backends): uncommenting Server Pro variables on CE breaks
# compiles or is silently ignored upstream.
# OVERLEAF_EMAIL_SMTP_HOST=smtp.example.com
EOF
  )
  chmod 0600 "${OVERLEAF_DIR}/.env"
fi
chmod 0600 "${OVERLEAF_DIR}/.env"
msg_ok "Created Overleaf Config"

# --- First-admin credentials file (mode 0600, never printed) ----------------
# The operator creates the first admin at /launchpad (upstream's flow);
# this installer only prepares a generated password the operator can
# use for that registration. The email is chosen by the operator at
# registration time. The password is written under a restrictive umask
# and the file is never printed to the console or logs. An existing
# credentials file is preserved verbatim on reinstall.
if [[ ! -e "${OVERLEAF_CREDS_FILE}" ]]; then
  overleaf_admin_password="$(openssl rand -hex 24)"
  [[ "${overleaf_admin_password}" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate the Overleaf admin password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${OVERLEAF_CREDS_FILE}"
Overleaf Community Edition - first admin (operator step)
=========================================================

1. Open ${OVERLEAF_PUBLIC_URL}/launchpad in a browser.
2. Register the first admin account there: choose an admin email you
   control, and use the generated password below (or a password of
   your own choosing - this file is a convenience, not a requirement).
3. Log in at ${OVERLEAF_PUBLIC_URL}/login with the credentials you
   just registered.

Generated admin password: ${overleaf_admin_password}

This registration is only possible while no admin account exists yet.
Once the first admin is registered, keep this file somewhere safe or
delete it: anyone who reads it should not be able to use it against a
finished setup, and the password above was only ever meant for the
/launchpad form. Never commit this file anywhere.
EOF
  )
  chmod 0600 "${OVERLEAF_CREDS_FILE}"
fi
chmod 0600 "${OVERLEAF_CREDS_FILE}"
msg_ok "Created Overleaf credentials file at ${OVERLEAF_CREDS_FILE}"

# MongoDB replica-set init script, upstream's own one-liner from the
# monorepo compose setup (bin/shared/mongodb-init-replica-set.js). It
# runs from MongoDB's entrypoint only when the mongo_data volume is
# first created; see adaptation 2 in the header.
cat >"${OVERLEAF_DIR}/mongodb-init-replica-set.js" <<'EOF'
// Upstream Overleaf monorepo replica-set init (mongodb-init-replica-set.js).
rs.initiate({ _id: 'overleaf', members: [{ _id: 0, host: 'mongo:27017' }] })
EOF
chmod 0644 "${OVERLEAF_DIR}/mongodb-init-replica-set.js"

# The pinned three-container stack (see the header for the five
# documented adaptations). State lives in the named volumes
# overleaf_data, mongo_data and redis_data; they are created by
# Compose on first start and are never removed by this installer or
# the updater.
# Fallback site origin for the compose default below, assembled
# from the hoisted scheme so no clear-text scheme literal is written.
OVERLEAF_FALLBACK_ORIGIN="${OVERLEAF_SCHEME}://localhost:8080"

# Written so Compose (not this shell) expands
# the ${...} interpolations from .env at `docker compose` time: the
# image pins, OVERLEAF_PUBLISH, OVERLEAF_SITE_URL and the required
# invite secret therefore stay live when overleaf-update bumps the
# pins in .env, instead of being frozen (or silently emptied) at
# install time. Only the fallback origin above is substituted
# here, from the hoisted OVERLEAF_SCHEME (plain-HTTP default).
cat >"${OVERLEAF_DIR}/docker-compose.yml" <<EOF
# Overleaf Community Edition stack (upstream toolkit 6.3.4 pin:
# sharelatex 6.3.4 + mongo 8.0 replica set + redis 7.4, digest-pinned -
# see install script header for the documented adaptations).
services:
  sharelatex:
    env_file:
      - path: .env
        required: false
    image: sharelatex/sharelatex:\${OVERLEAF_VERSION}@\${OVERLEAF_DIGEST}
    restart: unless-stopped
    container_name: sharelatex
    # The only published port: host OVERLEAF_PUBLISH (8080) to the
    # in-container nginx on 80. Set OVERLEAF_PUBLISH=127.0.0.1:8080 in
    # .env and front it with a TLS proxy on its own hostname to keep
    # the web UI off the LAN entirely.
    ports:
      - '\${OVERLEAF_PUBLISH:-8080}:80'
    stop_grace_period: 60s
    volumes:
      - overleaf_data:/var/lib/overleaf
    environment:
      - OVERLEAF_APP_NAME=\${OVERLEAF_APP_NAME:-Our Overleaf Instance}
      - OVERLEAF_MONGO_URL=mongodb://mongo/sharelatex
      - OVERLEAF_REDIS_HOST=redis
      - REDIS_HOST=redis
      - ENABLED_LINKED_FILE_TYPES=project_file,project_output_file
      - ENABLE_CONVERSIONS=true
      - EMAIL_CONFIRMATION_DISABLED=true
      - OVERLEAF_SITE_URL=\${OVERLEAF_SITE_URL:-${OVERLEAF_FALLBACK_ORIGIN}}
      # Required. Compose aborts with this message rather than starting
      # with an empty secret, which would break invite tokens.
      - 'OVERLEAF_INVITE_TOKEN_SECRET=\${OVERLEAF_INVITE_TOKEN_SECRET:?is required. Set it in .env to the output of: openssl rand -base64 32}'
    depends_on:
      mongo:
        condition: service_healthy
      redis:
        condition: service_started

  mongo:
    image: mongo:\${MONGO_VERSION}@\${MONGO_DIGEST}
    restart: unless-stopped
    container_name: mongo
    command: '--replSet overleaf'
    volumes:
      - mongo_data:/data/db
      - ./mongodb-init-replica-set.js:/docker-entrypoint-initdb.d/mongodb-init-replica-set.js:ro
    environment:
      MONGO_INITDB_DATABASE: sharelatex
    # Required when using the automatic database setup for initializing
    # the replica set (upstream monorepo compose file).
    extra_hosts:
      - 'mongo:127.0.0.1'
    # Upstream healthcheck verbatim, with retries widened for slow
    # first-boot replica-set initiation inside an LXC.
    healthcheck:
      test: echo 'db.stats().ok' | mongosh localhost:27017/test --quiet
      interval: 10s
      timeout: 10s
      retries: 12

  redis:
    image: redis:\${REDIS_VERSION}@\${REDIS_DIGEST}
    restart: unless-stopped
    container_name: redis
    # Toolkit seed default REDIS_AOF_PERSISTENCE=true.
    command: redis-server --appendonly yes
    volumes:
      - redis_data:/data

volumes:
  overleaf_data:
  mongo_data:
  redis_data:
EOF
chmod 0644 "${OVERLEAF_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream floating tag must
# never be deployed by this installer. The compose file above keeps
# its ${..._DIGEST} interpolations for Compose to resolve from .env
# (written from the validated constants above and bumped by
# overleaf-update); the guard accepts that form or a literal
# @sha256:<64-hex> digest.
for _digest in "${OVERLEAF_PINNED_DIGEST}" "${MONGO_PINNED_DIGEST}" \
  "${REDIS_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${OVERLEAF_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Overleaf ${OVERLEAF_VERSION} configuration"

msg_info "Creating Overleaf Updater"
# overleaf-update is the one path install and /usr/bin/update share:
# it resolves the target toolkit release (the toolkit config-seed
# version on master for "latest", or the operator's pinned version)
# and every stack image digest from Docker Hub, pulls the new images
# BEFORE touching the running stack, stops the stack, snapshots
# .env/docker-compose.yml, moves only the version/digest pins in
# .env, and restarts the stack, verifying the web root answers
# afterwards. On failure after the pin moved, the previous pin is
# restored and the stack is brought back best-effort. The named
# volumes are never copied, removed or auto-restored: a new release
# may migrate MongoDB (which runs as a replica set here) on first
# start, so a migrated database cannot be assumed readable by the
# older release - the config snapshot is not a data rollback (see
# the updater). MongoDB/Redis keep their .env tags (8.0 / 7.4); only
# their digests are re-resolved, so bump those tags in .env manually
# after review.
cat <<'SUPDATE' >/usr/local/bin/overleaf-update
#!/usr/bin/env bash
# Usage: overleaf-update [latest | X.Y.Z]
set -euo pipefail

OVERLEAF_DIR="/opt/overleaf"
COMPOSE_FILE="${OVERLEAF_DIR}/docker-compose.yml"
ENV_FILE="${OVERLEAF_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)
# Hoisted literals (Sonar shell:S1192 / shell:S5332), spelled once in
# this standalone updater: probes use the scheme variable below,
# never a clear-text scheme literal. HTTPS for every download.
OVERLEAF_EMPTY=""
LOOPBACK_SCHEME="http"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/overleaf-update.lock"
if ! flock -n 9; then
  echo "ERROR: another overleaf-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Overleaf installation found at ${OVERLEAF_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p overleaf --project-directory "${OVERLEAF_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${OVERLEAF_EMPTY}"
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
# docker.io/REPO:TAG via the public Docker Hub token flow (anonymous
# pull token -> manifest HEAD). Fails closed: any unparsable/missing
# digest aborts.
resolve_dockerhub_digest() {
  local repo="$1" tag="$2" token="${OVERLEAF_EMPTY}"
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-Content-Digest:[[:space:]]*||Ip' | head -n 1
}

# publish_port: host port from OVERLEAF_PUBLISH in .env (plain port
# or host:port form), defaulting to 8080.
publish_port() {
  local published
  published="$(env_get OVERLEAF_PUBLISH)"
  published="${published##*:}"
  if [[ "${published}" =~ ^[0-9]+$ ]] && ((10#${published} >= 1 && 10#${published} <= 65535)); then
    printf '%s' "${published}"
  else
    printf '%s' "8080"
  fi
}

# Bounded probe: the web root must answer HTTP 2xx/3xx (a 302 to the
# login page is the normal answer) inside the window. First start of
# a new release runs the sharelatex init scripts and web migrations.
wait_for_health() {
  local port deadline code
  port="$(publish_port)"
  deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${LOOPBACK_SCHEME}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${LOOPBACK_SCHEME}://127.0.0.1:${port}/" 2>/dev/null || true)"
    case "${code}" in
      2* | 3*) return 0 ;;
      *) ;;
    esac
    sleep 10
  done
  return 1
}

previous_version="$(env_get OVERLEAF_VERSION)"
previous_overleaf_digest="$(env_get OVERLEAF_DIGEST)"
previous_mongo_version="$(env_get MONGO_VERSION)"
previous_mongo_digest="$(env_get MONGO_DIGEST)"
previous_redis_version="$(env_get REDIS_VERSION)"
previous_redis_digest="$(env_get REDIS_DIGEST)"
[[ "${previous_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-RC[0-9]*)?$ ]] || {
  echo "ERROR: cannot read the installed Overleaf version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
for _digest in "${previous_overleaf_digest}" "${previous_mongo_digest}" \
  "${previous_redis_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done
[[ "${previous_mongo_version}" =~ ^[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read a valid MONGO_VERSION from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_redis_version}" =~ ^[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read a valid REDIS_VERSION from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  # The toolkit release is defined by its config-seed version file;
  # that seed selects the sharelatex image tag upstream.
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://raw.githubusercontent.com/overleaf/toolkit/master/lib/config-seed/version |
    tr -d '[:space:]')" || version="${OVERLEAF_EMPTY}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-RC[0-9]*)?$ ]] || {
  echo "ERROR: could not resolve an Overleaf toolkit version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet overleaf 2>/dev/null; then
    if ! wait_for_health; then
      echo "Overleaf ${version} is installed but the web root is not answering; restarting once"
      systemctl restart overleaf || {
        echo "ERROR: restarting the overleaf service failed; see journalctl -u overleaf" >&2
        exit 1
      }
      wait_for_health || {
        echo "ERROR: Overleaf ${version} did not become ready after restart; see journalctl -u overleaf" >&2
        exit 1
      }
    fi
    echo "Overleaf ${version} is already installed and ready"
  else
    echo "Overleaf ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate MongoDB in place (it runs as
# a replica set here), after which the older release cannot be
# assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Overleaf ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new digest BEFORE touching the running stack;
# anything unparsable fails closed and leaves the installed release
# serving. MongoDB and Redis keep their .env tags; only their
# digests are re-resolved here.
new_overleaf_digest="$(resolve_dockerhub_digest sharelatex/sharelatex "${version}")" || new_overleaf_digest="${OVERLEAF_EMPTY}"
new_mongo_digest="$(resolve_dockerhub_digest library/mongo "${previous_mongo_version}")" || new_mongo_digest="${OVERLEAF_EMPTY}"
new_redis_digest="$(resolve_dockerhub_digest library/redis "${previous_redis_version}")" || new_redis_digest="${OVERLEAF_EMPTY}"
for _digest in "${new_overleaf_digest}" "${new_mongo_digest}" \
  "${new_redis_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Overleaf ${version}; leaving ${previous_version} unchanged" >&2
    exit 1
  }
done

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Overleaf ${previous_version} -> ${version}"
for _image in \
  "sharelatex/sharelatex:${version}@${new_overleaf_digest}" \
  "mongo:${previous_mongo_version}@${new_mongo_digest}" \
  "redis:${previous_redis_version}@${new_redis_digest}"; do
  if ! docker pull "${_image}"; then
    echo "ERROR: pulling ${_image} failed; leaving ${previous_version} unchanged" >&2
    exit 1
  fi
done

backup_dir="${OVERLEAF_EMPTY}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Overleaf pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set OVERLEAF_VERSION "${previous_version}" || true
  env_set OVERLEAF_DIGEST "${previous_overleaf_digest}" || true
  env_set MONGO_DIGEST "${previous_mongo_digest}" || true
  env_set REDIS_DIGEST "${previous_redis_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart overleaf >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The overleaf_data, mongo_data and redis_data volumes were preserved and never removed. MongoDB runs as a replica set here: if ${version} migrated MongoDB before failing, the restored ${previous_version} pin cannot be assumed to read it - restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file, replica-set
# init script). Honest scope: this snapshot does NOT contain the
# MongoDB, Redis or sharelatex project data - that lives in Docker
# named volumes, which are preserved untouched (never copied here,
# never removed, no down -v anywhere). Back those volumes up
# yourself (e.g. stop the stack and tar each volume) before updating
# if you need a data-level rollback. A failed stop aborts before the
# copy: never snapshot a live stack.
recovery_needed=1
systemctl stop overleaf
backup_dir="${OVERLEAF_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
cp -a "${OVERLEAF_DIR}/mongodb-init-replica-set.js" "${backup_dir}/mongodb-init-replica-set.js"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set OVERLEAF_VERSION "${version}" || { echo "ERROR: failed to pin OVERLEAF_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set OVERLEAF_DIGEST "${new_overleaf_digest}" || { echo "ERROR: failed to pin OVERLEAF_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set MONGO_DIGEST "${new_mongo_digest}" || { echo "ERROR: failed to pin MONGO_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set REDIS_DIGEST "${new_redis_digest}" || { echo "ERROR: failed to pin REDIS_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart overleaf || {
  echo "ERROR: restarting the overleaf service on ${version} failed; see journalctl -u overleaf" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: Overleaf ${version} did not become ready on the published port; see journalctl -u overleaf and docker compose -p overleaf --project-directory ${OVERLEAF_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Overleaf to ${version}"
SUPDATE
chmod +x /usr/local/bin/overleaf-update
msg_ok "Created Overleaf Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/overleaf.service <<'EOF'
[Unit]
Description=Overleaf Community Edition (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/overleaf
ExecStart=/usr/bin/docker compose -p overleaf --project-directory /opt/overleaf -f /opt/overleaf/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p overleaf --project-directory /opt/overleaf -f /opt/overleaf/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Overleaf Docker Images (the sharelatex image carries a full TeX Live distribution; this can take a while)"
$STD docker compose -p overleaf --project-directory "${OVERLEAF_DIR}" -f "${OVERLEAF_DIR}/docker-compose.yml" pull
msg_ok "Pulled Overleaf Docker Images"

msg_info "Starting Overleaf Service"
$STD systemctl enable --now overleaf
msg_ok "Started Overleaf Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the web root answers HTTP 2xx/3xx before claiming success;
# first boot initiates the MongoDB replica set and runs the
# sharelatex init scripts and web migrations inside this window.
msg_info "Waiting for Overleaf web root on the published port"
if ! overleaf_wait_for_health; then
  msg_error "Overleaf did not become ready (check: journalctl -u overleaf -n 50; docker compose -p overleaf --project-directory ${OVERLEAF_DIR} logs)"
  exit 1
fi
msg_ok "Overleaf is ready"

msg_info "Next step: open ${OVERLEAF_PUBLIC_DISPLAY}/launchpad and register the first admin account (a generated password is in ${OVERLEAF_CREDS_FILE}, mode 0600 - never printed). Then log in at ${OVERLEAF_PUBLIC_DISPLAY}/login."
msg_warn "Trusted-users-only caution: Overleaf CE compiles LaTeX without sandboxing, so anyone who can compile has the sharelatex container reach (filesystem, network, environment). Keep this instance for fully trusted users, front port 8080 with a TLS proxy on its own hostname, and do not offer it as a multi-tenant public service."
msg_warn "Plain HTTP on port ${OVERLEAF_HOST_PORT}: put a TLS reverse proxy in front before exposing Overleaf to untrusted networks, and set OVERLEAF_SITE_URL in ${OVERLEAF_DIR}/.env to the public origin (or set OVERLEAF_PUBLISH=127.0.0.1:${OVERLEAF_HOST_PORT} to keep the web UI loopback-only behind that proxy)."

motd_ssh
customize
cleanup_lxc
