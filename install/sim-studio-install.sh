#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/simstudioai/sim

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh, install/postal-install.sh); the ct/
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

# Sim (formerly Sim Studio; open-source no-code platform for building,
# testing and deploying agentic workflows) is documented by upstream
# for production self-hosting as the seven-service Docker Compose
# stack in docker-compose.prod.yml (re-verified 2026-12-15 against
# release v0.9.81, SHA-256 of the upstream file:
# 41a54bca2f9da7379223e2c25004b48995ec68480c0478860baba0b035a10bd0):
# the Next.js app under Bun (simstudio, port 3000), the separate
# Socket.IO realtime server (realtime, port 3002), a one-shot
# migrations service, an Alpine/supercronic cron scheduler, Redis,
# PostgreSQL with pgvector (db), and a one-shot uploads-init, with
# health-gated ordering (migrations must complete, db/redis/realtime
# healthy, before the app serves). This installer deploys that same
# stack with Docker Compose inside the LXC. The compose file embedded
# below is upstream v0.9.81's docker-compose.prod.yml with only these
# adaptations:
#   1. every image is pinned by tag AND digest (upstream leaves
#      SIM_VERSION, SIM_CRON_VERSION, redis:7-alpine and
#      pgvector/pgvector:pg17 floating); the versioned images take
#      their tag/digest from .env so the updater can bump and roll
#      back the pin without editing the compose file;
#   2. realtime is published on loopback only (127.0.0.1:3002,
#      generated as SIM_REALTIME_PUBLISH in .env) instead of upstream's
#      all-interfaces 3002; the app on 3000 is the only LAN-facing
#      port, and a same-host TLS proxy routes /socket.io to the
#      loopback realtime port. Redis and PostgreSQL publish no host
#      ports, exactly as upstream;
#   3. every secret upstream requires in .env (BETTER_AUTH_SECRET,
#      ENCRYPTION_KEY, INTERNAL_API_SECRET, API_ENCRYPTION_KEY,
#      CRON_SECRET, POSTGRES_PASSWORD) is generated per install
#      (openssl rand -hex, exactly as upstream's manual-install docs
#      instruct) into /opt/sim-studio/.env (mode 0600, never committed)
#      instead of being left unset or at a well-known value;
#   4. NEXT_PUBLIC_APP_URL is generated from var_simstudio_url when
#      the operator sets one, otherwise from the container IP, and
#      NEXT_PUBLIC_CHAT_DISABLED=true is set (upstream's manual-install
#      default when no COPILOT_API_KEY is configured; remove it and set
#      COPILOT_API_KEY in .env to show Chat).
# There is no trimmed variant: without Redis, PostgreSQL, migrations
# and the realtime server the upstream stack does not run, and without
# cron none of the scheduled workflows, polling triggers, connector
# syncs or the transactional outbox run. Docker runs inside this
# unprivileged LXC (nesting/keyctl are enabled by ct/sim-studio.sh);
# no host Docker socket is passed through.
#
# License caution, honestly: the Sim core is Apache-2.0, but the
# enterprise code under apps/sim/ee (SSO/SCIM, access control, audit
# logs, data drains) is integral to the published images and is under
# the separate Sim Enterprise License, which allows development,
# testing, evaluation and internal non-production use and requires a
# valid Enterprise subscription for production use of the enterprise
# features. This installer neither modifies nor redistributes that
# code: it runs upstream's own published images, unmodified, inside
# your own LXC for your own use. Do not use the enterprise features
# in production without a Sim Enterprise subscription (sales@sim.ai).
SIM_DIR="/opt/sim-studio"

