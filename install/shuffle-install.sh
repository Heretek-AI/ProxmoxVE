#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Shuffle/Shuffle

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

# Shuffle (open-source SOAR: drag-and-drop workflow editor, Go backend,
# integration "apps", and an execution plane that runs each workflow in
# short-lived worker containers) is documented by upstream for
# self-hosting only as the five-service Docker Compose stack in
# docker-compose.yml at release v2.3.0 (re-verified 2026-12-15 against
# the pinned release tarball, SHA-256
# 20bdbde99886fdc4456ea6f13ddffd71ef36bbcb830f3b173e493ae74e2a6a4a,
# tree 473cc335e5fcc663006d8e5ca16af5ee71fefa68): the second nginx
# frontend (shuffle-security), the React frontend (frontend, nginx
# serving on container port 80 and proxying /api/v1 and /api/v2 to the
# backend), the Go backend (backend, container port 5001), the Orborus
# execution agent (orborus), and OpenSearch 3.2.0 (opensearch, mandatory
# - the backend indexes organisations, users and executions there and
# refuses to be useful without it). This installer deploys that same
# stack with Docker Compose inside the LXC. The compose file embedded
# below is upstream v2.3.0's docker-compose.yml with only these
# adaptations:
#   1. every image is pinned by tag AND digest (upstream leaves
#      shuffle-security, shuffle-frontend, shuffle-backend, orborus and
#      the worker image floating on :latest; the versioned images take
#      their tag/digest from .env so the updater can bump and roll
#      back the pin without editing the compose file - see the pinned
#      digests below, resolved live from GHCR at install time);
#   2. only the frontend is published to the host, on host port 5001
#      (container port 80) - upstream's default host port is 3001. The
#      backend (5001), shuffle-security (3002/3444 plus the frontend
#      HTTPS port 3443) and OpenSearch (9200, published on all host
#      interfaces upstream) publish no host ports at all: they stay on
#      the private Compose network and are reached by container DNS
#      (shuffle-backend:5001, shuffle-opensearch:9200), exactly the
#      wiring upstream's .env sample assumes. The bundled HTTPS
#      certificates are upstream's localhost pair; terminate TLS in a
#      reverse proxy in front of port 5001 instead of publishing 3443;
#   3. SHUFFLE_OPENSEARCH_PASSWORD and SHUFFLE_ENCRYPTION_MODIFIER are
#      generated per install (never committed, never printed) into
#      /opt/shuffle/.env (mode 0600) instead of upstream sample's
#      well-known StrongShufflePassword321! value - the OpenSearch one
#      is also the initial admin password OpenSearch applies on first
#      creation of its data directory;
#   4. the data locations are absolute paths under /opt/shuffle
#      (shuffle-database owned by uid 1000, shuffle-apps, shuffle-files)
#      instead of upstream's relative ./shuffle-* bind mounts, and the
#      shuffle-security service drops upstream's build: . stanza (the
#      pinned tree contains no root Dockerfile; only the prebuilt image
#      works);
#   5. SHUFFLE_WORKER_IMAGE is pinned to the release tag and digest, so
#      Orborus deploys the reviewed worker image per execution instead
#      of floating :latest. (The backend still downloads the python-apps
#      library and builds app images through the Docker API on first
#      start - that is upstream behaviour this installer neither pins
#      nor suppresses; the built images are local Docker images.)
# There is no trimmed variant: without OpenSearch the backend does not
# initialise, and without Orborus workflows can be edited but never
# executed ("To actually execute workflows, also start Orborus" -
# upstream install guide).
#
# PRIVILEGE POSTURE, honestly: this is upstream-required privileged
# operation, never sandboxed. The backend mounts /var/run/docker.sock
# to build app images, Orborus mounts the same socket, runs with
# seccomp:unconfined and deploys a worker container per execution, and
# Docker itself plus OpenSearch's memlock ulimits and
# bootstrap.memory_lock=true need capabilities an unprivileged LXC
# cannot grant - hence the privileged LXC in ct/shuffle.sh (same
# precedent as ct/greenbone.sh). Anyone who controls a workflow in
# Shuffle effectively controls this container's Docker daemon. Only
# run it where that trust level is acceptable.
#
# Host requirement that no container can grant itself: OpenSearch
# needs vm.max_map_count >= 262144, a host kernel setting shared with
# the Proxmox host. The installer tries to raise it from inside this
# privileged LXC and stops loudly if the host value is too low (run
# sysctl -w vm.max_map_count=262144 on the Proxmox host, persist it in
# /etc/sysctl.d/, and re-create). Upstream also advises swapoff for
# OpenSearch performance; that applies to the host or a VM, never to
# this container (the kernel and its swap are the host's), so this
# installer deliberately does not touch swap.
#
# License caution, honestly: Shuffle itself is AGPL-3.0. Orborus ships
# from the separate Shuffle/orborus repository, which contains no
# LICENSE file at its assessed release; this installer runs upstream's
# own published images unmodified inside your own LXC for your own
# use and redistributes nothing.
SHUFFLE_DIR="/opt/shuffle"

