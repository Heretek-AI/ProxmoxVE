#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Budibase/budibase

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

# Budibase (open-source low-code platform for building internal apps
# and automations on any data source) is documented by upstream for
# production self-hosting as the eight-service Docker Compose stack in
# hosting/docker-compose.yaml (re-verified 2026-12-15 against release
# v4.5.0: app-service, worker-service, minio-service, proxy-service,
# couchdb-service, redis-service, litellm-service and litellm-db, with
# the named volumes couchdb3_data, minio_data, redis_data and
# litellm_data). This installer deploys that same stack with Docker
# Compose inside the LXC. The compose file embedded below is upstream
# v4.5.0's hosting/docker-compose.yaml (SHA-256 of the upstream file:
# 0bbd080323e2e9606754ad4360a765ca775f1701fc484c73c10eeb6d682ca222)
# with only these adaptations:
#   1. every image is pinned by tag AND digest (upstream leaves
#      budibase/apps, budibase/worker, budibase/proxy and redis
#      un-tagged, i.e. floating "latest"); the versioned images take
#      their tag/digest from .env so the updater can bump and roll
#      back the pin without editing the compose file;
#   2. MAIN_PORT is generated as 80 in .env, so the proxy — the only
#      published port — is reachable on plain HTTP port 80 instead of
#      upstream's 10000; no other service publishes a host port;
#   3. the LiteLLM config bind mount is absolute (/opt/budibase/…)
#      instead of relative, so compose works from any directory;
#   4. every secret upstream ships blank in hosting/.env (JWT_SECRET,
#      API_ENCRYPTION_KEY, INTERNAL_API_KEY, MINIO_SECRET_KEY,
#      COUCH_DB_PASSWORD, REDIS_PASSWORD, LITELLM_MASTER_KEY,
#      LITELLM_SALT_KEY, LITELLM_DB_PASSWORD) is generated per install
#      into /opt/budibase/.env (mode 0600, never committed) instead of
#      being left at a well-known value.
# There is no trimmed variant: without CouchDB, Redis, MinIO and the
# proxy the upstream stack does not run. Docker runs inside this
# unprivileged LXC (nesting/keyctl are enabled by ct/budibase.sh);
# no host Docker socket is passed through.
BUDIBASE_DIR="/opt/budibase"

# Pinned to Budibase v4.5.0 (the newest upstream release at the time
# of writing). The apps/worker/proxy "latest" and "stable" Docker Hub
# tags carry the same digests as the v4.5.0 tags (re-verified
# 2026-12-15 via the registry manifest APIs); redis:8 is the tag
# behind upstream's untagged redis image at that date. Re-verify
# every digest before bumping:
#   budibase/apps:v4.5.0, budibase/worker:v4.5.0, budibase/proxy:v4.5.0
#   budibase/minio:final, budibase/database:2.1.0, redis:8,
#   postgres:16 (Docker Hub), ghcr.io/berriai/litellm:v1.109.1 (GHCR;
#   the version comes from hosting/litellm-version.json at v4.5.0).
BUDIBASE_VERSION="4.5.0"
BUDIBASE_APPS_DIGEST="sha256:5a4160fa6852f69d4d5280f00fd36acba4fb4d34919557ebf113c08adacb71be"
BUDIBASE_WORKER_DIGEST="sha256:ce0303e3bf36d607b822d3891b70e73da7aa931582fbc57c0b82ce8c46179b21"
BUDIBASE_PROXY_DIGEST="sha256:daeb40700055cf5ea892f5eb36540d45d3c6a1b6814036b4ef9a103f5cc54d5f"
# The static infrastructure images (budibase/minio:final,
# budibase/database:2.1.0, redis:8, postgres:16) are digest-pinned
# directly in the embedded compose file below.
BUDIBASE_LITELLM_VERSION="1.109.1"
BUDIBASE_LITELLM_DIGEST="sha256:11175975a3093e05e92faee2fe2fe3412a3ae2fcaa849eb0fe25d5f0d8bcb2e9"