# Pinned to Sim v0.9.81 (the newest upstream release at the time of
# writing; the GHCR "latest" tags carried the same digests when
# re-verified 2026-12-15 via the registry manifest APIs). The cron
# image carries the same v0.9.81 tag; upstream deliberately does not
# pin cron to SIM_VERSION in its compose file because no cron tag
# exists for releases that predate the service, so the updater falls
# back to the cron "latest" tag (with a warning) only when the target
# release has no cron tag. Re-verify every digest before bumping:
#   ghcr.io/simstudioai/simstudio:v0.9.81,
#   ghcr.io/simstudioai/realtime:v0.9.81,
#   ghcr.io/simstudioai/migrations:v0.9.81,
#   ghcr.io/simstudioai/cron:v0.9.81 (GHCR);
#   redis:7-alpine, pgvector/pgvector:pg17 (Docker Hub).
SIM_VERSION="v0.9.81"
SIMSTUDIO_PINNED_DIGEST="sha256:93ff9e97b95da903306b1d75009d306972a104cf7d748d27fa6229f87111f7da"
REALTIME_PINNED_DIGEST="sha256:7bed419ede1423e42335bb59eec381bceca4f231402e189b329bfe3adcd55753"
MIGRATIONS_PINNED_DIGEST="sha256:0f480303cf669ef46a071ae818cd3b9824097faf43f28c5c663fc40cc0219c74"
CRON_PINNED_DIGEST="sha256:fd9d1dd0138da465728faf58fac819fc710c598ec258b49d89195f8554a633a5"

# Bounded probe: the app health endpoint (GET /api/health, the same
# check upstream's compose healthcheck runs inside the container)
# must answer HTTP 200 before success is claimed. First boot runs
# the migrations service and a cold Next.js start inside this window.
sim_wait_for_health() {
  local deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:3000/api/health >/dev/null 2>&1; then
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
  openssl
msg_ok "Installed Dependencies"

# --- Sim public URL ----------------------------------------------------------
# NEXT_PUBLIC_APP_URL is the origin browsers use to reach Sim. Set
# var_simstudio_url=https://sim.example.com (or http://...) before
# creating the container when a TLS reverse proxy will serve Sim
# under that origin; its DNS must point at this container (or at the
# proxy in front of it). Without the variable the container's first
# IPv4 address is used as http://<ip>:3000.
SIM_PUBLIC_URL="${var_simstudio_url:-}"
if [[ -z "${SIM_PUBLIC_URL}" ]]; then
  sim_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "${sim_ip}" ]]; then
    msg_error "Could not determine this container's IP address; set var_simstudio_url to the public origin and re-create."
    exit 1
  fi
  SIM_PUBLIC_URL="http://${sim_ip}:3000"
  msg_warn "var_simstudio_url is unset and the container IP ${sim_ip} is used: Sim serves plain HTTP on port 3000 - put a TLS reverse proxy in front for untrusted networks, set var_simstudio_url to the public origin on re-create (or edit NEXT_PUBLIC_APP_URL in ${SIM_DIR}/.env and restart sim-studio), and route /socket.io to the loopback-only realtime port 3002"
