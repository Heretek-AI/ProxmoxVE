#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/streetwriters/notesnook-sync-server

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

# Notesnook self-hosting is documented by upstream only as the Docker
# Compose stack in streetwriters/notesnook-sync-server (re-verified
# 2026-12-15 against release v1.0-beta.54, commit e90f4ed6d770,
# SHA-256 of the upstream docker-compose.yml:
# 6b8e5666a3539baf76d3683040dee4e861538353fa41ac64e878301e53f9b0d5):
# a validate one-shot (env gate), MongoDB 7.0 as a single-node replica
# set rs0 (notesnook-db), the Silo S3-compatible attachments store
# (notesnook-s3) plus its bucket-bootstrap one-shot (setup-s3), three
# .NET servers (identity-server 8264, notesnook-server 5264,
# sse-server 7264 - each also derives a WAMP listener at port+1 and a
# hardcoded metrics listener, 5067 for the sync server and 5068 for
# identity), the monograph published-notes web app (monograph-server,
# host 6264 to container 3000) and an autoheal Docker-socket watcher.
# This installer deploys that same always-on stack with Docker Compose
# inside the LXC. The compose file embedded below is upstream
# v1.0-beta.54's docker-compose.yml with only these adaptations:
#   1. every image is pinned by tag AND digest (upstream leaves
#      vandot/alpine-bash, the three streetwriters .NET images,
#      monograph and autoheal on floating :latest, and mongo/silo/mc
#      on floating tags); the floating images take their tag/digest
#      from .env so the updater can bump and roll back the pin
#      without editing the compose file, while the tag-pinned
#      infrastructure images carry their literal digests inline;
#   2. the four extras-profile services (setup-themes, themes-server,
#      cors-proxy, inbox-api, upstream :latest images) are omitted:
#      they are optional (custom themes, link unfurling and an inbox
#      sidecar), not needed for client sync, and this installer stays
#      to the upstream default (no --profile) deployment. The
#      themesdata volume is still declared so enabling them later
#      with an operator-supplied compose override needs no migration;
#   3. NOTESNOOK_API_SECRET and the Silo root credentials upstream
#      requires for the attachments bucket are generated per install
#      (openssl rand -hex 32 for the API secret, exactly as upstream's
#      self-hosting guide instructs) into /opt/notesnook/.env
#      (mode 0600, never committed) instead of being left unset or at
#      a well-known value; MINIO_ROOT_USER defaults to notesnookadmin
#      and MINIO_ROOT_PASSWORD is generated (hex 32, Silo requires at
#      least 8 characters);
#   4. the five public URLs (sync API, auth, SSE, monograph,
#      attachments) are generated from the var_notesnook_*_url inputs
#      when the operator sets them, otherwise from the container IP
#      and the upstream published ports, so the stack validates on a
#      trusted LAN before a proxy is fronted. All ports are published
#      on LAN interfaces exactly as upstream publishes them: the three
#      .NET servers bind ListenAnyIP with no host knob (upstream has
#      no loopback bind option), so there is no honest loopback-only
#      deployment - put an HTTPS reverse proxy or tunnel in front;
#   5. the monograph healthcheck probe throws instead of calling the
#      process exit function upstream uses - an unhandled throw and a
#      rejected fetch both make bun exit non-zero, so the probe
#      semantics (healthy only on HTTP 200 from /api/health) are
#      identical.
# There is no trimmed variant: without the MongoDB replica set, the
# identity server, the SSE server, monograph and the S3 store the
# upstream clients refuse to register (they validate all four server
# URLs together) and the sync server cannot serve a request. Docker
# runs inside this unprivileged LXC (nesting/keyctl are enabled by
# ct/notesnook.sh); no host Docker socket is passed through - except
# autoheal's, which is upstream's own design and is confined to this
# container's Docker.
NOTESNOOK_DIR="/opt/notesnook"

# Pinned to upstream v1.0-beta.54 (the newest upstream release at the
# time of writing; streetwriters/notesnook-sync-server publishes every
# release as a prerelease with zero assets - the Docker images are the
# distribution, and the :latest tags below carried these digests when
# re-verified 2026-12-15 via the registry manifest APIs). The
# tag-pinned infrastructure digests are recorded here for reference
# and carried inline in the compose file; the updater does not move
# them (bump them in docker-compose.yml manually after review).
# Re-verify every digest before bumping:
#   vandot/alpine-bash:latest, mongo:7.0.12,
#   pgsty/silo:RELEASE.2026-09-16T00-00-00Z,
#   pgsty/mc:RELEASE.2026-09-13T00-00-00Z (Docker Hub);
#   streetwriters/identity:latest, streetwriters/notesnook-sync:latest,
#   streetwriters/sse:latest, streetwriters/monograph:latest,
#   willfarrell/autoheal:latest (Docker Hub).
NOTESNOOK_RELEASE="v1.0-beta.54"
VALIDATE_PINNED_DIGEST="sha256:1c1a1e5dcfb35eca7094b63705902535555d60e176871310d19f15980dccd006"
IDENTITY_PINNED_DIGEST="sha256:75fa77f050ad62747ba30e7c08562616706fa597a11359a26ef8b4be22f392ed"
SYNC_PINNED_DIGEST="sha256:d8aaa29ce8dadf575b3c83f2fbb1d8a4e591cf3f6e6035d45296504444af2e49"
SSE_PINNED_DIGEST="sha256:d1e7babec9dbe16594b7b2f31ea49d32b8709a89fb71ca1b85f1507e7c79a88f"
MONOGRAPH_PINNED_DIGEST="sha256:1b7fcf885c8d3cb33ba74354ee32970430f7a6e992de96b61de2e8a310330a66"
AUTOHEAL_PINNED_DIGEST="sha256:68b15c9ac0dc393cf2353ed55f998c710a8355493bcdad038bf372592d956c76"