# Bounded probe: any HTTP response from the proxy on the published
# loopback port counts as "up" (the builder root is not a dedicated
# health endpoint, so any status code proves the proxy answers).
budibase_wait_for_http() {
  local port="$1"
  local deadline=$((SECONDS + 300))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      return 0
    fi
    sleep 3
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

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

# --- Budibase version input --------------------------------------------------
# var_budibase_version is exported by ct/budibase.sh so it reaches this
# script through lxc-attach. The initial install always installs the
# pinned release above (its digests are recorded here and verified);
# a non-empty var_budibase_version is honoured later by
# /usr/bin/update (budibase-update resolves that release and its
# digests live), never silently ignored. A malformed value fails the
# install here instead of failing obscurely at update time.
if [[ -n "${var_budibase_version:-}" && "${var_budibase_version}" != "latest" ]]; then
  BUDIBASE_REQUESTED="${var_budibase_version#v}"
  if [[ ! "${BUDIBASE_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid var_budibase_version: ${var_budibase_version} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "var_budibase_version=${var_budibase_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Budibase ${BUDIBASE_VERSION}, then run update to move to ${BUDIBASE_REQUESTED}"
fi

msg_info "Installing Budibase ${BUDIBASE_VERSION}"
install -d -m 0755 "${BUDIBASE_DIR}" "${BUDIBASE_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: JWT_SECRET signs every session/JWT, API_ENCRYPTION_KEY
# encrypts stored datasource credentials, INTERNAL_API_KEY
# authenticates inter-service calls, and the MinIO/CouchDB/Redis/
# LiteLLM passwords guard the internal services. Generate a fresh
# high-entropy value per secret (openssl rand -hex 32, exactly as
# upstream's hosting/.env instructs; never committed, never reused).
# Rotating any of them later breaks existing data access or logs out
# every user, so an existing .env is preserved verbatim on reinstall
# and only chmodded. The file is written under a restrictive umask so
# it is never briefly world-readable.
if [[ ! -e "${BUDIBASE_DIR}/.env" ]]; then
  api_encryption_key="$(openssl rand -hex 32)"
  jwt_secret="$(openssl rand -hex 32)"
  internal_api_key="$(openssl rand -hex 32)"
  minio_secret_key="$(openssl rand -hex 32)"
  couch_db_password="$(openssl rand -hex 32)"
  redis_password="$(openssl rand -hex 32)"
  litellm_master_key="$(openssl rand -hex 32)"
  litellm_salt_key="$(openssl rand -hex 32)"
  litellm_db_password="$(openssl rand -hex 32)"
  for _secret in "${api_encryption_key}" "${jwt_secret}" "${internal_api_key}" \
    "${minio_secret_key}" "${couch_db_password}" "${redis_password}" \
    "${litellm_master_key}" "${litellm_salt_key}" "${litellm_db_password}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Budibase secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${BUDIBASE_DIR}/.env"
# Budibase runtime configuration (upstream hosting/.env shape).
# Secrets below are generated per install; keep this file mode 0600.
MAIN_PORT=80
BUDIBASE_ENVIRONMENT=PRODUCTION

# Image pins (Compose interpolation; moved only by budibase-update)
BUDIBASE_VERSION=${BUDIBASE_VERSION}
APPS_DIGEST=${BUDIBASE_APPS_DIGEST}
WORKER_DIGEST=${BUDIBASE_WORKER_DIGEST}
PROXY_DIGEST=${BUDIBASE_PROXY_DIGEST}
LITELLM_VERSION=${BUDIBASE_LITELLM_VERSION}
LITELLM_DIGEST=${BUDIBASE_LITELLM_DIGEST}

# Secrets pertaining to the system (generated; do not commit)
API_ENCRYPTION_KEY=${api_encryption_key}
JWT_SECRET=${jwt_secret}
INTERNAL_API_KEY=${internal_api_key}
MINIO_ACCESS_KEY=budibase
MINIO_SECRET_KEY=${minio_secret_key}
COUCH_DB_USER=budibase
COUCH_DB_PASSWORD=${couch_db_password}
REDIS_PASSWORD=${redis_password}
REDIS_USERNAME=
LITELLM_MASTER_KEY=${litellm_master_key}
LITELLM_SALT_KEY=${litellm_salt_key}
LITELLM_DB_NAME=litellm
LITELLM_DB_USER=llmproxy
LITELLM_DB_PASSWORD=${litellm_db_password}

# Optional: preset first admin (empty = create it in the setup wizard),
# plugin bundle directory, and the Gemini key for Budibase AI features.
BB_ADMIN_USER_EMAIL=
BB_ADMIN_USER_PASSWORD=
PLUGINS_DIR=
GEMINI_API_KEY=
EOF
  )
  chmod 0600 "${BUDIBASE_DIR}/.env"
fi
chmod 0600 "${BUDIBASE_DIR}/.env"
msg_ok "Created Budibase Config"

# LiteLLM configuration, verbatim from upstream hosting/litellm_config.yaml
# at v4.5.0 (SHA-256 of the upstream file:
# 226aa2c401625e2ae45ad01e99d12d9d2ba56140398a43e95dbd374a22e33195).
# budibase-update refreshes it from the target release at update time.
cat >"${BUDIBASE_DIR}/litellm_config.yaml" <<'EOF'
general_settings:
  store_model_in_db: true
  store_prompts_in_spend_logs: true
  enable_mcp_registry: false

credential_list:
  - credential_name: budibase-gemini
    credential_values:
      api_key: os.environ/GEMINI_API_KEY
    credential_info:
      custom_llm_provider: gemini

model_list:
  - model_name: budibase-gemini-file-search
    litellm_params:
      model: gemini/gemini-3.8-flash
      litellm_credential_name: budibase-gemini

litellm_settings:
  drop_params: true
  extra_spend_tag_headers:
    - "x-litellm-tags"
  disable_add_user_agent_to_request_tags: true
  num_retries: 3
  retry_after: 5
  retry_policy:
    RateLimitErrorRetries: 4
EOF
chmod 0644 "${BUDIBASE_DIR}/litellm_config.yaml"

# The full upstream v4.5.0 stack (see the header comment for the four
# documented adaptations). State lives in the named volumes
# couchdb3_data, minio_data, redis_data and litellm_data exactly as
# upstream defines them; they are created by Compose on first start
# and are never removed by this installer or the updater.
cat >"${BUDIBASE_DIR}/docker-compose.yml" <<'EOF2'
# Budibase self-hosted production stack (upstream hosting/docker-compose.yaml
# at v4.5.0, with every image digest-pinned — see install script header).
services:
  app-service:
    restart: unless-stopped
    image: budibase/apps:v${BUDIBASE_VERSION}@${APPS_DIGEST}
    container_name: bbapps
    environment:
      SELF_HOSTED: 1
      COUCH_DB_URL: http://${COUCH_DB_USER}:${COUCH_DB_PASSWORD:?Set a unique COUCH_DB_PASSWORD in .env}@couchdb-service:5984
      WORKER_URL: http://worker-service:4003
      MINIO_URL: http://minio-service:9000
      MINIO_ACCESS_KEY: ${MINIO_ACCESS_KEY}
      MINIO_SECRET_KEY: ${MINIO_SECRET_KEY:?Set a unique MINIO_SECRET_KEY in .env}
      INTERNAL_API_KEY: ${INTERNAL_API_KEY:?Set a unique INTERNAL_API_KEY in .env}
      BUDIBASE_ENVIRONMENT: ${BUDIBASE_ENVIRONMENT}
      PORT: 4002
      API_ENCRYPTION_KEY: ${API_ENCRYPTION_KEY:?Set a unique API_ENCRYPTION_KEY in .env}
      JWT_SECRET: ${JWT_SECRET:?Set a unique JWT_SECRET in .env}
      LOG_LEVEL: info
      ENABLE_ANALYTICS: "true"
      REDIS_URL: redis-service:6379
      REDIS_PASSWORD: ${REDIS_PASSWORD:?Set a unique REDIS_PASSWORD in .env}
      REDIS_USERNAME: ${REDIS_USERNAME:-}
      LITELLM_URL: http://litellm-service:4000
      LITELLM_MASTER_KEY: ${LITELLM_MASTER_KEY:?Set a unique LITELLM_MASTER_KEY in .env}
      BB_ADMIN_USER_EMAIL: ${BB_ADMIN_USER_EMAIL}
      BB_ADMIN_USER_PASSWORD: ${BB_ADMIN_USER_PASSWORD}
      PASSWORD_MIN_LENGTH: ${PASSWORD_MIN_LENGTH:-12}
      PASSWORD_MAX_LENGTH: ${PASSWORD_MAX_LENGTH:-512}
      PASSWORD_REGEX: ${PASSWORD_REGEX:-}
      PASSWORD_REGEX_ERROR_MESSAGE: ${PASSWORD_REGEX_ERROR_MESSAGE:-}
      PLUGINS_DIR: ${PLUGINS_DIR}
      OFFLINE_MODE: ${OFFLINE_MODE:-}
    depends_on:
      - worker-service
      - redis-service
      - litellm-service

  worker-service:
    restart: unless-stopped
    image: budibase/worker:v${BUDIBASE_VERSION}@${WORKER_DIGEST}
    container_name: bbworker
    environment:
      SELF_HOSTED: 1
      PORT: 4003
      CLUSTER_PORT: ${MAIN_PORT}
      API_ENCRYPTION_KEY: ${API_ENCRYPTION_KEY:?Set a unique API_ENCRYPTION_KEY in .env}
      JWT_SECRET: ${JWT_SECRET:?Set a unique JWT_SECRET in .env}
      MINIO_ACCESS_KEY: ${MINIO_ACCESS_KEY}
      MINIO_SECRET_KEY: ${MINIO_SECRET_KEY:?Set a unique MINIO_SECRET_KEY in .env}
      MINIO_URL: http://minio-service:9000
      APPS_URL: http://app-service:4002
      COUCH_DB_USERNAME: ${COUCH_DB_USER}
      COUCH_DB_PASSWORD: ${COUCH_DB_PASSWORD:?Set a unique COUCH_DB_PASSWORD in .env}
      COUCH_DB_URL: http://${COUCH_DB_USER}:${COUCH_DB_PASSWORD:?Set a unique COUCH_DB_PASSWORD in .env}@couchdb-service:5984
      INTERNAL_API_KEY: ${INTERNAL_API_KEY:?Set a unique INTERNAL_API_KEY in .env}
      REDIS_URL: redis-service:6379
      REDIS_PASSWORD: ${REDIS_PASSWORD:?Set a unique REDIS_PASSWORD in .env}
      REDIS_USERNAME: ${REDIS_USERNAME:-}
      LITELLM_URL: http://litellm-service:4000
      LITELLM_MASTER_KEY: ${LITELLM_MASTER_KEY:?Set a unique LITELLM_MASTER_KEY in .env}
      OFFLINE_MODE: ${OFFLINE_MODE:-}
      PASSWORD_MIN_LENGTH: ${PASSWORD_MIN_LENGTH:-12}
      PASSWORD_MAX_LENGTH: ${PASSWORD_MAX_LENGTH:-512}
      PASSWORD_REGEX: ${PASSWORD_REGEX:-}
      PASSWORD_REGEX_ERROR_MESSAGE: ${PASSWORD_REGEX_ERROR_MESSAGE:-}
    depends_on:
      - redis-service
      - minio-service
      - litellm-service

  minio-service:
    restart: unless-stopped
    image: budibase/minio:final@sha256:9749645efb5f27c7f5ac636acf4bad0f149ee907341acf8c7e2744b8d531ef72
    volumes:
      - minio_data:/data
    environment:
      MINIO_ACCESS_KEY: ${MINIO_ACCESS_KEY}
      MINIO_SECRET_KEY: ${MINIO_SECRET_KEY:?Set a unique MINIO_SECRET_KEY in .env}
      MINIO_BROWSER: "off"
    command: server /data --console-address ":9001"
    healthcheck:
      test: "timeout 5s bash -c ':> /dev/tcp/127.0.0.1/9000' || exit 1"
      interval: 30s
      timeout: 20s
      retries: 3

  proxy-service:
    restart: unless-stopped
    ports:
      - "${MAIN_PORT}:10000"
    container_name: bbproxy
    image: budibase/proxy:v${BUDIBASE_VERSION}@${PROXY_DIGEST}
    environment:
      - PROXY_RATE_LIMIT_WEBHOOKS_PER_SECOND=10
      - PROXY_RATE_LIMIT_API_PER_SECOND=50
      - APPS_UPSTREAM_URL=http://app-service:4002
      - WORKER_UPSTREAM_URL=http://worker-service:4003
      - MINIO_UPSTREAM_URL=http://minio-service:9000
      - COUCHDB_UPSTREAM_URL=http://couchdb-service:5984
      - RESOLVER=127.0.0.11
    depends_on:
      - minio-service
      - worker-service
      - app-service
      - couchdb-service

  couchdb-service:
    restart: unless-stopped
    image: budibase/database:2.1.0@sha256:d90f656261c9fdccae7f15e73639103bf857b2897f105c4f81711ecd1234dd28
    environment:
      - COUCHDB_PASSWORD=${COUCH_DB_PASSWORD:?Set a unique COUCH_DB_PASSWORD in .env}
      - COUCHDB_USER=${COUCH_DB_USER}
      - TARGETBUILD=docker-compose
      - DATA_DIR=/data
    volumes:
      - couchdb3_data:/data

  redis-service:
    restart: unless-stopped
    image: redis:8@sha256:e490f9a6ba3361161b216cfd6f2fc4126c6e41d63b4c3611fb36dd3f14757030
    command: redis-server --requirepass "${REDIS_PASSWORD:?Set a unique REDIS_PASSWORD in .env}"
    volumes:
      - redis_data:/data

  litellm-service:
    restart: unless-stopped
    image: ghcr.io/berriai/litellm:v${LITELLM_VERSION}@${LITELLM_DIGEST}
    volumes:
      - /opt/budibase/litellm_config.yaml:/app/config.yaml
    environment:
      DATABASE_URL: "postgresql://${LITELLM_DB_USER}:${LITELLM_DB_PASSWORD:?Set a unique LITELLM_DB_PASSWORD in .env}@litellm-db:5432/${LITELLM_DB_NAME}"
      STORE_MODEL_IN_DB: "True"
      LITELLM_REASONING_AUTO_SUMMARY: "true"
      LITELLM_MASTER_KEY: ${LITELLM_MASTER_KEY:?Set a unique LITELLM_MASTER_KEY in .env}
      LITELLM_SALT_KEY: ${LITELLM_SALT_KEY:?Set a unique LITELLM_SALT_KEY in .env}
      GEMINI_API_KEY: ${GEMINI_API_KEY:-}
    command: ["--config", "/app/config.yaml"]
    depends_on:
      - litellm-db
    healthcheck:
      test:
        [
          "CMD-SHELL",
          'python -c "import urllib.request; urllib.request.urlopen(''http://localhost:4000/health/liveliness'')"',
        ]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s

  litellm-db:
    restart: unless-stopped
    image: postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a
    environment:
      POSTGRES_DB: ${LITELLM_DB_NAME}
      POSTGRES_USER: ${LITELLM_DB_USER}
      POSTGRES_PASSWORD: ${LITELLM_DB_PASSWORD:?Set a unique LITELLM_DB_PASSWORD in .env}
    volumes:
      - litellm_data:/var/lib/postgresql/data
    healthcheck:
      test:
        ["CMD-SHELL", "pg_isready -d ${LITELLM_DB_NAME} -U ${LITELLM_DB_USER}"]
      interval: 1s
      timeout: 5s
      retries: 10

volumes:
  couchdb3_data:
    driver: local
  minio_data:
    driver: local
  redis_data:
    driver: local
  litellm_data:
    driver: local
EOF2
chmod 0644 "${BUDIBASE_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by budibase-update).
for _digest in "${BUDIBASE_APPS_DIGEST}" "${BUDIBASE_WORKER_DIGEST}" \
  "${BUDIBASE_PROXY_DIGEST}" "${BUDIBASE_LITELLM_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${BUDIBASE_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Budibase ${BUDIBASE_VERSION} configuration"

msg_info "Creating Budibase Updater"
# budibase-update is the one path install and /usr/bin/update share:
# it resolves the target Budibase release and every versioned image
# digest (Docker Hub for apps/worker/proxy, GHCR for LiteLLM, whose
# version comes from hosting/litellm-version.json at that release),
# pulls the new images BEFORE touching the running stack, stops the
# stack, snapshots .env/docker-compose.yml/litellm_config.yaml,
# moves only the version/digest pins in .env (plus the refreshed
# litellm_config.yaml from the target release), and restarts the
# stack, verifying the proxy answers afterwards. On failure after
# the pin moved, the previous pin and config are restored and the
# stack is brought back best-effort. The named volumes are never
# copied, removed or auto-restored: a release that migrated CouchDB
# data cannot be rolled back by pin alone — see the snapshot note in
# the updater. The static infrastructure pins (MinIO, CouchDB
# database, Redis, PostgreSQL) are deliberately not moved here; bump
# them in docker-compose.yml manually after review.
cat <<'BUPDATE' >/usr/local/bin/budibase-update
#!/usr/bin/env bash
# Usage: budibase-update [latest | X.Y.Z]
set -euo pipefail

BUDIBASE_DIR="/opt/budibase"
COMPOSE_FILE="${BUDIBASE_DIR}/docker-compose.yml"
ENV_FILE="${BUDIBASE_DIR}/.env"
CONFIG_FILE="${BUDIBASE_DIR}/litellm_config.yaml"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/budibase-update.lock"
if ! flock -n 9; then
  echo "ERROR: another budibase-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" && -f "${CONFIG_FILE}" ]] || {
  echo "ERROR: no Budibase installation found at ${BUDIBASE_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p budibase --project-directory "${BUDIBASE_DIR}" -f "${COMPOSE_FILE}" "$@"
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

# resolve_dh_digest REPO TAG: manifest digest of REPO:TAG via the
# public Docker Hub token flow (anonymous pull token -> manifest
# HEAD). Fails closed: any unparseable/missing digest aborts.
resolve_dh_digest() {
  local repo="$1" tag="$2" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# resolve_ghcr_digest TAG: manifest digest of
# ghcr.io/berriai/litellm:TAG via the public GHCR token flow.
resolve_ghcr_digest() {
  local tag="$1" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:berriai/litellm:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/berriai/litellm/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# Any HTTP response from the proxy on the published loopback port
# counts as ready (the builder root is not a health endpoint).
wait_for_http() {
  local port="$1"
  local deadline=$((SECONDS + 300))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    if [[ -n "${code}" && "${code}" != "000" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

previous_version="$(env_get BUDIBASE_VERSION)"
previous_apps_digest="$(env_get APPS_DIGEST)"
previous_worker_digest="$(env_get WORKER_DIGEST)"
previous_proxy_digest="$(env_get PROXY_DIGEST)"
previous_litellm_version="$(env_get LITELLM_VERSION)"
previous_litellm_digest="$(env_get LITELLM_DIGEST)"
[[ "${previous_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Budibase version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
for _digest in "${previous_apps_digest}" "${previous_worker_digest}" \
  "${previous_proxy_digest}" "${previous_litellm_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done
main_port="$(env_get MAIN_PORT)"
[[ "${main_port}" =~ ^[0-9]+$ ]] || main_port=80

requested="${1:-latest}"
version="${requested#v}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://api.github.com/repos/Budibase/budibase/releases/latest |
    jq -r '.tag_name // empty')" || version=""
  version="${version#v}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Budibase release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet budibase 2>/dev/null; then
    if ! wait_for_http "${main_port}"; then
      echo "Budibase ${version} is installed but the proxy is not answering; restarting once"
      systemctl restart budibase || {
        echo "ERROR: restarting the budibase service failed; see journalctl -u budibase" >&2
        exit 1
      }
      wait_for_http "${main_port}" || {
        echo "ERROR: Budibase ${version} did not become ready after restart; see journalctl -u budibase" >&2
        exit 1
      }
    fi
    echo "Budibase ${version} is already installed and ready"
  else
    echo "Budibase ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate CouchDB data in place, after
# which the older release cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Budibase ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new digest and the target release's LiteLLM config
# BEFORE touching the running stack; anything unparseable fails
# closed and leaves the installed release serving.
new_apps_digest="$(resolve_dh_digest budibase/apps "v${version}")" || new_apps_digest=""
new_worker_digest="$(resolve_dh_digest budibase/worker "v${version}")" || new_worker_digest=""
new_proxy_digest="$(resolve_dh_digest budibase/proxy "v${version}")" || new_proxy_digest=""
new_litellm_version="$(curl -fsSL "${CURL_OPTS[@]}" \
  "https://raw.githubusercontent.com/Budibase/budibase/v${version}/hosting/litellm-version.json" |
  jq -r '.version // empty')" || new_litellm_version=""
[[ "${new_litellm_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || new_litellm_version=""
new_litellm_digest=""
if [[ -n "${new_litellm_version}" ]]; then
  new_litellm_digest="$(resolve_ghcr_digest "v${new_litellm_version}")" || new_litellm_digest=""
fi
for _digest in "${new_apps_digest}" "${new_worker_digest}" \
  "${new_proxy_digest}" "${new_litellm_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Budibase ${version}; leaving ${previous_version} unchanged" >&2
    exit 1
  }
done

new_config_tmp="$(mktemp)" || {
  echo "ERROR: could not create a temporary file for the LiteLLM config; leaving ${previous_version} unchanged" >&2
  exit 1
}
cleanup_tmp() {
  if [[ -n "${new_config_tmp:-}" && -f "${new_config_tmp}" ]]; then
    rm -f "${new_config_tmp}"
  fi
}
trap cleanup_tmp EXIT
if ! curl -fsSL "${CURL_OPTS[@]}" --remove-on-error -o "${new_config_tmp}" \
  "https://raw.githubusercontent.com/Budibase/budibase/v${version}/hosting/litellm_config.yaml"; then
  echo "ERROR: could not download hosting/litellm_config.yaml at Budibase v${version}; leaving ${previous_version} unchanged" >&2
  exit 1
fi
grep -q '^model_list:' "${new_config_tmp}" || {
  echo "ERROR: downloaded litellm_config.yaml at Budibase v${version} does not look like a LiteLLM config; leaving ${previous_version} unchanged" >&2
  exit 1
}

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Budibase ${previous_version} -> ${version}"
for _image in \
  "budibase/apps:v${version}@${new_apps_digest}" \
  "budibase/worker:v${version}@${new_worker_digest}" \
  "budibase/proxy:v${version}@${new_proxy_digest}" \
  "ghcr.io/berriai/litellm:v${new_litellm_version}@${new_litellm_digest}"; do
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
  echo "ERROR: ${why}; rolling the Budibase pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set BUDIBASE_VERSION "${previous_version}" || true
  env_set APPS_DIGEST "${previous_apps_digest}" || true
  env_set WORKER_DIGEST "${previous_worker_digest}" || true
  env_set PROXY_DIGEST "${previous_proxy_digest}" || true
  env_set LITELLM_VERSION "${previous_litellm_version}" || true
  env_set LITELLM_DIGEST "${previous_litellm_digest}" || true
  if [[ -n "${backup_dir}" && -f "${backup_dir}/litellm_config.yaml" ]]; then
    cp -a "${backup_dir}/litellm_config.yaml" "${CONFIG_FILE}" || true
  fi
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `compose up -d` recreates
    # from the restored pin; a failure here leaves the old pin recorded
    # and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart budibase >/dev/null 2>&1 || true
  fi
  cleanup_tmp
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The CouchDB/MinIO/Redis/LiteLLM volumes were preserved and never removed. If ${version} migrated CouchDB data before failing, the restored ${previous_version} pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file, LiteLLM
# config). Honest scope: this snapshot does NOT contain the CouchDB,
# MinIO, Redis or LiteLLM database data — that lives in Docker named
# volumes, which are preserved untouched (never copied here, never
# removed, no `down -v` anywhere). Back those volumes up yourself
# (e.g. stop the stack and tar each volume) before updating if you
# need a data-level rollback. A failed stop aborts before the copy:
# never snapshot a live stack.
recovery_needed=1
systemctl stop budibase
backup_dir="${BUDIBASE_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
cp -a "${CONFIG_FILE}" "${backup_dir}/litellm_config.yaml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins (and the refreshed LiteLLM config from the
# target release). Secrets in .env are never rewritten by env_set.
mv -f "${new_config_tmp}" "${CONFIG_FILE}"
chmod 0644 "${CONFIG_FILE}"
new_config_tmp=""
env_set BUDIBASE_VERSION "${version}" || { echo "ERROR: failed to pin BUDIBASE_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set APPS_DIGEST "${new_apps_digest}" || { echo "ERROR: failed to pin APPS_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set WORKER_DIGEST "${new_worker_digest}" || { echo "ERROR: failed to pin WORKER_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set PROXY_DIGEST "${new_proxy_digest}" || { echo "ERROR: failed to pin PROXY_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set LITELLM_VERSION "${new_litellm_version}" || { echo "ERROR: failed to pin LITELLM_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set LITELLM_DIGEST "${new_litellm_digest}" || { echo "ERROR: failed to pin LITELLM_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart budibase || {
  echo "ERROR: restarting the budibase service on ${version} failed; see journalctl -u budibase" >&2
  exit 1
}
main_port="$(env_get MAIN_PORT)"
[[ "${main_port}" =~ ^[0-9]+$ ]] || main_port=80
wait_for_http "${main_port}" || {
  echo "ERROR: Budibase ${version} did not become ready on port ${main_port}; see journalctl -u budibase and docker compose -p budibase --project-directory ${BUDIBASE_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Budibase to ${version}"
BUPDATE
chmod +x /usr/local/bin/budibase-update
msg_ok "Created Budibase Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/budibase.service <<'EOF'
[Unit]
Description=Budibase low-code platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/budibase
ExecStart=/usr/bin/docker compose -p budibase --project-directory /opt/budibase -f /opt/budibase/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p budibase --project-directory /opt/budibase -f /opt/budibase/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Budibase Docker Images"
$STD docker compose -p budibase --project-directory "${BUDIBASE_DIR}" -f "${BUDIBASE_DIR}/docker-compose.yml" pull
msg_ok "Pulled Budibase Docker Images"

msg_info "Starting Budibase Service"
$STD systemctl enable --now budibase
msg_ok "Started Budibase Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the proxy answers on the published loopback port before
# claiming success; first-boot service startup and CouchDB
# initialisation happen inside this window.
BUDIBASE_MAIN_PORT="$(sed -n 's/^MAIN_PORT=//p' "${BUDIBASE_DIR}/.env" | head -n 1)"
[[ "${BUDIBASE_MAIN_PORT}" =~ ^[0-9]+$ ]] || BUDIBASE_MAIN_PORT=80
msg_info "Waiting for Budibase proxy on port ${BUDIBASE_MAIN_PORT}"
if ! budibase_wait_for_http "${BUDIBASE_MAIN_PORT}"; then
  msg_error "Budibase did not become reachable on port ${BUDIBASE_MAIN_PORT} (check: journalctl -u budibase -n 50; docker compose -p budibase --project-directory ${BUDIBASE_DIR} logs)"
  exit 1
fi
msg_ok "Budibase is ready"

msg_info "Next step: open the URL and complete the initial Budibase setup to create the first administrator account (no default credentials are created). Optional before first start only: set BB_ADMIN_USER_EMAIL/BB_ADMIN_USER_PASSWORD in ${BUDIBASE_DIR}/.env and restart budibase; set GEMINI_API_KEY there to enable Budibase AI (Gemini) features."

motd_ssh
customize
cleanup_lxc