else
  SIM_PUBLIC_URL="${SIM_PUBLIC_URL%/}"
  if [[ ! "${SIM_PUBLIC_URL}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
    msg_error "Invalid var_simstudio_url: ${SIM_PUBLIC_URL} (expected a bare origin such as https://sim.example.com, no path, query or credentials)"
    exit 1
  fi
  sim_url_hostport="${SIM_PUBLIC_URL#*://}"
  sim_url_host="${sim_url_hostport%%:*}"
  if [[ "${sim_url_hostport}" == *:* ]]; then
    sim_url_port="${sim_url_hostport##*:}"
    if ((10#${sim_url_port} < 1 || 10#${sim_url_port} > 65535)); then
      msg_error "Invalid var_simstudio_url port: ${sim_url_port} (expected 1-65535)"
      exit 1
    fi
  fi
  is_valid_ipv4() {
    local octet
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local -a parts=()
    local old_ifs="${IFS}"
    IFS='.'
    read -ra parts <<<"$1"
    IFS="${old_ifs}"
    for octet in "${parts[@]}"; do
      ((10#${octet} <= 255)) || return 1
    done
  }
  # A numeric dotted host must be a real IPv4 address (999.999.1.1 is
  # not a hostname either); anything else must be a DNS hostname.
  sim_url_host_ok=0
  if is_valid_ipv4 "${sim_url_host}"; then
    sim_url_host_ok=1
  elif [[ ! "${sim_url_host}" =~ ^[0-9.]+$ &&
    "${sim_url_host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    sim_url_host_ok=1
  fi
  if [[ "${sim_url_host_ok}" != "1" ]]; then
    msg_error "Invalid var_simstudio_url host: ${sim_url_host} (expected a DNS hostname or IPv4 address)"
    exit 1
  fi
  if [[ "${SIM_PUBLIC_URL}" == http://* ]]; then
    msg_warn "var_simstudio_url uses plain HTTP: Sim itself has no TLS listener, so terminate TLS in a reverse proxy in front of port 3000 (and route /socket.io to loopback port 3002) before exposing it to untrusted networks"
  fi
fi

# --- Sim version input -------------------------------------------------------
# var_simstudio_version is exported by ct/sim-studio.sh so it reaches
# this script through lxc-attach. The initial install always installs
# the pinned release above (its digests are recorded here and
# verified); a non-empty var_simstudio_version is honoured later by
# /usr/bin/update (sim-studio-update resolves that release and its
# digests live), never silently ignored. A malformed value fails the
# install here instead of failing obscurely at update time.
if [[ -n "${var_simstudio_version:-}" && "${var_simstudio_version}" != "latest" ]]; then
  SIM_REQUESTED="${var_simstudio_version#v}"
  if [[ ! "${SIM_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid var_simstudio_version: ${var_simstudio_version} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "var_simstudio_version=${var_simstudio_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Sim ${SIM_VERSION}, then run update to move to ${SIM_REQUESTED}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Sim Studio ${SIM_VERSION}"
install -d -m 0755 "${SIM_DIR}" "${SIM_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: BETTER_AUTH_SECRET signs sessions, ENCRYPTION_KEY encrypts
# stored credentials (it cannot be changed later without losing them),
# INTERNAL_API_SECRET authenticates inter-service calls,
# API_ENCRYPTION_KEY seals API credentials, CRON_SECRET authenticates
# the cron service against the app's background-job endpoints, and
# POSTGRES_PASSWORD guards the database. Generate a fresh
# high-entropy value per secret (openssl rand -hex, exactly as
# upstream's manual-install docs instruct; never committed, never
# reused). Rotating ENCRYPTION_KEY breaks stored credentials and
# changing POSTGRES_PASSWORD after the volume was created locks the
# app out of the database (PostgreSQL applies it only on first init),
# so an existing .env is preserved verbatim on reinstall and only
# chmodded. The file is written under a restrictive umask so it is
# never briefly world-readable.
if [[ ! -e "${SIM_DIR}/.env" ]]; then
  better_auth_secret="$(openssl rand -hex 32)"
  encryption_key="$(openssl rand -hex 32)"
  internal_api_secret="$(openssl rand -hex 32)"
  api_encryption_key="$(openssl rand -hex 32)"
  cron_secret="$(openssl rand -hex 32)"
  postgres_password="$(openssl rand -hex 24)"
  for _secret in "${better_auth_secret}" "${encryption_key}" \
    "${internal_api_secret}" "${api_encryption_key}" "${cron_secret}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Sim secret"
      exit 1
    }
  done
  [[ "${postgres_password}" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate the Sim postgres password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${SIM_DIR}/.env"
# Sim runtime configuration (upstream docker-compose.prod.yml .env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe - ENCRYPTION_KEY cannot be recovered.
SIM_VERSION=${SIM_VERSION}
SIMSTUDIO_DIGEST=${SIMSTUDIO_PINNED_DIGEST}
REALTIME_DIGEST=${REALTIME_PINNED_DIGEST}
MIGRATIONS_DIGEST=${MIGRATIONS_PINNED_DIGEST}
SIM_CRON_VERSION=${SIM_VERSION}
CRON_DIGEST=${CRON_PINNED_DIGEST}
SIM_APP_PUBLISH=3000
SIM_REALTIME_PUBLISH=127.0.0.1:3002
NEXT_PUBLIC_APP_URL=${SIM_PUBLIC_URL}
NEXT_PUBLIC_CHAT_DISABLED=true

# Secrets pertaining to the system (generated; do not commit)
BETTER_AUTH_SECRET=${better_auth_secret}
ENCRYPTION_KEY=${encryption_key}
INTERNAL_API_SECRET=${internal_api_secret}
API_ENCRYPTION_KEY=${api_encryption_key}
CRON_SECRET=${cron_secret}
POSTGRES_USER=postgres
POSTGRES_DB=simstudio
POSTGRES_PASSWORD=${postgres_password}
EOF
  )
  chmod 0600 "${SIM_DIR}/.env"
fi
chmod 0600 "${SIM_DIR}/.env"
msg_ok "Created Sim Studio Config"

# The full upstream v0.9.81 stack (see the header comment for the four
# documented adaptations). State lives in the named volumes
# postgres_data and sim_uploads exactly as upstream defines them; they
# are created by Compose on first start and are never removed by this
# installer or the updater.
cat >"${SIM_DIR}/docker-compose.yml" <<'EOF'
# Sim self-hosted production stack (upstream docker-compose.prod.yml at
# v0.9.81, with every image digest-pinned - see install script header).
services:
  simstudio:
    env_file:
      - path: .env
        required: false
    # app, realtime and migrations share a database schema and must move together,
    # so one variable drives all three. Set SIM_VERSION in .env to upgrade.
    image: ghcr.io/simstudioai/simstudio:${SIM_VERSION}@${SIMSTUDIO_DIGEST}
    restart: unless-stopped
    # Set SIM_APP_PUBLISH=127.0.0.1:3000 in .env to expose the app only to a proxy on this host. Keep port 3000; sim-setup probes it.
    ports:
      - '${SIM_APP_PUBLISH:-3000}:3000'
    deploy:
      resources:
        limits:
          memory: 8G
    environment:
      - NODE_ENV=production
      # Anonymous telemetry to telemetry.simstudio.ai is off unless .env opts in
      # with NEXT_TELEMETRY_DISABLED=0. The image itself does not set it.
      - NEXT_TELEMETRY_DISABLED=${NEXT_TELEMETRY_DISABLED:-1}
      - 'DATABASE_URL=postgresql://${POSTGRES_USER:-postgres}:${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24. An install created before it was required uses the password postgres - set POSTGRES_PASSWORD=postgres to keep its data.}@db:5432/${POSTGRES_DB:-simstudio}'
      - NEXT_PUBLIC_APP_URL=${NEXT_PUBLIC_APP_URL:-http://localhost:3000}
      # TRUSTED_ORIGINS: comma-separated public origins that auth and realtime trust in
      # addition to NEXT_PUBLIC_APP_URL. Use when serving from multiple domains
      # (apex + www, alias hostnames, reverse-proxy IPs). Empty by default.
      - TRUSTED_ORIGINS=${TRUSTED_ORIGINS:-}
      # AUTH_TRUSTED_PROXIES: comma-separated reverse-proxy IPs or CIDR ranges in
      # front of the app (ingress, load balancer). Sim and Better Auth walk
      # x-forwarded-for right to left, skip these hops, and use the first
      # untrusted address as the client IP. Required to look through known
      # intermediate proxies in a multi-hop chain. Empty by default.
      - AUTH_TRUSTED_PROXIES=${AUTH_TRUSTED_PROXIES:-}
      # Required. Compose aborts with this message rather than starting the app
      # with an empty secret, which would silently corrupt stored credentials.
      - 'BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET:?is required. Create a .env file next to docker-compose.prod.yml and set it to the output of: openssl rand -hex 32}'
      - 'ENCRYPTION_KEY=${ENCRYPTION_KEY:?is required. Set it in .env to the output of: openssl rand -hex 32. It cannot be changed later without losing stored credentials.}'
      - 'INTERNAL_API_SECRET=${INTERNAL_API_SECRET:?is required. Set it in .env to the output of: openssl rand -hex 32}'
      - API_ENCRYPTION_KEY=${API_ENCRYPTION_KEY:-}
      # Authenticates the cron service against the background job endpoints.
      - CRON_SECRET=${CRON_SECRET:-}
      - REDIS_URL=${REDIS_URL:-redis://redis:6379}
      - COPILOT_API_KEY=${COPILOT_API_KEY:-}
      - MSHIP_SYSPROMPT_OVERRIDE=${MSHIP_SYSPROMPT_OVERRIDE:-}
      - NEXT_PUBLIC_CHAT_DISABLED=${NEXT_PUBLIC_CHAT_DISABLED:-}
      - SIM_AGENT_API_URL=${SIM_AGENT_API_URL:-}
      - OLLAMA_URL=${OLLAMA_URL:-}
      - SOCKET_SERVER_URL=${SOCKET_SERVER_URL:-http://realtime:3002}
      # NEXT_PUBLIC_SOCKET_URL is read by the browser. Leave it unset for this
      # stack: the client already falls back to localhost:3002 for a localhost
      # page, and a proxied deployment needs the page-origin fallback that an
      # explicit value would suppress. Set it only when realtime is on a
      # different host:port (e.g. wss://socket.example.com).
      - NEXT_PUBLIC_SOCKET_URL=${NEXT_PUBLIC_SOCKET_URL:-}
      - ADMISSION_GATE_MAX_INFLIGHT=${ADMISSION_GATE_MAX_INFLIGHT:-500}
    # Lets a workflow reach a service on the Docker host. Reaching it also
    # requires naming it in EGRESS_ALLOWED_HOSTS; this only makes the name
    # resolve, which it does not on Linux by default.
    extra_hosts:
      - 'host.docker.internal:host-gateway'
    # Local file storage when no cloud storage is configured; kept on this host.
    volumes:
      - sim_uploads:/app/apps/sim/uploads
    depends_on:
      uploads-init:
        condition: service_completed_successfully
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
      migrations:
        condition: service_completed_successfully
      realtime:
        condition: service_healthy
    healthcheck:
      test: ['CMD', 'curl', '-fsS', 'http://127.0.0.1:3000/api/health']
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 60s

  realtime:
    env_file:
      - path: .env
        required: false
    image: ghcr.io/simstudioai/realtime:${SIM_VERSION}@${REALTIME_DIGEST}
    restart: unless-stopped
    # SIM_REALTIME_PUBLISH works like SIM_APP_PUBLISH; keep port 3002.
    ports:
      - '${SIM_REALTIME_PUBLISH:-3002}:3002'
    deploy:
      resources:
        limits:
          memory: 1G
    environment:
      - NODE_ENV=production
      - 'DATABASE_URL=postgresql://${POSTGRES_USER:-postgres}:${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24. An install created before it was required uses the password postgres - set POSTGRES_PASSWORD=postgres to keep its data.}@db:5432/${POSTGRES_DB:-simstudio}'
      - NEXT_PUBLIC_APP_URL=${NEXT_PUBLIC_APP_URL:-http://localhost:3000}
      # Older realtime images require it; current ones use NEXT_PUBLIC_APP_URL.
      - BETTER_AUTH_URL=${NEXT_PUBLIC_APP_URL:-http://localhost:3000}
      - 'BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET:?is required and must match the value used by the simstudio service}'
      - 'INTERNAL_API_SECRET=${INTERNAL_API_SECRET:?is required and must match the value used by the simstudio service}'
      - REDIS_URL=${REDIS_URL:-redis://redis:6379}
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
      migrations:
        condition: service_completed_successfully
    healthcheck:
      test: ['CMD', 'curl', '-fsS', 'http://127.0.0.1:3002/health']
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 30s

  # Makes the uploads volume writable by the app's non-root user, for images that do not create the directory themselves.
  uploads-init:
    image: ghcr.io/simstudioai/simstudio:${SIM_VERSION}@${SIMSTUDIO_DIGEST}
    user: '0:0'
    entrypoint: ['chown', 'nextjs:nodejs', '/app/apps/sim/uploads']
    volumes:
      - sim_uploads:/app/apps/sim/uploads
    restart: 'no'

  migrations:
    image: ghcr.io/simstudioai/migrations:${SIM_VERSION}@${MIGRATIONS_DIGEST}
    working_dir: /app/packages/db
    environment:
      - 'DATABASE_URL=postgresql://${POSTGRES_USER:-postgres}:${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24. An install created before it was required uses the password postgres - set POSTGRES_PASSWORD=postgres to keep its data.}@db:5432/${POSTGRES_DB:-simstudio}'
      # Seals account tokens stored before sealing was on; a no-op until ENCRYPTION_KEY is
      # 64 hex characters. ENCRYPT_ACCOUNT_TOKENS=false opts out here and on the app.
      - ENCRYPTION_KEY=${ENCRYPTION_KEY:-}
      - ENCRYPT_ACCOUNT_TOKENS=${ENCRYPT_ACCOUNT_TOKENS:-}
    depends_on:
      db:
        condition: service_healthy
    command: ['bun', 'run', 'db:migrate']
    restart: 'no'

  # Required: rate limiting, OTPs, pub/sub (live Chat task-status and table
  # events), realtime coordination, and the shared caches all live here, and the
  # app and realtime refuse to start without REDIS_URL. Set REDIS_URL in .env to
  # use a managed Redis instead.
  # Not published to the host: only the app and realtime containers need it, and
  # binding 6379 would collide with a Redis already running locally.
  redis:
    image: redis:7-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
    restart: unless-stopped
    healthcheck:
      test: ['CMD', 'redis-cli', 'ping']
      interval: 5s
      timeout: 5s
      retries: 5

  # Runs the background jobs the Helm chart schedules as Kubernetes CronJobs:
  # scheduled workflows, polling triggers, connector syncs, the transactional
  # outbox, subscription renewal, and data drains. Without it none of those run.
  # Schedules live in docker/crontab and mirror helm/sim/values.yaml cronjobs.jobs.
  cron:
    # Deliberately NOT pinned to SIM_VERSION: the scheduler only makes HTTP calls
    # and shares no database schema with the app, so it does not need to move in
    # lockstep - and no cron tag exists for releases that predate it.
    image: ghcr.io/simstudioai/cron:${SIM_CRON_VERSION}@${CRON_DIGEST}
    # on-failure, not unless-stopped: with no CRON_SECRET the container exits 0
    # after explaining why, and stays stopped instead of crash-looping. Upgrades
    # from a compose file that predates this service therefore still come up.
    restart: on-failure
    environment:
      - SIM_URL=http://simstudio:3000
      - CRON_SECRET=${CRON_SECRET:-}
      - TZ=${TZ:-UTC}
    depends_on:
      simstudio:
        condition: service_healthy

  # Not published to the host: app, realtime and migrations reach it over the
  # Compose network as db:5432. A host ports mapping binds every interface and
  # Docker's own iptables rules bypass host firewalls, so it would put the
  # database on the network. For host access (psql, a desktop client), use
  # docker compose exec db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"', or pass a second -f
  # file that publishes '127.0.0.1:5432:5432' (-f disables override files).
  db:
    image: pgvector/pgvector:pg17@sha256:5b07d56d9dff59b4dcfa6bb385f1870c9c4a2f30389bab4444e8d361e0739061
    restart: unless-stopped
    environment:
      - POSTGRES_USER=${POSTGRES_USER:-postgres}
      # Postgres applies this only when it creates the data volume; later
      # changes are ignored. An install created before this was required got
      # the password postgres - set exactly that to keep it working.
      - 'POSTGRES_PASSWORD=${POSTGRES_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24. An install created before it was required uses the password postgres - set POSTGRES_PASSWORD=postgres to keep its data.}'
      - POSTGRES_DB=${POSTGRES_DB:-simstudio}
    volumes:
      - postgres_data:/var/lib/postgresql/data
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -U "$${POSTGRES_USER:-postgres}" -d "$${POSTGRES_DB:-simstudio}"']
      interval: 5s
      timeout: 5s
      retries: 5

volumes:
  postgres_data:
  sim_uploads:
EOF
chmod 0644 "${SIM_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by sim-studio-update).
for _digest in "${SIMSTUDIO_PINNED_DIGEST}" "${REALTIME_PINNED_DIGEST}" \
  "${MIGRATIONS_PINNED_DIGEST}" "${CRON_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${SIM_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Sim Studio ${SIM_VERSION} configuration"

msg_info "Creating Sim Studio Updater"
# sim-studio-update is the one path install and /usr/bin/update share:
# it resolves the target Sim release and every versioned image digest
# (GHCR for simstudio/realtime/migrations/cron), pulls the new images
# BEFORE touching the running stack, stops the stack, snapshots
# .env/docker-compose.yml, moves only the version/digest pins in
# .env, and restarts the stack, verifying that the app health
# endpoint answers afterwards. On failure after the pin moved, the
# previous pin is restored and the stack is brought back best-effort.
# The named volumes are never copied, removed or auto-restored: the
# migrations service runs on the first start of a new release, so a
# migrated database cannot be assumed readable by the older release -
# the config snapshot is not a data rollback (see the updater).
# The static infrastructure pins (Redis, pgvector/PostgreSQL) are
# deliberately not moved here; bump them in docker-compose.yml
# manually after review.
cat <<'SUPDATE' >/usr/local/bin/sim-studio-update
#!/usr/bin/env bash
# Usage: sim-studio-update [latest | [v]X.Y.Z]
set -euo pipefail

SIM_DIR="/opt/sim-studio"
COMPOSE_FILE="${SIM_DIR}/docker-compose.yml"
ENV_FILE="${SIM_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/sim-studio-update.lock"
if ! flock -n 9; then
  echo "ERROR: another sim-studio-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Sim Studio installation found at ${SIM_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p sim-studio --project-directory "${SIM_DIR}" -f "${COMPOSE_FILE}" "$@"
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

# resolve_ghcr_digest REPO TAG: manifest digest of
# ghcr.io/REPO:TAG via the public GHCR token flow (anonymous pull
# token -> manifest HEAD). Fails closed: any unparseable/missing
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
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# Bounded probe: GET /api/health must answer HTTP 200 (the same check
# upstream's compose healthcheck runs inside the app container).
wait_for_health() {
  local deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:3000/api/health >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_version="$(env_get SIM_VERSION)"
previous_simstudio_digest="$(env_get SIMSTUDIO_DIGEST)"
previous_realtime_digest="$(env_get REALTIME_DIGEST)"
previous_migrations_digest="$(env_get MIGRATIONS_DIGEST)"
previous_cron_version="$(env_get SIM_CRON_VERSION)"
previous_cron_digest="$(env_get CRON_DIGEST)"
[[ "${previous_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Sim version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
for _digest in "${previous_simstudio_digest}" "${previous_realtime_digest}" \
  "${previous_migrations_digest}" "${previous_cron_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done
[[ "${previous_cron_version}" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|latest)$ ]] || previous_cron_version="${previous_version}"

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://api.github.com/repos/simstudioai/sim/releases/latest |
    jq -r '.tag_name // empty')" || version=""
fi
case "${version}" in
v*) ;;
[0-9]*) version="v${version}" ;;
*) ;;
esac
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Sim release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet sim-studio 2>/dev/null; then
    if ! wait_for_health; then
      echo "Sim Studio ${version} is installed but the app health endpoint is not answering; restarting once"
      systemctl restart sim-studio || {
        echo "ERROR: restarting the sim-studio service failed; see journalctl -u sim-studio" >&2
        exit 1
      }
      wait_for_health || {
        echo "ERROR: Sim Studio ${version} did not become ready after restart; see journalctl -u sim-studio" >&2
        exit 1
      }
    fi
    echo "Sim Studio ${version} is already installed and ready"
  else
    echo "Sim Studio ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate the database in place, after
# which the older release cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Sim ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new digest BEFORE touching the running stack;
# anything unparseable fails closed and leaves the installed release
# serving. Upstream deliberately does not pin cron to the app
# release (no cron tag exists for releases that predate the cron
# service), so when the target release has no cron tag the cron
# "latest" tag is pinned instead - loudly, never silently.
new_simstudio_digest="$(resolve_ghcr_digest simstudioai/simstudio "${version}")" || new_simstudio_digest=""
new_realtime_digest="$(resolve_ghcr_digest simstudioai/realtime "${version}")" || new_realtime_digest=""
new_migrations_digest="$(resolve_ghcr_digest simstudioai/migrations "${version}")" || new_migrations_digest=""
new_cron_version="${version}"
new_cron_digest="$(resolve_ghcr_digest simstudioai/cron "${version}")" || new_cron_digest=""
if [[ ! "${new_cron_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "WARNING: no cron image tag for Sim ${version}; pinning the cron latest tag instead (upstream does not version-lock the scheduler)" >&2
  new_cron_version="latest"
  new_cron_digest="$(resolve_ghcr_digest simstudioai/cron latest)" || new_cron_digest=""
fi
for _digest in "${new_simstudio_digest}" "${new_realtime_digest}" \
  "${new_migrations_digest}" "${new_cron_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Sim ${version}; leaving ${previous_version} unchanged" >&2
    exit 1
  }
done

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Sim Studio ${previous_version} -> ${version}"
for _image in \
  "ghcr.io/simstudioai/simstudio:${version}@${new_simstudio_digest}" \
  "ghcr.io/simstudioai/realtime:${version}@${new_realtime_digest}" \
  "ghcr.io/simstudioai/migrations:${version}@${new_migrations_digest}" \
  "ghcr.io/simstudioai/cron:${new_cron_version}@${new_cron_digest}"; do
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
  echo "ERROR: ${why}; rolling the Sim Studio pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set SIM_VERSION "${previous_version}" || true
  env_set SIMSTUDIO_DIGEST "${previous_simstudio_digest}" || true
  env_set REALTIME_DIGEST "${previous_realtime_digest}" || true
  env_set MIGRATIONS_DIGEST "${previous_migrations_digest}" || true
  env_set SIM_CRON_VERSION "${previous_cron_version}" || true
  env_set CRON_DIGEST "${previous_cron_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart sim-studio >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The postgres_data and sim_uploads volumes were preserved and never removed. If ${version} migrated the database before failing, the restored ${previous_version} pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file). Honest
# scope: this snapshot does NOT contain the PostgreSQL or uploads
# data - that lives in Docker named volumes, which are preserved
# untouched (never copied here, never removed, no down -v anywhere).
# Back those volumes up yourself (e.g. stop the stack and tar each
# volume) before updating if you need a data-level rollback. A
# failed stop aborts before the copy: never snapshot a live stack.
recovery_needed=1
systemctl stop sim-studio
backup_dir="${SIM_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set SIM_VERSION "${version}" || { echo "ERROR: failed to pin SIM_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set SIMSTUDIO_DIGEST "${new_simstudio_digest}" || { echo "ERROR: failed to pin SIMSTUDIO_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set REALTIME_DIGEST "${new_realtime_digest}" || { echo "ERROR: failed to pin REALTIME_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set MIGRATIONS_DIGEST "${new_migrations_digest}" || { echo "ERROR: failed to pin MIGRATIONS_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set SIM_CRON_VERSION "${new_cron_version}" || { echo "ERROR: failed to pin SIM_CRON_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set CRON_DIGEST "${new_cron_digest}" || { echo "ERROR: failed to pin CRON_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart sim-studio || {
  echo "ERROR: restarting the sim-studio service on ${version} failed; see journalctl -u sim-studio" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: Sim Studio ${version} did not become ready on port 3000; see journalctl -u sim-studio and docker compose -p sim-studio --project-directory ${SIM_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Sim Studio to ${version}"
SUPDATE
chmod +x /usr/local/bin/sim-studio-update
msg_ok "Created Sim Studio Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/sim-studio.service <<'EOF'
[Unit]
Description=Sim Studio AI workflow platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/sim-studio
ExecStart=/usr/bin/docker compose -p sim-studio --project-directory /opt/sim-studio -f /opt/sim-studio/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p sim-studio --project-directory /opt/sim-studio -f /opt/sim-studio/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Sim Studio Docker Images"
$STD docker compose -p sim-studio --project-directory "${SIM_DIR}" -f "${SIM_DIR}/docker-compose.yml" pull
msg_ok "Pulled Sim Studio Docker Images"

msg_info "Starting Sim Studio Service"
$STD systemctl enable --now sim-studio
msg_ok "Started Sim Studio Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the app health endpoint answers before claiming success;
# first boot runs the migrations service and a cold app start inside
# this window.
msg_info "Waiting for Sim Studio app health endpoint on port 3000"
if ! sim_wait_for_health; then
  msg_error "Sim Studio did not become ready on port 3000 (check: journalctl -u sim-studio -n 50; docker compose -p sim-studio --project-directory ${SIM_DIR} logs)"
  exit 1
fi
msg_ok "Sim Studio is ready"

msg_info "Next step: open ${SIM_PUBLIC_URL} and complete initial setup to create the first account (no default credentials are created). Optional: set COPILOT_API_KEY in ${SIM_DIR}/.env and remove NEXT_PUBLIC_CHAT_DISABLED=true there to enable Chat."
msg_warn "License caution: the Sim core is Apache-2.0, but enterprise (ee/) features in the published images require a Sim Enterprise subscription for production use; this installer runs upstream's images unmodified for your own use - see the Sim Enterprise License in the upstream repository."

motd_ssh
customize
cleanup_lxc