# Pinned to Shuffle v2.3.0 (the newest upstream release at the time of
# writing; re-verified 2026-12-15). Upstream publishes version tags
# without the leading v (2.3.0) for the frontend, backend, orborus and
# worker images; shuffle-security has no version tag upstream at all
# (only latest - its digest below was resolved live from GHCR, and
# shuffle-update re-resolves that latest digest loudly on every
# version move). OpenSearch is pinned by its upstream version tag
# 3.2.0 plus digest, as a literal in the compose file. Re-verify every
# digest before bumping:
#   ghcr.io/shuffle/shuffle-frontend:2.3.0,
#   ghcr.io/shuffle/shuffle-backend:2.3.0,
#   ghcr.io/shuffle/shuffle-orborus:2.3.0,
#   ghcr.io/shuffle/shuffle-worker:2.3.0 (GHCR);
#   ghcr.io/shuffle/shuffle-security:latest (GHCR, digest only);
#   opensearchproject/opensearch:3.2.0 (Docker Hub).
SHUFFLE_VERSION="2.3.0"
FRONTEND_PINNED_DIGEST="sha256:4e4f8ea92cf6f4de3992e1f5ca8a684a28b23e1fb1645d5c0d1f5ac2ca6d0e3f"
BACKEND_PINNED_DIGEST="sha256:b50f8bf9e1a1bd0966ffa5b4bee8620bfe8c7ad87d18abe4fb085b56b41982f4"
ORBORUS_PINNED_DIGEST="sha256:bc935642f6daf76ed4c1a05149c359d75d9c5efa361dd9221f49d394fabff178"
WORKER_PINNED_DIGEST="sha256:e2c05d3174582b9102358e721de38c0081089316cc361700db4f20fbc423c460"
SECURITY_PINNED_DIGEST="sha256:c67654499131470de2b6a46666fb6c68109e2601ab5674446fd5907228ea5673"

# Bounded probe: the published frontend root must answer HTTP 200 and
# the backend health-ish endpoint the frontend proxies must answer
# too (GET /api/v1/checkusers, the endpoint upstream's troubleshooting
# uses against the backend - here reached through the frontend nginx
# on the published port, so one probe covers frontend, backend and,
# indirectly, the OpenSearch initialisation the backend waits for).
# First boot initialises OpenSearch indices and starts the backend's
# background app download/build, so this window is generous; the app
# building itself continues in the background after readiness.
shuffle_wait_for_health() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if curl -fsSL --connect-timeout 2 --max-time 5 http://127.0.0.1:5001/ >/dev/null 2>&1 &&
      curl -fsSL --connect-timeout 2 --max-time 5 http://127.0.0.1:5001/api/v1/checkusers >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  procps
msg_ok "Installed Dependencies"

# --- OpenSearch host kernel requirement --------------------------------------
# vm.max_map_count is a host-wide kernel setting. Try to raise it from
# inside this privileged LXC; if the host value stays below 262144,
# OpenSearch will fail its bootstrap memory-lock checks, so stop now
# with the exact host command instead of deploying a stack that can
# only crash-loop.
shuffle_map_count="$(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
if ! [[ "${shuffle_map_count}" =~ ^[0-9]+$ ]]; then
  shuffle_map_count=0
fi
if ((shuffle_map_count < 262144)); then
  msg_warn "vm.max_map_count is ${shuffle_map_count} (< 262144) which OpenSearch requires; trying to raise it from inside this privileged LXC"
  sysctl -w vm.max_map_count=262144 >/dev/null 2>&1 ||
    printf '%s\n' "262144" >/proc/sys/vm/max_map_count 2>/dev/null || true
  shuffle_map_count="$(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  if ! [[ "${shuffle_map_count}" =~ ^[0-9]+$ ]]; then
    shuffle_map_count=0
  fi
fi
if ((shuffle_map_count < 262144)); then
  msg_error "vm.max_map_count is ${shuffle_map_count} and could not be raised from inside the container - OpenSearch requires >= 262144. Run 'sysctl -w vm.max_map_count=262144' on the Proxmox host (persist it in /etc/sysctl.d/, e.g. 99-shuffle.conf) and re-create this container. This is a host kernel setting no LXC can grant itself; use a VM if the host value cannot be changed."
  exit 1
fi
msg_ok "vm.max_map_count is ${shuffle_map_count} (OpenSearch requirement met)"