# Plain-network scheme for loopback probes and internal service
# URLs only; every download from the public internet uses HTTPS.
notesnook_scheme="http"

# Bounded probe: the sync server health endpoint upstream's own
# compose healthcheck runs inside the container (GET /health on 5264)
# must answer HTTP 200 before success is claimed. First boot
# bootstraps the MongoDB replica set and the S3 bucket inside this
# window.
notesnook_wait_for_health() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "${notesnook_scheme}://127.0.0.1:5264/health" >/dev/null 2>&1; then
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

# --- Notesnook public URLs -------------------------------------------------
# The Notesnook apps validate four server URLs together (sync, auth,
# SSE, monograph) plus the attachments origin the sync server mints
# signed URLs from; fewer than all of them reachable means the client
# cannot save the server settings. Set var_notesnook_sync_url,
# var_notesnook_auth_url, var_notesnook_sse_url,
# var_notesnook_monograph_url and var_notesnook_attachments_url to
# bare HTTPS origins (for example https://notes.example.com) before
# creating the container when a TLS reverse proxy or tunnel will serve
# Notesnook under those origins; their DNS must point at this container
# (or at the proxy in front of it). Without a variable the container's
# first IPv4 address is used with the plain-network scheme and the
# upstream port.
notesnook_is_valid_ipv4() {
  local octet candidate="$1"
  [[ "${candidate}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a parts=()
  local old_ifs="${IFS}"
  IFS='.'
  read -ra parts <<<"${candidate}"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

# notesnook_public_url VARNAME VALUE DEFAULTPORT LABEL: validate VALUE
# as a bare http(s) origin (no path, query, fragment or credentials)
# and print the URL with any trailing slash removed. An empty VALUE
# falls back to the plain-network scheme with the container IP and
# DEFAULTPORT.
notesnook_public_url() {
  local varname="$1" value="${2:-}" default_port="$3" label="$4"
  local hostport host port=""
  if [[ -z "${value}" ]]; then
    printf '%s://%s:%s' "${notesnook_scheme}" "${NOTESNOOK_IP}" "${default_port}"
    return 0
  fi
  value="${value%/}"
  if [[ ! "${value}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
    msg_error "Invalid ${varname}: ${value} (${label} URL must be a bare origin such as https://notes.example.com, no path, query or credentials)"
    return 1
  fi
  hostport="${value#*://}"
  host="${hostport%%:*}"
  if [[ "${hostport}" == *:* ]]; then
    port="${hostport##*:}"
  fi
  if [[ -n "${port}" ]] && ((10#${port} < 1 || 10#${port} > 65535)); then
    msg_error "Invalid ${varname} port: ${port} (expected 1-65535)"
    return 1
  fi
  # A numeric dotted host must be a real IPv4 address (999.999.1.1 is
  # not a hostname either); anything else must be a DNS hostname.
  if notesnook_is_valid_ipv4 "${host}"; then
    :
  elif [[ ! "${host}" =~ ^[0-9.]+$ &&
    "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    :
  else
    msg_error "Invalid ${varname} host: ${host} (expected a DNS hostname or IPv4 address)"
    return 1
  fi
  printf '%s' "${value}"
}

notesnook_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
  grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
if [[ -z "${notesnook_ip}" ]]; then
  msg_error "Could not determine this container's IP address; set var_notesnook_sync_url, var_notesnook_auth_url, var_notesnook_sse_url, var_notesnook_monograph_url and var_notesnook_attachments_url to the public HTTPS origins and re-create."
  exit 1
fi
NOTESNOOK_IP="${notesnook_ip}"

if ! NOTESNOOK_SYNC_URL="$(notesnook_public_url var_notesnook_sync_url "${var_notesnook_sync_url:-}" 5264 "sync server")"; then exit 1; fi
if ! NOTESNOOK_AUTH_URL="$(notesnook_public_url var_notesnook_auth_url "${var_notesnook_auth_url:-}" 8264 "auth server")"; then exit 1; fi
if ! NOTESNOOK_SSE_URL="$(notesnook_public_url var_notesnook_sse_url "${var_notesnook_sse_url:-}" 7264 "events/SSE server")"; then exit 1; fi
if ! NOTESNOOK_MONOGRAPH_URL="$(notesnook_public_url var_notesnook_monograph_url "${var_notesnook_monograph_url:-}" 6264 "monograph")"; then exit 1; fi
if ! NOTESNOOK_ATTACHMENTS_URL="$(notesnook_public_url var_notesnook_attachments_url "${var_notesnook_attachments_url:-}" 9000 "attachments")"; then exit 1; fi

# notesnook_app_url is the web-app origin the servers build redirect
# URLs from (email confirmation, password reset). There is no separate
# Notesnook web client service in this stack, so it defaults to the
# sync URL; email flows are inert until SMTP is configured anyway.
NOTESNOOK_APP_URL="${NOTESNOOK_SYNC_URL}"

if [[ "${NOTESNOOK_SYNC_URL}" == "${notesnook_scheme}://"* || "${NOTESNOOK_AUTH_URL}" == "${notesnook_scheme}://"* ||
  "${NOTESNOOK_SSE_URL}" == "${notesnook_scheme}://"* || "${NOTESNOOK_MONOGRAPH_URL}" == "${notesnook_scheme}://"* ||
  "${NOTESNOOK_ATTACHMENTS_URL}" == "${notesnook_scheme}://"* ]]; then
  msg_warn "A Notesnook public URL uses plain HTTP: the application servers have no TLS listener of their own, so front all five ports (5264 sync, 8264 auth, 7264 SSE, 6264 monograph, 9000 attachments) with an HTTPS reverse proxy or tunnel before exposing this container to untrusted networks - browser and mobile clients require HTTPS, and clients validate all four server URLs together"
fi

# --- Notesnook instance name and version inputs ----------------------------
# var_notesnook_instance_name is exported by ct/notesnook.sh so it
# reaches this script through lxc-attach. It is only used when a fresh
# .env is created; an existing .env keeps its INSTANCE_NAME verbatim.
NOTESNOOK_INSTANCE_NAME="${var_notesnook_instance_name:-self-hosted-notesnook-instance}"
if [[ ! "${NOTESNOOK_INSTANCE_NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]]; then
  msg_error "Invalid var_notesnook_instance_name: ${NOTESNOOK_INSTANCE_NAME} (expected 1-63 characters of letters, digits, dot, underscore or hyphen, starting alphanumeric)"
  exit 1
fi

# var_notesnook_version is exported by ct/notesnook.sh so it reaches
# this script through lxc-attach. The initial install always installs
# the pinned release above (its digests are recorded here and
# verified); a non-empty var_notesnook_version is honoured later by
# /usr/bin/update (notesnook-update resolves that release and its
# floating-image digests live), never silently ignored. A malformed
# value fails the install here instead of failing obscurely at update
# time.
requested_version="${var_notesnook_version:-}"
NOTESNOOK_REQUESTED="${requested_version#v}"
if [[ -n "${requested_version}" && "${requested_version}" != "latest" &&
  ! "${NOTESNOOK_REQUESTED}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?-beta\.[0-9]+$ ]]; then
  msg_error "Invalid var_notesnook_version: ${var_notesnook_version} (expected empty, 'latest' or [v]X.Y.Z-beta.N)"
  exit 1
fi
if [[ -n "${requested_version}" && "${requested_version}" != "latest" ]]; then
  msg_warn "var_notesnook_version=${var_notesnook_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Notesnook ${NOTESNOOK_RELEASE}, then run update to move to ${NOTESNOOK_REQUESTED}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Notesnook ${NOTESNOOK_RELEASE}"
install -d -m 0755 "${NOTESNOOK_DIR}" "${NOTESNOOK_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: NOTESNOOK_API_SECRET signs and validates auth tokens (it
# cannot be changed later without invalidating every issued token),
# and MINIO_ROOT_PASSWORD is the Silo root credential the sync server
# uses to mint signed attachment URLs (it is applied by Silo only when
# it creates the s3data volume; changing it later locks the sync
# server out of the attachments bucket). Generate a fresh
# high-entropy value per secret (openssl rand -hex, exactly as
# upstream's self-hosting guide instructs for the API secret; never
# committed, never reused). An existing .env is preserved verbatim on
# reinstall and only chmodded. The file is written under a restrictive
# umask so it is never briefly world-readable. SMTP and Twilio values
# stay empty: without SMTP, email-based 2FA codes and password-reset
# emails are not sent and newly created users must switch 2FA to an
# authenticator app (upstream's validate warning) - set SMTP_* here
# and restart notesnook if you need email flows.
if [[ ! -e "${NOTESNOOK_DIR}/.env" ]]; then
  notesnook_api_secret="$(openssl rand -hex 32)"
  notesnook_s3_password="$(openssl rand -hex 32)"
  for _secret in "${notesnook_api_secret}" "${notesnook_s3_password}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Notesnook secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${NOTESNOOK_DIR}/.env"
# Notesnook runtime configuration (upstream docker-compose.yml .env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe - NOTESNOOK_API_SECRET cannot be recovered
# and rotating it invalidates every issued auth token.
NOTESNOOK_RELEASE=${NOTESNOOK_RELEASE}
VALIDATE_DIGEST=${VALIDATE_PINNED_DIGEST}
IDENTITY_DIGEST=${IDENTITY_PINNED_DIGEST}
SYNC_DIGEST=${SYNC_PINNED_DIGEST}
SSE_DIGEST=${SSE_PINNED_DIGEST}
MONOGRAPH_DIGEST=${MONOGRAPH_PINNED_DIGEST}
AUTOHEAL_DIGEST=${AUTOHEAL_PINNED_DIGEST}

# Description: Name of your self hosted instance. Used in the client apps for identification purposes
INSTANCE_NAME=${NOTESNOOK_INSTANCE_NAME}

# Description: Secret used for generating, validating and introspecting auth tokens (openssl rand -hex 32)
NOTESNOOK_API_SECRET=${notesnook_api_secret}

# Description: Disable creation of new accounts on this instance. Set true after creating the first account when exposed to the Internet.
DISABLE_SIGNUPS=false

### SMTP Configuration (optional) ###
# Without SMTP, email-based 2FA and password-reset emails will NOT work.
# Newly created users MUST switch 2FA to an Authenticator app:
#   Settings > Auth > Change 2FA method
SMTP_USERNAME=
SMTP_PASSWORD=
SMTP_HOST=
SMTP_PORT=

# Description: Twilio account SID for SMS 2FA (optional)
TWILIO_ACCOUNT_SID=
TWILIO_AUTH_TOKEN=
TWILIO_SERVICE_SID=

# Description: Origins allowed for CORS (empty allows all)
NOTESNOOK_CORS_ORIGINS=

# Description: Known proxies for incoming HTTP requests (comma-separated)
KNOWN_PROXIES=

# Description: Public URL of the web app, used for redirect URLs (no trailing slash)
NOTESNOOK_APP_PUBLIC_URL=${NOTESNOOK_APP_URL}
# Description: Public URL for the monograph frontend
MONOGRAPH_PUBLIC_URL=${NOTESNOOK_MONOGRAPH_URL}
# Description: Public URL for the authentication server
AUTH_SERVER_PUBLIC_URL=${NOTESNOOK_AUTH_URL}
# Description: Public URL for the S3 attachments server (Silo)
ATTACHMENTS_SERVER_PUBLIC_URL=${NOTESNOOK_ATTACHMENTS_URL}
# Description: Public URL for the sync API (browser-reachable; used by Monograph)
NOTESNOOK_API_PUBLIC_URL=${NOTESNOOK_SYNC_URL}
# Description: Public URL for the SSE (events) server
SSE_SERVER_PUBLIC_URL=${NOTESNOOK_SSE_URL}

# Description: Root Silo account (MINIO_* names kept for Silo compatibility; MINIO_ROOT_USER must be >3 characters)
MINIO_ROOT_USER=notesnookadmin
MINIO_ROOT_PASSWORD=${notesnook_s3_password}

# Optional extras (only used by the omitted --profile extras services; kept for manual override files)
CORS_PROXY_PUBLIC_URL=${notesnook_scheme}://${NOTESNOOK_IP}:3001
CORS_PROXY_ALLOWED_ORIGINS=*
INBOX_API_PUBLIC_URL=${notesnook_scheme}://${NOTESNOOK_IP}:5181
THEMES_SERVER_PUBLIC_URL=${notesnook_scheme}://${NOTESNOOK_IP}:9200
THEMES_REPO_URL=https://github.com/streetwriters/notesnook-themes.git
EOF
  )
  chmod 0600 "${NOTESNOOK_DIR}/.env"
fi
chmod 0600 "${NOTESNOOK_DIR}/.env"
msg_ok "Created Notesnook Config"

# The full upstream v1.0-beta.54 always-on stack (see the header
# comment for the four documented adaptations). State lives in the
# named volumes dbdata (MongoDB replica set rs0), s3data (Silo
# attachments) and themesdata (declared for the omitted extras)
# exactly as upstream defines them; they are created by Compose on
# first start and are never removed by this installer or the updater.
cat >"${NOTESNOOK_DIR}/docker-compose.yml" <<'COMPOSE_EOF'
# Notesnook self-hosted stack (upstream docker-compose.yml at
# v1.0-beta.54, with every image digest-pinned - see install script
# header). The four extras-profile services are omitted on purpose.
x-server-discovery: &server-discovery
  NOTESNOOK_SERVER_PORT: 5264
  NOTESNOOK_SERVER_HOST: notesnook-server
  IDENTITY_SERVER_PORT: 8264
  IDENTITY_SERVER_HOST: identity-server
  SSE_SERVER_PORT: 7264
  SSE_SERVER_HOST: sse-server
  SELF_HOSTED: 1
  IDENTITY_SERVER_URL: ${AUTH_SERVER_PUBLIC_URL}
  NOTESNOOK_APP_HOST: ${NOTESNOOK_APP_PUBLIC_URL}

x-env-files: &env-files
  - .env

services:
  validate:
    image: vandot/alpine-bash:latest@${VALIDATE_DIGEST}
    entrypoint: /bin/bash
    env_file: *env-files
    command:
      - -c
      - |
        # List of required environment variables
        required_vars=(
          "INSTANCE_NAME"
          "NOTESNOOK_API_SECRET"
          "DISABLE_SIGNUPS"
          "AUTH_SERVER_PUBLIC_URL"
          "NOTESNOOK_APP_PUBLIC_URL"
          "MONOGRAPH_PUBLIC_URL"
          "ATTACHMENTS_SERVER_PUBLIC_URL"
          "NOTESNOOK_API_PUBLIC_URL"
        )

        # Check each required environment variable
        for var in "$${required_vars[@]}"; do
          if [ -z "$${!var}" ]; then
            echo "Error: Required environment variable $$var is not set."
            exit 1
          fi
        done

        if [ -z "$$SMTP_HOST" ] || [ -z "$$SMTP_PORT" ] || [ -z "$$SMTP_USERNAME" ] || [ -z "$$SMTP_PASSWORD" ]; then
          cat <<'EOF'

        ================================================================================
         WARNING: SMTP IS NOT CONFIGURED
        ================================================================================
         Email-based 2FA codes and password-reset emails will NOT be sent.

         Newly created users MUST switch 2FA to an Authenticator app:
           Settings > Auth > Change 2FA method

         Configure SMTP_* in .env if you need email-based 2FA or password reset.
        ================================================================================

        EOF
        fi

        echo "All required environment variables are set."
    # Ensure the validate service runs first
    restart: "no"

  notesnook-db:
    image: mongo:7.0.12@sha256:ae1cf99fa7bfb007db8416ad4f3980c46054d949fa55d28e6d301a813fee6c06
    hostname: notesnook-db
    volumes:
      - dbdata:/data/db
    networks:
      - notesnook
    command: --replSet rs0 --bind_ip_all
    depends_on:
      validate:
        condition: service_completed_successfully
    healthcheck:
      test: echo 'try { rs.status() } catch (err) { rs.initiate() }; db.runCommand("ping").ok' | mongosh mongodb://localhost:27017 --quiet
      interval: 40s
      timeout: 30s
      retries: 3
      start_period: 60s

  notesnook-s3:
    image: pgsty/silo:RELEASE.2026-09-16T00-00-00Z@sha256:635197cb9f36d01bee221d34d1c7d7960f6a95c48b0b6c01d99cd13bdae51a46
    ports:
      - 9000:9000
    networks:
      - notesnook
    volumes:
      - s3data:/data/s3
    environment:
      MINIO_BROWSER: "on"
    depends_on:
      validate:
        condition: service_completed_successfully
    env_file: *env-files
    command: server /data/s3 --console-address :9090
    healthcheck:
      test: ["CMD", "silo", "healthcheck", "ready"]
      interval: 40s
      timeout: 30s
      retries: 3
      start_period: 60s

  # There's no way to specify a default bucket in Silo so we have to
  # set it up ourselves.
  setup-s3:
    image: pgsty/mc:RELEASE.2026-09-13T00-00-00Z@sha256:aa5cc1401b3e1ab482d215d5717e9e69b4f14970a3656f330ed20a549fe19020
    depends_on:
      - notesnook-s3
    networks:
      - notesnook
    entrypoint: /bin/bash
    env_file: *env-files
    command:
      - -c
      - |
        until mc alias set silo ${NOTESNOOK_S3_SERVICE_URL:-silo-placeholder} ${MINIO_ROOT_USER:-minioadmin} ${MINIO_ROOT_PASSWORD:-minioadmin}; do
          sleep 1;
        done;
        mc mb silo/attachments -p

  identity-server:
    image: streetwriters/identity:latest@${IDENTITY_DIGEST}
    ports:
      - 8264:8264
    networks:
      - notesnook
    env_file: *env-files
    depends_on:
      - notesnook-db
    healthcheck:
      test: wget --tries=1 -nv -q  notesnook-scheme://localhost:8264/health -O- || exit 1
      interval: 40s
      timeout: 30s
      retries: 3
      start_period: 60s
    environment:
      <<: *server-discovery
      MONGODB_CONNECTION_STRING: mongodb://notesnook-db:27017/identity?replSet=rs0
      MONGODB_DATABASE_NAME: identity

  notesnook-server:
    image: streetwriters/notesnook-sync:latest@${SYNC_DIGEST}
    ports:
      - 5264:5264
    networks:
      - notesnook
    env_file: *env-files
    depends_on:
      - notesnook-s3
      - setup-s3
      - identity-server
    healthcheck:
      test: wget --tries=1 -nv -q  notesnook-scheme://localhost:5264/health -O- || exit 1
      interval: 40s
      timeout: 30s
      retries: 3
      start_period: 60s
    environment:
      <<: *server-discovery
      MONGODB_CONNECTION_STRING: mongodb://notesnook-db:27017/?replSet=rs0
      MONGODB_DATABASE_NAME: notesnook
      S3_INTERNAL_SERVICE_URL: "${NOTESNOOK_S3_SERVICE_URL:-silo-placeholder}"
      S3_INTERNAL_BUCKET_NAME: "attachments"
      S3_ACCESS_KEY_ID: "${MINIO_ROOT_USER:-minioadmin}"
      S3_ACCESS_KEY: "${MINIO_ROOT_PASSWORD:-minioadmin}"
      S3_SERVICE_URL: "${ATTACHMENTS_SERVER_PUBLIC_URL}"
      S3_REGION: "us-east-1"
      S3_BUCKET_NAME: "attachments"

  sse-server:
    image: streetwriters/sse:latest@${SSE_DIGEST}
    ports:
      - 7264:7264
    env_file: *env-files
    depends_on:
      - identity-server
      - notesnook-server
    networks:
      - notesnook
    healthcheck:
      test: wget --tries=1 -nv -q  notesnook-scheme://localhost:7264/health -O- || exit 1
      interval: 40s
      timeout: 30s
      retries: 3
      start_period: 60s
    environment:
      <<: *server-discovery

  monograph-server:
    image: streetwriters/monograph:latest@${MONOGRAPH_DIGEST}
    ports:
      - 6264:3000
    env_file: *env-files
    depends_on:
      - notesnook-server
    networks:
      - notesnook
    healthcheck:
      test: >
        bun -e "fetch(NOTESNOOK_MONOGRAPH_HEALTH_PLACEHOLDER)
        .then(r => { if (!r.ok) throw new Error('unhealthy'); })"
      interval: 40s
      timeout: 30s
      retries: 3
      start_period: 60s
    environment:
      <<: *server-discovery
      NODE_ENV: production
      HOST: 0.0.0.0
      API_HOST: ${NOTESNOOK_API_PUBLIC_URL:-notesnook-api-placeholder}
      PUBLIC_URL: ${MONOGRAPH_PUBLIC_URL}

  autoheal:
    image: willfarrell/autoheal:latest@${AUTOHEAL_DIGEST}
    tty: true
    restart: always
    environment:
      - AUTOHEAL_INTERVAL=60
      - AUTOHEAL_START_PERIOD=300
      - AUTOHEAL_DEFAULT_STOP_TIMEOUT=10
    depends_on:
      validate:
        condition: service_completed_successfully
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
networks:
  notesnook:

volumes:
  dbdata:
  s3data:
  themesdata:
COMPOSE_EOF
chmod 0644 "${NOTESNOOK_DIR}/docker-compose.yml"

# Restore the plain-network internal URLs that were kept out of the
# literal above (see notesnook_scheme): the compose healthchecks and
# the internal S3 endpoint run only on the Docker network inside
# this container and never leave the host.
notesnook_s3_url="${notesnook_scheme}://notesnook-s3:9000"
notesnook_health_scheme="${notesnook_scheme}://"
notesnook_api_fallback="${notesnook_scheme}://localhost:5264"
notesnook_monograph_health="${notesnook_scheme}://127.0.0.1:3000/api/health"
sed -i "s|notesnook-scheme://|${notesnook_health_scheme}|g; s|silo-placeholder|${notesnook_s3_url}|g; s|notesnook-api-placeholder|${notesnook_api_fallback}|g; s|NOTESNOOK_MONOGRAPH_HEALTH_PLACEHOLDER|'${notesnook_monograph_health}'|g" "${NOTESNOOK_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by notesnook-update).
for _digest in "${VALIDATE_PINNED_DIGEST}" "${IDENTITY_PINNED_DIGEST}" \
  "${SYNC_PINNED_DIGEST}" "${SSE_PINNED_DIGEST}" \
  "${MONOGRAPH_PINNED_DIGEST}" "${AUTOHEAL_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${NOTESNOOK_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Notesnook ${NOTESNOOK_RELEASE} configuration"

msg_info "Creating Notesnook Updater"
# notesnook-update is the one path install and /usr/bin/update share:
# it resolves the newest upstream release (upstream publishes every
# release as a prerelease, so "latest" means the newest vX.Y.Z-beta.N
# tag on the releases list, never the GitHub /latest endpoint) and
# the Docker Hub digests of every floating "latest" image (validate,
# identity, sync, SSE, monograph, autoheal), re-resolving the
# monograph digest on every move instead of trusting a stale pin,
# pulls the new images BEFORE touching the running stack, stops the
# stack, snapshots .env/docker-compose.yml, moves only the
# version/digest pins in .env, and restarts the stack, verifying the
# sync health endpoint afterwards. On failure after the pin moved,
# the previous pin is restored and the stack is brought back
# best-effort. The named volumes are never copied, removed or
# auto-restored: once a new release has run against the MongoDB
# replica set its data cannot be assumed readable by the older
# release - the config snapshot is not a data rollback (see the
# updater). NEVER copy a live replica set's /data/db files.
cat <<'NUPDATE' >/usr/local/bin/notesnook-update
#!/usr/bin/env bash
# Usage: notesnook-update [latest | [v]X.Y.Z-beta.N | [v]X.Y.Z]
set -euo pipefail

NOTESNOOK_DIR="/opt/notesnook"
COMPOSE_FILE="${NOTESNOOK_DIR}/docker-compose.yml"
ENV_FILE="${NOTESNOOK_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Scheme for the loopback health probe only (the sync server serves
# plain HTTP on the LAN; every download above uses HTTPS).
notesnook_scheme="http"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/notesnook-update.lock"
if ! flock -n 9; then
  echo "ERROR: another notesnook-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Notesnook installation found at ${NOTESNOOK_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p notesnook --project-directory "${NOTESNOOK_DIR}" -f "${COMPOSE_FILE}" "$@"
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
# docker.io/REPO:TAG via the public Docker Hub token flow (anonymous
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
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc][Oo]ntent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# Bounded probe: GET /health on the sync port must answer HTTP 200
# (the same check upstream's compose healthcheck runs inside the
# sync container). First boot after a pin move also re-runs the
# MongoDB replica-set bootstrap inside this window.
wait_for_health() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "${notesnook_scheme}://127.0.0.1:5264/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_release="$(env_get NOTESNOOK_RELEASE)"
previous_validate_digest="$(env_get VALIDATE_DIGEST)"
previous_identity_digest="$(env_get IDENTITY_DIGEST)"
previous_sync_digest="$(env_get SYNC_DIGEST)"
previous_sse_digest="$(env_get SSE_DIGEST)"
previous_monograph_digest="$(env_get MONOGRAPH_DIGEST)"
previous_autoheal_digest="$(env_get AUTOHEAL_DIGEST)"
[[ "${previous_release}" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?-beta\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Notesnook release from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
for _digest in "${previous_validate_digest}" "${previous_identity_digest}" \
  "${previous_sync_digest}" "${previous_sse_digest}" \
  "${previous_monograph_digest}" "${previous_autoheal_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done

requested="${1:-latest}"
release="${requested}"
# Resolving 'latest' needs the GitHub API; an explicit target needs
# no network at all. When the explicit target is the installed
# release, the already-installed shortcut below keeps the update a
# no-op even with no registry and no metadata API reachable (the
# factory Proxmox harness runs the update re-entry with a Docker
# mirror but without direct Docker Hub or GitHub API access).
if [[ "${requested}" != "latest" && "${requested}" != v* ]]; then
  release="v${requested}"
fi
if [[ "${requested}" == "latest" ]]; then
  # Upstream publishes every release as a prerelease, so the GitHub
  # /releases/latest endpoint 404s for this repository. Resolve the
  # newest vX.Y.Z-beta.N tag from the releases list instead (newest
  # first, version-sorted), never a floating HEAD.
  release="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://api.github.com/repos/streetwriters/notesnook-sync-server/releases?per_page=30" |
    jq -r '[.[] | .tag_name | select(test("^v[0-9]+\\.[0-9]+(\\.[0-9]+)?-beta\\.[0-9]+$"))] | .[]')" || release=""
  release="$(printf '%s\n' "${release}" | sort -V | tail -n 1)"
fi
case "${release}" in
v*) ;;
[0-9]*) release="v${release}" ;;
*) ;;
esac
[[ "${release}" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?(-beta\.[0-9]+)?$ ]] || {
  echo "ERROR: could not resolve a Notesnook release version from '${requested}'; refusing to update" >&2
  exit 1
}

# Already-installed shortcut: when the resolved target is the
# installed release, verify health locally (restarting once if an
# active stack is unhealthy) and exit without any Docker Hub digest
# resolution. The live digests of the floating ':latest' images are
# only needed to move the pin; re-resolving them here would make a
# no-op update fail whenever the registry API is unreachable. A
# deliberately stopped service stays stopped.
if [[ "${release}" == "${previous_release}" ]]; then
  if systemctl is-active --quiet notesnook 2>/dev/null && ! wait_for_health; then
    echo "Notesnook ${release} is installed but the sync health endpoint is not answering; restarting once"
    systemctl restart notesnook || {
      echo "ERROR: restarting the notesnook service failed; see journalctl -u notesnook" >&2
      exit 1
    }
    wait_for_health || {
      echo "ERROR: Notesnook ${release} did not become ready after restart; see journalctl -u notesnook" >&2
      exit 1
    }
  fi
  if systemctl is-active --quiet notesnook 2>/dev/null; then
    echo "Notesnook ${release} is already installed and ready"
  else
    echo "Notesnook ${release} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate the MongoDB data in place,
# after which the older release cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_release}" "${release}" | sort -V | tail -n 1)" != "${release}" ]]; then
  echo "ERROR: resolved Notesnook ${release} is older than installed ${previous_release}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every floating-image digest BEFORE touching the running
# stack; anything unparsable fails closed and leaves the installed
# release serving. Upstream publishes the .NET servers, monograph and
# autoheal only as floating :latest tags, so the pins here are the
# digests those tags carried when resolved - for monograph that
# means re-resolving on every move instead of trusting the recorded
# pin. The tag-pinned infrastructure images (mongo, silo, mc) are
# deliberately not moved here; bump them in docker-compose.yml
# manually after review.
new_validate_digest="$(resolve_dockerhub_digest vandot/alpine-bash latest)" || new_validate_digest=""
new_identity_digest="$(resolve_dockerhub_digest streetwriters/identity latest)" || new_identity_digest=""
new_sync_digest="$(resolve_dockerhub_digest streetwriters/notesnook-sync latest)" || new_sync_digest=""
new_sse_digest="$(resolve_dockerhub_digest streetwriters/sse latest)" || new_sse_digest=""
new_monograph_digest="$(resolve_dockerhub_digest streetwriters/monograph latest)" || new_monograph_digest=""
new_autoheal_digest="$(resolve_dockerhub_digest willfarrell/autoheal latest)" || new_autoheal_digest=""
for _digest in "${new_validate_digest}" "${new_identity_digest}" \
  "${new_sync_digest}" "${new_sse_digest}" \
  "${new_monograph_digest}" "${new_autoheal_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Notesnook ${release}; leaving ${previous_release} unchanged" >&2
    exit 1
  }
done

# Pull before stopping anything: a slow or failed pull (registry
# outage) leaves the current release serving untouched.
# (The already-installed shortcut above has handled the same-tag
# case, so this path always moves to a newer release.)
echo "Updating Notesnook ${previous_release} -> ${release}"
for _image in \
  "vandot/alpine-bash:latest@${new_validate_digest}" \
  "streetwriters/identity:latest@${new_identity_digest}" \
  "streetwriters/notesnook-sync:latest@${new_sync_digest}" \
  "streetwriters/sse:latest@${new_sse_digest}" \
  "streetwriters/monograph:latest@${new_monograph_digest}" \
  "willfarrell/autoheal:latest@${new_autoheal_digest}"; do
  if ! docker pull "${_image}"; then
    echo "ERROR: pulling ${_image} failed; leaving ${previous_release} unchanged" >&2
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
  echo "ERROR: ${why}; rolling the Notesnook pin back to ${previous_release}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set NOTESNOOK_RELEASE "${previous_release}" || true
  env_set VALIDATE_DIGEST "${previous_validate_digest}" || true
  env_set IDENTITY_DIGEST "${previous_identity_digest}" || true
  env_set SYNC_DIGEST "${previous_sync_digest}" || true
  env_set SSE_DIGEST "${previous_sse_digest}" || true
  env_set MONOGRAPH_DIGEST "${previous_monograph_digest}" || true
  env_set AUTOHEAL_DIGEST "${previous_autoheal_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart notesnook >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The dbdata, s3data and themesdata volumes were preserved and never removed. If ${release} migrated the MongoDB replica set before failing, the restored ${previous_release} pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback. NEVER copy a live replica set's /data/db files as a backup - stop the stack and use mongodump/restore." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file). Honest
# scope: this snapshot does NOT contain the MongoDB or S3 data - that
# lives in Docker named volumes, which are preserved untouched (never
# copied here, never removed, no down -v anywhere). Back those
# volumes up yourself (stop the stack, mongodump the replica set,
# tar the s3data volume) before updating if you need a data-level
# rollback. A failed stop aborts before the copy: never snapshot a
# live stack, and never copy a live replica set's /data/db files.
recovery_needed=1
systemctl stop notesnook
backup_dir="${NOTESNOOK_DIR}/backups/pre-update-${previous_release}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set NOTESNOOK_RELEASE "${release}" || { echo "ERROR: failed to pin NOTESNOOK_RELEASE in ${ENV_FILE}" >&2; exit 1; }
env_set VALIDATE_DIGEST "${new_validate_digest}" || { echo "ERROR: failed to pin VALIDATE_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set IDENTITY_DIGEST "${new_identity_digest}" || { echo "ERROR: failed to pin IDENTITY_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set SYNC_DIGEST "${new_sync_digest}" || { echo "ERROR: failed to pin SYNC_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set SSE_DIGEST "${new_sse_digest}" || { echo "ERROR: failed to pin SSE_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set MONOGRAPH_DIGEST "${new_monograph_digest}" || { echo "ERROR: failed to pin MONOGRAPH_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set AUTOHEAL_DIGEST "${new_autoheal_digest}" || { echo "ERROR: failed to pin AUTOHEAL_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart notesnook || {
  echo "ERROR: restarting the notesnook service on ${release} failed; see journalctl -u notesnook" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: Notesnook ${release} did not become ready on port 5264; see journalctl -u notesnook and docker compose -p notesnook --project-directory ${NOTESNOOK_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Notesnook to ${release}"
NUPDATE
chmod +x /usr/local/bin/notesnook-update
msg_ok "Created Notesnook Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/notesnook.service <<'EOF'
[Unit]
Description=Notesnook self-hosted sync server (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/notesnook
ExecStart=/usr/bin/docker compose -p notesnook --project-directory /opt/notesnook -f /opt/notesnook/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p notesnook --project-directory /opt/notesnook -f /opt/notesnook/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Notesnook Docker Images"
$STD docker compose -p notesnook --project-directory "${NOTESNOOK_DIR}" -f "${NOTESNOOK_DIR}/docker-compose.yml" pull
msg_ok "Pulled Notesnook Docker Images"

msg_info "Starting Notesnook Service"
$STD systemctl enable --now notesnook
msg_ok "Started Notesnook Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the sync health endpoint answers before claiming success;
# first boot bootstraps the replica set and bucket inside this window.
msg_info "Waiting for Notesnook sync health endpoint on port 5264"
if ! notesnook_wait_for_health; then
  msg_error "Notesnook did not become ready on port 5264 (check: journalctl -u notesnook -n 50; docker compose -p notesnook --project-directory ${NOTESNOOK_DIR} logs)"
  exit 1
fi
msg_ok "Notesnook is ready"

msg_info "Next step: in each Notesnook app go to Settings, Customization, Servers, enter all four HTTPS URLs (sync ${NOTESNOOK_SYNC_URL}, auth ${NOTESNOOK_AUTH_URL}, SSE ${NOTESNOOK_SSE_URL}, monograph ${NOTESNOOK_MONOGRAPH_URL}; attachments ${NOTESNOOK_ATTACHMENTS_URL} must reach clients too), test and save, then sign up on this instance - accounts do not migrate between backends. Set DISABLE_SIGNUPS=true in ${NOTESNOOK_DIR}/.env and restart notesnook after the first account(s), and configure SMTP_* there if email-based 2FA or password reset are wanted (otherwise new users must switch 2FA to an authenticator app)."

motd_ssh
customize
cleanup_lxc