# --- Shuffle version input ----------------------------------------------------
# var_shuffle_version is exported by ct/shuffle.sh so it reaches this
# script through lxc-attach. The initial install always installs the
# pinned release above (its digests are recorded here and verified);
# a non-empty var_shuffle_version is recorded below as the pending
# target in /opt/shuffle/pending-version, so a later /usr/bin/update
# in a fresh guest shell moves to that exact release instead of
# silently substituting "latest" (shuffle-update resolves that
# release and its digests live, and clears the recorded target only
# after it installs or verifies that version or a newer one). The operator can
# also apply it directly after install with
# /usr/local/bin/shuffle-update X.Y.Z. A malformed value fails the
# install here instead of failing obscurely at update time.
SHUFFLE_REQUESTED=""
if [[ -n "${var_shuffle_version:-}" && "${var_shuffle_version}" != "latest" ]]; then
  SHUFFLE_REQUESTED="${var_shuffle_version#v}"
  if [[ ! "${SHUFFLE_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid var_shuffle_version: ${var_shuffle_version} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "var_shuffle_version=${var_shuffle_version} is recorded as the pending Shuffle target; this install always deploys the pinned Shuffle ${SHUFFLE_VERSION}, then move to ${SHUFFLE_REQUESTED} with /usr/local/bin/shuffle-update ${SHUFFLE_REQUESTED} (or /usr/bin/update, which reads the recorded target). The recorded target is cleared only after that update succeeds"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker. Docker runs
# inside this privileged LXC; no host Docker socket is passed through
# from the Proxmox host - services mount this container's own socket.
setup_docker

msg_info "Installing Shuffle ${SHUFFLE_VERSION}"
install -d -m 0755 "${SHUFFLE_DIR}" "${SHUFFLE_DIR}/shuffle-apps" \
  "${SHUFFLE_DIR}/shuffle-files" "${SHUFFLE_DIR}/backups"
install -d -m 0755 -o 1000 -g 1000 "${SHUFFLE_DIR}/shuffle-database"

# Record (or, on a reinstall without a requested version, clear) the
# pending Shuffle target validated above. update_script reads this
# file when var_shuffle_version is empty in a fresh guest shell, and
# shuffle-update clears it only after installing or verifying that
# version or a newer one, so a failed update keeps the target for a retry.
if [[ -n "${SHUFFLE_REQUESTED}" ]]; then
  printf '%s\n' "${SHUFFLE_REQUESTED}" >"${SHUFFLE_DIR}/pending-version"
else
  rm -f "${SHUFFLE_DIR}/pending-version"
fi

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: SHUFFLE_OPENSEARCH_PASSWORD is the OpenSearch initial
# admin password and the credential the backend uses against
# OpenSearch; SHUFFLE_ENCRYPTION_MODIFIER encrypts every app
# authentication ("If this key is lost or changed, you will have to
# reauthenticate all apps" - upstream). Generate fresh high-entropy
# values per install; never commit, never reuse upstream's sample
# password. The OpenSearch password carries an upper, lower, digit
# and symbol character because OpenSearch enforces that complexity
# class for its initial admin password. Changing the password after
# the data directory was first created does NOT change the actual
# admin password (OpenSearch applies it only on first init) and would
# desync the backend, and rotating the encryption modifier forces
# re-authentication of every app - so an existing .env is preserved
# verbatim on reinstall and only chmodded. The file is written under
# a restrictive umask so it is never briefly world-readable.
if [[ ! -e "${SHUFFLE_DIR}/.env" ]]; then
  shuffle_encryption_modifier="$(openssl rand -hex 32)"
  shuffle_opensearch_password="$(openssl rand -hex 16)Aa1!"
  [[ "${shuffle_encryption_modifier}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the Shuffle encryption modifier"
    exit 1
  }
  [[ "${shuffle_opensearch_password}" == *Aa1! && "${#shuffle_opensearch_password}" -eq 36 ]] || {
    msg_error "Failed to generate the Shuffle OpenSearch password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${SHUFFLE_DIR}/.env"
# Shuffle runtime configuration (upstream v2.3.0 .env shape, adapted -
# see install script header). Secrets below are generated per install;
# keep this file mode 0600 and back it up somewhere safe together with
# the shuffle-database directory - SHUFFLE_ENCRYPTION_MODIFIER cannot
# be recovered.
SHUFFLE_VERSION=${SHUFFLE_VERSION}
FRONTEND_DIGEST=${FRONTEND_PINNED_DIGEST}
BACKEND_DIGEST=${BACKEND_PINNED_DIGEST}
ORBORUS_DIGEST=${ORBORUS_PINNED_DIGEST}
WORKER_DIGEST=${WORKER_PINNED_DIGEST}
SECURITY_DIGEST=${SECURITY_PINNED_DIGEST}
SHUFFLE_SECURITY_TAG=latest

# Secrets pertaining to the system (generated; do not commit)
SHUFFLE_ENCRYPTION_MODIFIER=${shuffle_encryption_modifier}
SHUFFLE_OPENSEARCH_PASSWORD=${shuffle_opensearch_password}
OPENSEARCH_INITIAL_ADMIN_PASSWORD=${shuffle_opensearch_password}

ENVIRONMENT_NAME=Shuffle
LIQUID_SANITIZE_INPUT=true
SHUFFLE_APP_DOWNLOAD_LOCATION=https://github.com/shuffle/python-apps
SHUFFLE_APP_FORCE_UPDATE=false
SHUFFLE_DEFAULT_USERNAME=
SHUFFLE_DEFAULT_PASSWORD=
SHUFFLE_DEFAULT_APIKEY=
SHUFFLE_APP_HOTLOAD_FOLDER=/shuffle-apps
SHUFFLE_APP_HOTLOAD_LOCATION=${SHUFFLE_DIR}/shuffle-apps
SHUFFLE_FILE_LOCATION=${SHUFFLE_DIR}/shuffle-files
BASE_URL=http://shuffle-backend:5001
BACKEND_HOSTNAME=shuffle-backend
BACKEND_PORT=5001
DOCKER_API_VERSION=1.44
# Address Orborus workers call the backend at. shuffle-backend is the
# upstream Compose-network default; if your workers deploy onto a
# different network and cannot resolve it, set an address reachable
# from the worker containers here and restart shuffle.
OUTER_HOSTNAME=shuffle-backend
DB_LOCATION=${SHUFFLE_DIR}/shuffle-database
HTTP_PROXY=
HTTPS_PROXY=
SHUFFLE_PASS_WORKER_PROXY=TRUE
SHUFFLE_PASS_APP_PROXY=TRUE
SHUFFLE_INTERNAL_HTTP_PROXY=noproxy
SHUFFLE_INTERNAL_HTTPS_PROXY=noproxy
TZ=Europe/Amsterdam
SHUFFLE_BASE_IMAGE_REPOSITORY=frikky
SHUFFLE_USE_GCHR_OVERRIDE_FOR_AUTODEPLOY=true
SHUFFLE_CONTAINER_AUTO_CLEANUP=true
SHUFFLE_ORBORUS_EXECUTION_CONCURRENCY=5
SHUFFLE_ELASTIC=true
SHUFFLE_LOGS_DISABLED=true
SHUFFLE_CHAT_DISABLED=false
SHUFFLE_OPENSEARCH_URL=https://shuffle-opensearch:9200
SHUFFLE_OPENSEARCH_USERNAME=admin
SHUFFLE_OPENSEARCH_SKIPSSL_VERIFY=true
SHUFFLE_SKIPSSL_VERIFY=true
IS_KUBERNETES=false
EOF
  )
  chmod 0600 "${SHUFFLE_DIR}/.env"
fi
chmod 0600 "${SHUFFLE_DIR}/.env"
msg_ok "Created Shuffle Config"

# The full upstream v2.3.0 stack (see the header comment for the
# adaptations). State lives in the three bind directories under
# /opt/shuffle (shuffle-database for OpenSearch, shuffle-apps and
# shuffle-files for the backend) exactly as upstream's layout intends;
# they are created above and are never removed by this installer or
# the updater.
cat >"${SHUFFLE_DIR}/docker-compose.yml" <<'EOF'
# Shuffle self-hosted stack (upstream docker-compose.yml at v2.3.0,
# with every image digest-pinned and only the frontend published -
# see install script header).
services:
  shuffle-security:
    # Upstream declares build: . here, but the pinned tree has no root
    # Dockerfile; only the prebuilt image works.
    image: ghcr.io/shuffle/shuffle-security:${SHUFFLE_SECURITY_TAG:-latest}@${SECURITY_DIGEST}
    container_name: shuffle-security
    hostname: shuffle-security
    # No published ports (upstream 3002/3444 unpublished): reached
    # only inside the Compose network.
    networks:
      - shuffle
    environment:
      # Hostname (or container name) of the Shuffle backend service.
      # Resolved at container start by envsubst into nginx.conf for /api/v1 + /api/v2 proxying.
      - BACKEND_HOSTNAME=${BACKEND_HOSTNAME:-shuffle-backend}
      - SHUFFLE_CORE_URL=${SHUFFLE_CORE_URL:-}
      - SHUFFLE_SECURITY_URL=${SHUFFLE_SECURITY_URL:-}
      - SHUFFLE_API_URL=${SHUFFLE_API_URL:-}
    restart: unless-stopped
    depends_on:
      - backend

  frontend:
    image: ghcr.io/shuffle/shuffle-frontend:${SHUFFLE_VERSION}@${FRONTEND_DIGEST}
    container_name: shuffle-frontend
    hostname: shuffle-frontend
    # The only LAN-facing port of the stack (upstream host default 3001
    # remapped to the fixed host port 5001 here). HTTPS 3443 is not
    # published; terminate TLS in a reverse proxy in front of this port.
    ports:
      - '5001:80'
    networks:
      - shuffle
    environment:
      - BACKEND_HOSTNAME=${BACKEND_HOSTNAME:-shuffle-backend}
    restart: unless-stopped
    depends_on:
      - backend

  backend:
    image: ghcr.io/shuffle/shuffle-backend:${SHUFFLE_VERSION}@${BACKEND_DIGEST}
    container_name: shuffle-backend
    hostname: ${BACKEND_HOSTNAME:-shuffle-backend}
    # No published ports (upstream 5001 is debugging-only there): the
    # frontend nginx proxies /api/v1 and /api/v2 to shuffle-backend
    # :5001 inside the Compose network, and Orborus workers reach it
    # by container DNS.
    networks:
      - shuffle
    volumes:
      # Upstream-required privileged operation: the backend builds app
      # images through the Docker API. This is this container's own
      # Docker socket, never the Proxmox host's.
      - /var/run/docker.sock:/var/run/docker.sock
      - ${SHUFFLE_APP_HOTLOAD_LOCATION}:/shuffle-apps:z
      - ${SHUFFLE_FILE_LOCATION}:/shuffle-files:z
    env_file: .env
    environment:
      - SHUFFLE_APP_HOTLOAD_FOLDER=/shuffle-apps
      - SHUFFLE_FILE_LOCATION=/shuffle-files
    restart: unless-stopped

  orborus:
    image: ghcr.io/shuffle/shuffle-orborus:${SHUFFLE_VERSION}@${ORBORUS_DIGEST}
    container_name: shuffle-orborus
    hostname: shuffle-orborus
    networks:
      - shuffle
    volumes:
      # Upstream-required privileged operation: Orborus deploys one
      # worker container per workflow execution through this socket.
      - /var/run/docker.sock:/var/run/docker.sock
    environment:
      - SHUFFLE_APP_SDK_TIMEOUT=300
      - ENVIRONMENT_NAME=Shuffle
      - ORG_ID=Shuffle
      - BASE_URL=http://${OUTER_HOSTNAME:-shuffle-backend}:5001
      - DOCKER_API_VERSION=1.44
      - HTTP_PROXY=${HTTP_PROXY:-}
      - HTTPS_PROXY=${HTTPS_PROXY:-}
      - SHUFFLE_PASS_WORKER_PROXY=${SHUFFLE_PASS_WORKER_PROXY:-TRUE}
      - SHUFFLE_PASS_APP_PROXY=${SHUFFLE_PASS_APP_PROXY:-TRUE}
      - SHUFFLE_STATS_DISABLED=true
      - SHUFFLE_LOGS_DISABLED=true
      - SHUFFLE_SWARM_CONFIG=run
      - CLEANUP=false
      # Pinned by release digest instead of upstream's floating
      # ghcr.io/shuffle/shuffle-worker:latest.
      - SHUFFLE_WORKER_IMAGE=ghcr.io/shuffle/shuffle-worker:${SHUFFLE_VERSION}@${WORKER_DIGEST}
    env_file: .env
    restart: unless-stopped
    # Upstream-required, kept verbatim and never described as sandboxed.
    security_opt:
      - seccomp:unconfined

  opensearch:
    image: opensearchproject/opensearch:3.2.0@sha256:23297b8d8545e129dd58c254ed08d786dc552410ba772983ad2af31048d2f04b
    hostname: shuffle-opensearch
    container_name: shuffle-opensearch
    environment:
      - "OPENSEARCH_JAVA_OPTS=-Xms3072m -Xmx3072m" # minimum and maximum Java heap size, recommend setting both to 50% of system RAM
      - bootstrap.memory_lock=true
      - DISABLE_PERFORMANCE_ANALYZER_AGENT_CLI=true
      - cluster.initial_master_nodes=shuffle-opensearch
      - cluster.routing.allocation.disk.threshold_enabled=false
      - cluster.name=shuffle-cluster
      - node.name=shuffle-opensearch
      - node.store.allow_mmap=false
      - discovery.seed_hosts=shuffle-opensearch
      # Applied only when the data directory is first created; later
      # changes to SHUFFLE_OPENSEARCH_PASSWORD in .env desync the
      # backend from the actual admin password.
      - OPENSEARCH_INITIAL_ADMIN_PASSWORD=${SHUFFLE_OPENSEARCH_PASSWORD:?is required. Set it in .env to a strong generated value at install time.}
    ulimits:
      memlock:
        soft: -1
        hard: -1
      nofile:
        soft: 65536
        hard: 65536
    volumes:
      - shuffle-database:/usr/share/opensearch/data:z
    # No published ports (upstream 9200 on all host interfaces removed):
    # the backend reaches it as https://shuffle-opensearch:9200 inside
    # the Compose network.
    networks:
      - shuffle
    restart: unless-stopped

volumes:
  shuffle-database:
    driver: local
    driver_opts:
      type: none
      device: ${DB_LOCATION}
      o: bind

networks:
  shuffle:
    driver: bridge
EOF
chmod 0644 "${SHUFFLE_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by shuffle-update).
for _digest in "${FRONTEND_PINNED_DIGEST}" "${BACKEND_PINNED_DIGEST}" \
  "${ORBORUS_PINNED_DIGEST}" "${WORKER_PINNED_DIGEST}" \
  "${SECURITY_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${SHUFFLE_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Shuffle ${SHUFFLE_VERSION} configuration"

msg_info "Creating Shuffle Updater"
# shuffle-update is the one path install and /usr/bin/update share:
# it resolves the target Shuffle release and every versioned image
# digest (GHCR for frontend/backend/orborus/worker; the security
# image has no upstream version tag, so its latest digest is
# re-resolved with a warning), pulls the new images BEFORE touching
# the running stack, stops it, snapshots .env/docker-compose.yml,
# moves only the version/digest pins in .env, and restarts the stack,
# verifying frontend root and backend checkusers afterwards. On
# failure after the pin moved, the previous pin is restored and the
# stack is brought back best-effort.
# The bind directories (shuffle-database, shuffle-apps, shuffle-files)
# are never copied, removed or auto-restored: the new release writes
# OpenSearch indices on first start, so a migrated index set cannot be
# assumed readable by the older release - the config snapshot is not
# a data rollback (see the updater).
# The static OpenSearch pin (3.2.0) is deliberately not moved here;
# bump it in docker-compose.yml manually after review.
cat <<'SUPDATE' >/usr/local/bin/shuffle-update
#!/usr/bin/env bash
# Usage: shuffle-update [latest | [v]X.Y.Z]
set -euo pipefail

SHUFFLE_DIR="/opt/shuffle"
COMPOSE_FILE="${SHUFFLE_DIR}/docker-compose.yml"
ENV_FILE="${SHUFFLE_DIR}/.env"
PENDING_VERSION_FILE="${SHUFFLE_DIR}/pending-version"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/shuffle-update.lock"
if ! flock -n 9; then
  echo "ERROR: another shuffle-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Shuffle installation found at ${SHUFFLE_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p shuffle --project-directory "${SHUFFLE_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: effective "KEY=value" of the pin file, value unquoted.
# Compose .env semantics: leading whitespace and an optional
# "export" prefix are accepted, and the LAST assignment of a key
# wins, so this reads exactly the value Compose would use.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=" "${ENV_FILE}" | tail -n 1)" || line=""
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# clear_pending_version_if_satisfied VERSION: remove the recorded
# pending target only once an update has installed or verified that
# version or a newer one (an explicit newer update supersedes a
# recorded target), so a failed update keeps it for a retry.
clear_pending_version_if_satisfied() {
  local pending=""
  [[ -f "${PENDING_VERSION_FILE}" ]] || return 0
  pending="$(tr -d '[:space:]' <"${PENDING_VERSION_FILE}" 2>/dev/null)" || pending=""
  if [[ "$(printf '%s\n%s\n' "${pending}" "$1" | sort -V | tail -n 1)" == "$1" ]]; then
    rm -f "${PENDING_VERSION_FILE}"
  fi
}

# env_set_pins VERSION FRONTEND_DIGEST BACKEND_DIGEST ORBORUS_DIGEST
# WORKER_DIGEST SECURITY_DIGEST: rewrite all six managed pins in one
# same-directory temp file and replace .env once, so a reader (the
# next service start) only ever sees the complete previous pin set
# or the complete new one, never a mixture. The first assignment of
# each managed key (plain, indented or exported) is normalized to
# KEY=value, later assignments of the same key are dropped, missing
# keys are appended, and every other line is preserved verbatim;
# permissions of .env are preserved. Callers validate every value
# (version tag or sha256 digest) before calling, so no value can
# break out of its assignment. The staged file is checked to carry
# exactly the six new assignments before the single mv.
env_set_pins() {
  local tmp line key expected
  local version="$1" frontend_digest="$2" backend_digest="$3"
  local orborus_digest="$4" worker_digest="$5" security_digest="$6"
  local seen_version=0 seen_frontend=0 seen_backend=0 seen_orborus=0
  local seen_worker=0 seen_security=0
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  {
    while IFS= read -r line || [[ -n "${line}" ]]; do
      key=""
      if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*= ]]; then
        key="${BASH_REMATCH[2]}"
      fi
      case "${key}" in
        SHUFFLE_VERSION)
          if [[ "${seen_version}" == "0" ]]; then
            printf 'SHUFFLE_VERSION=%s\n' "${version}"
            seen_version=1
          fi
          ;;
        FRONTEND_DIGEST)
          if [[ "${seen_frontend}" == "0" ]]; then
            printf 'FRONTEND_DIGEST=%s\n' "${frontend_digest}"
            seen_frontend=1
          fi
          ;;
        BACKEND_DIGEST)
          if [[ "${seen_backend}" == "0" ]]; then
            printf 'BACKEND_DIGEST=%s\n' "${backend_digest}"
            seen_backend=1
          fi
          ;;
        ORBORUS_DIGEST)
          if [[ "${seen_orborus}" == "0" ]]; then
            printf 'ORBORUS_DIGEST=%s\n' "${orborus_digest}"
            seen_orborus=1
          fi
          ;;
        WORKER_DIGEST)
          if [[ "${seen_worker}" == "0" ]]; then
            printf 'WORKER_DIGEST=%s\n' "${worker_digest}"
            seen_worker=1
          fi
          ;;
        SECURITY_DIGEST)
          if [[ "${seen_security}" == "0" ]]; then
            printf 'SECURITY_DIGEST=%s\n' "${security_digest}"
            seen_security=1
          fi
          ;;
        *) printf '%s\n' "${line}" ;;
      esac
    done <"${ENV_FILE}"
    if [[ "${seen_version}" != "1" ]]; then printf 'SHUFFLE_VERSION=%s\n' "${version}"; fi
    if [[ "${seen_frontend}" != "1" ]]; then printf 'FRONTEND_DIGEST=%s\n' "${frontend_digest}"; fi
    if [[ "${seen_backend}" != "1" ]]; then printf 'BACKEND_DIGEST=%s\n' "${backend_digest}"; fi
    if [[ "${seen_orborus}" != "1" ]]; then printf 'ORBORUS_DIGEST=%s\n' "${orborus_digest}"; fi
    if [[ "${seen_worker}" != "1" ]]; then printf 'WORKER_DIGEST=%s\n' "${worker_digest}"; fi
    if [[ "${seen_security}" != "1" ]]; then printf 'SECURITY_DIGEST=%s\n' "${security_digest}"; fi
  } >"${tmp}" || {
    rm -f "${tmp}"
    return 1
  }
  for expected in "SHUFFLE_VERSION=${version}" "FRONTEND_DIGEST=${frontend_digest}" \
    "BACKEND_DIGEST=${backend_digest}" "ORBORUS_DIGEST=${orborus_digest}" \
    "WORKER_DIGEST=${worker_digest}" "SECURITY_DIGEST=${security_digest}"; do
    key="${expected%%=*}"
    if [[ "$(grep -Ec "^[[:space:]]*(export[[:space:]]+)?${key}=${expected#*=}$" "${tmp}")" != "1" ]]; then
      rm -f "${tmp}"
      return 1
    fi
  done
  chmod --reference="${ENV_FILE}" "${tmp}" || {
    rm -f "${tmp}"
    return 1
  }
  mv -f "${tmp}" "${ENV_FILE}"
}

# resolve_ghcr_digest REPO TAG: manifest digest of
# ghcr.io/REPO:TAG via the public GHCR token flow (anonymous pull
# token -> manifest HEAD). Fails closed: any unparsable/missing
# digest aborts.
resolve_ghcr_digest() {
  local repo="$1" tag="$2" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}'
}

# Bounded probe: frontend root plus the backend checkusers endpoint
# through the frontend proxy must both answer HTTP 200 (the published
# port is the frontend on host 5001).
wait_for_health() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if curl -fsSL --connect-timeout 2 --max-time 5 http://127.0.0.1:5001/ >/dev/null 2>&1 &&
      curl -fsSL --connect-timeout 2 --max-time 5 http://127.0.0.1:5001/api/v1/checkusers >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_version="$(env_get SHUFFLE_VERSION)"
previous_frontend_digest="$(env_get FRONTEND_DIGEST)"
previous_backend_digest="$(env_get BACKEND_DIGEST)"
previous_orborus_digest="$(env_get ORBORUS_DIGEST)"
previous_worker_digest="$(env_get WORKER_DIGEST)"
previous_security_digest="$(env_get SECURITY_DIGEST)"
[[ "${previous_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Shuffle version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
for _digest in "${previous_frontend_digest}" "${previous_backend_digest}" \
  "${previous_orborus_digest}" "${previous_worker_digest}" \
  "${previous_security_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://api.github.com/repos/Shuffle/Shuffle/releases/latest |
    jq -r '.tag_name // empty')" || version=""
fi
# Upstream release tags carry a leading v (v2.3.0); image tags do not
# (2.3.0). Strip one optional leading v and validate what remains.
version="${version#v}"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Shuffle release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only a failed or active-but-unhealthy stack is
  # restarted once here. A failed unit is not a deliberate stop:
  # "is-active" is false for both inactive and failed, so the failed
  # state is checked explicitly first and must recover and pass the
  # readiness probe, otherwise this run fails instead of reporting
  # success for a service that is still down.
  if systemctl is-failed --quiet shuffle 2>/dev/null; then
    echo "Shuffle ${version} is installed but the shuffle service is failed; restarting once"
    systemctl restart shuffle || {
      echo "ERROR: restarting the failed shuffle service failed; see journalctl -u shuffle" >&2
      exit 1
    }
    wait_for_health || {
      echo "ERROR: Shuffle ${version} did not become ready after restarting the failed service; see journalctl -u shuffle" >&2
      exit 1
    }
    echo "Shuffle ${version} is already installed and ready"
  elif systemctl is-active --quiet shuffle 2>/dev/null; then
    if ! wait_for_health; then
      echo "Shuffle ${version} is installed but the frontend/backend probe is not answering; restarting once"
      systemctl restart shuffle || {
        echo "ERROR: restarting the shuffle service failed; see journalctl -u shuffle" >&2
        exit 1
      }
      wait_for_health || {
        echo "ERROR: Shuffle ${version} did not become ready after restart; see journalctl -u shuffle" >&2
        exit 1
      }
    fi
    echo "Shuffle ${version} is already installed and ready"
  else
    echo "Shuffle ${version} is already installed (service intentionally stopped; not started)"
  fi
  clear_pending_version_if_satisfied "${version}"
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may write OpenSearch indices in place,
# after which the older release cannot be assumed to read them.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Shuffle ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new digest BEFORE touching the running stack;
# anything unparsable fails closed and leaves the installed release
# serving. Upstream publishes no version tag for the shuffle-security
# image (only latest), so that one digest is re-resolved from latest
# with a loud warning - it is the one pin that can move independently
# of the release version.
new_frontend_digest="$(resolve_ghcr_digest shuffle/shuffle-frontend "${version}")" || new_frontend_digest=""
new_backend_digest="$(resolve_ghcr_digest shuffle/shuffle-backend "${version}")" || new_backend_digest=""
new_orborus_digest="$(resolve_ghcr_digest shuffle/shuffle-orborus "${version}")" || new_orborus_digest=""
new_worker_digest="$(resolve_ghcr_digest shuffle/shuffle-worker "${version}")" || new_worker_digest=""
new_security_digest="$(resolve_ghcr_digest shuffle/shuffle-security latest)" || new_security_digest=""
if [[ ! "${new_security_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: could not resolve a valid shuffle-security digest from its latest tag; leaving ${previous_version} unchanged" >&2
  exit 1
fi
echo "WARNING: shuffle/shuffle-security has no upstream version tag; pinning its re-resolved latest digest (${new_security_digest}) for Shuffle ${version}" >&2
for _digest in "${new_frontend_digest}" "${new_backend_digest}" \
  "${new_orborus_digest}" "${new_worker_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Shuffle ${version}; leaving ${previous_version} unchanged" >&2
    exit 1
  }
done

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched. The
# worker image is pulled too, so Orborus executions use the pinned
# local image instead of pulling at execution time.
echo "Updating Shuffle ${previous_version} -> ${version}"
for _image in \
  "ghcr.io/shuffle/shuffle-frontend:${version}@${new_frontend_digest}" \
  "ghcr.io/shuffle/shuffle-backend:${version}@${new_backend_digest}" \
  "ghcr.io/shuffle/shuffle-orborus:${version}@${new_orborus_digest}" \
  "ghcr.io/shuffle/shuffle-worker:${version}@${new_worker_digest}" \
  "ghcr.io/shuffle/shuffle-security:latest@${new_security_digest}"; do
  if ! docker pull "${_image}"; then
    echo "ERROR: pulling ${_image} failed; leaving ${previous_version} unchanged" >&2
    exit 1
  fi
done

backup_dir=""
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Shuffle pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old
  # images, again as one complete pin set replaced in a single mv.
  env_set_pins "${previous_version}" "${previous_frontend_digest}" \
    "${previous_backend_digest}" "${previous_orborus_digest}" \
    "${previous_worker_digest}" "${previous_security_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart shuffle >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The shuffle-database, shuffle-apps and shuffle-files directories were preserved and never removed. If ${version} wrote OpenSearch indices before failing, the restored ${previous_version} pin cannot be assumed to read them: restore those directories from your own pre-update backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can write indices: stop the stack,
# then copy the config files (.env, compose file). Honest scope: this
# snapshot does NOT contain the OpenSearch, apps or files data - that
# lives in the bind directories under /opt/shuffle, which are
# preserved untouched (never copied here, never removed, no down -v
# anywhere). Back those directories up yourself before updating if
# you need a data-level rollback. A failed stop aborts before the
# copy: never snapshot a live stack.
recovery_needed=1
systemctl stop shuffle
backup_dir="${SHUFFLE_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (data directories preserved, not copied)"

# Move only the pins, all six together in one staged replacement.
# Secrets in .env are never rewritten by env_set_pins.
env_set_pins "${version}" "${new_frontend_digest}" "${new_backend_digest}" \
  "${new_orborus_digest}" "${new_worker_digest}" "${new_security_digest}" || {
  echo "ERROR: failed to pin Shuffle ${version} in ${ENV_FILE}" >&2
  exit 1
}

systemctl restart shuffle || {
  echo "ERROR: restarting the shuffle service on ${version} failed; see journalctl -u shuffle" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: Shuffle ${version} did not become ready on port 5001; see journalctl -u shuffle and docker compose -p shuffle --project-directory ${SHUFFLE_DIR} logs" >&2
  exit 1
}

trap - EXIT
clear_pending_version_if_satisfied "${version}"
echo "Updated Shuffle to ${version}"
SUPDATE
chmod +x /usr/local/bin/shuffle-update
msg_ok "Created Shuffle Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/shuffle.service <<'EOF'
[Unit]
Description=Shuffle SOAR platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/shuffle
ExecStart=/usr/bin/docker compose -p shuffle --project-directory /opt/shuffle -f /opt/shuffle/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p shuffle --project-directory /opt/shuffle -f /opt/shuffle/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Shuffle Docker Images"
$STD docker compose -p shuffle --project-directory "${SHUFFLE_DIR}" -f "${SHUFFLE_DIR}/docker-compose.yml" pull
msg_ok "Pulled Shuffle Docker Images"

msg_info "Starting Shuffle Service"
$STD systemctl enable --now shuffle
msg_ok "Started Shuffle Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the frontend root and the proxied backend endpoint answer
# before claiming success; first boot initialises OpenSearch indices
# inside this window, and the backend app download/build continues in
# the background after it.
msg_info "Waiting for Shuffle frontend and backend on port 5001"
if ! shuffle_wait_for_health; then
  msg_error "Shuffle did not become ready on port 5001 (check: journalctl -u shuffle -n 50; docker compose -p shuffle --project-directory ${SHUFFLE_DIR} logs; on the Proxmox host check vm.max_map_count >= 262144)"
  exit 1
fi
msg_ok "Shuffle is ready"

shuffle_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
  grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
if [[ -z "${shuffle_ip}" ]]; then
  shuffle_ip="<container-ip>"
  msg_warn "Could not determine this container's IP address for the sign-in URL below; use the container address with port 5001"
fi
msg_info "Next step: open ${shuffle_ip}:5001 (plain HTTP) and complete initial setup to create the first admin account (no default credentials are created). The Apps list may still be downloading/building in the background - UI-up alone does not prove workflow execution; run one sample workflow to prove Orborus can deploy a worker."
msg_warn "Back up ${SHUFFLE_DIR}/.env (mode 0600, generated secrets inside) together with ${SHUFFLE_DIR}/shuffle-database before every update: SHUFFLE_ENCRYPTION_MODIFIER cannot be recovered and changing it forces re-authentication of every app; SHUFFLE_OPENSEARCH_PASSWORD only takes effect when the data directory is first created."
msg_warn "Privilege caution: the backend and Orborus mount this container's Docker socket and Orborus runs with seccomp=unconfined (upstream-required) - anyone who can build workflows here effectively controls this container's Docker daemon. Shuffle itself serves plain HTTP on port 5001; put a TLS reverse proxy in front for untrusted networks."
if [[ -n "${SHUFFLE_REQUESTED}" ]]; then
  msg_info "Pending Shuffle target ${SHUFFLE_REQUESTED} recorded in ${SHUFFLE_DIR}/pending-version: move to it with /usr/local/bin/shuffle-update ${SHUFFLE_REQUESTED} (or /usr/bin/update, which reads the recorded target). It is cleared only after that update succeeds"
fi

motd_ssh
customize
cleanup_lxc
