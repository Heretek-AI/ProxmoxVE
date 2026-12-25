#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/taigaio/taiga-docker

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Taiga is published by upstream only as the taiga-docker Compose stack
# (re-verified 2026-12-15 against docker-compose.yml, .env,
# taiga-gateway/taiga.conf and VERSION.md at tag 6.9.0 in
# taigaio/taiga-docker): nine services - taiga-db (postgres:12.3),
# taiga-back and taiga-async (both taigaio/taiga-back, the async one
# with the celery entrypoint override), two rabbitmq
# 3.8-management-alpine brokers (async and events), taiga-front (nginx
# serving the prebuilt frontend), taiga-events (node, websockets),
# taiga-protected (attachment tokens) and taiga-gateway (nginx, the
# only published port: host 9000 to container 80). This installer
# deploys that same full stack with Docker Compose inside the LXC,
# every image pinned by tag and digest, upstream named volumes kept,
# and per-install generated secrets in a mode-0600 /opt/taiga/.env.
# There is no trimmed variant: without both brokers, the events
# service and taiga-protected the upstream stack does not serve a
# complete Taiga. The four taigaio images are pinned to the coherent
# taiga-docker 6.9.0 release set (their per-repository latest tags
# have already diverged past it); postgres, rabbitmq and nginx keep
# upstream's own pins from that release, now also digest-pinned.
TAIGA_DIR="/opt/taiga"
# Pinned to the taiga-docker 6.9.0 release set (the newest
# taiga-docker tag at the time of writing). Re-verify each digest
# against the Docker Hub registry manifest for its 6.9.0 tag before
# bumping.
TAIGA_PINNED_VERSION="6.9.0"
TAIGA_BACK_PINNED_DIGEST="sha256:70ee08e4416c282437f55b5a5f48e8c3c10390022eac275999366728e227e961"
TAIGA_FRONT_PINNED_DIGEST="sha256:35e3345e2a0152e777543b1f5565fd4578804d39b57a4848fe41b723bcce5885"
TAIGA_EVENTS_PINNED_DIGEST="sha256:ebb0d8778707b5066d50f1e96be98ed0435e8cc89dfdc48b78ac2c1fdda914fe"
TAIGA_PROTECTED_PINNED_DIGEST="sha256:5f31fdb311431df45ceca4497abae05a312be9ca657564f20e164f825e9f1d5e"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Taiga public URL --------------------------------------------------------
# TAIGA_DOMAIN (with TAIGA_SCHEME and WEBSOCKETS_SCHEME) is baked into
# the frontend configuration and the backend site settings, so it must
# be the host:port the browser actually reaches. Override at create
# time with var_taiga_domain=<host-or-ip>[:<port>] (a bare DNS hostname
# or IPv4 address, no scheme or path; put the port in when the browser
# uses a non-standard one, e.g. the derived-IP default below) and
# var_taiga_scheme=http|https (the websocket scheme follows it: ws for
# http, wss for https). Without var_taiga_domain the container's first
# IPv4 address with port 9000 is used. The gateway itself only speaks
# plain HTTP on 9000; for internet-facing use put your own TLS reverse
# proxy in front of it and set the scheme/domain to the public URL.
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

TAIGA_SCHEME="${var_taiga_scheme:-http}"
if [[ "${TAIGA_SCHEME}" != "http" && "${TAIGA_SCHEME}" != "https" ]]; then
  msg_error "Invalid var_taiga_scheme: ${TAIGA_SCHEME} (expected http or https)"
  exit 1
fi
if [[ "${TAIGA_SCHEME}" == "https" ]]; then
  TAIGA_WEBSOCKETS_SCHEME="wss"
else
  TAIGA_WEBSOCKETS_SCHEME="ws"
fi

TAIGA_DOMAIN_INPUT="${var_taiga_domain:-}"
if [[ -z "${TAIGA_DOMAIN_INPUT}" ]]; then
  container_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "${container_ip}" ]]; then
    msg_error "Could not determine this container's IP address; set var_taiga_domain to a hostname or IP and re-create."
    exit 1
  fi
  TAIGA_DOMAIN="${container_ip}:9000"
  msg_warn "var_taiga_domain is unset; TAIGA_DOMAIN=${TAIGA_DOMAIN} is baked into the frontend and backend configuration. If the browser reaches Taiga at another host or port, set TAIGA_DOMAIN (and TAIGA_SCHEME/WEBSOCKETS_SCHEME when behind a TLS proxy) in ${TAIGA_DIR}/.env and restart taiga (systemctl restart taiga)."
else
  TAIGA_DOMAIN_HOST="${TAIGA_DOMAIN_INPUT}"
  if [[ "${TAIGA_DOMAIN_INPUT}" == *:* ]]; then
    TAIGA_DOMAIN_HOST="${TAIGA_DOMAIN_INPUT%%:*}"
    TAIGA_DOMAIN_PORT="${TAIGA_DOMAIN_INPUT#*:}"
    if [[ "${TAIGA_DOMAIN_PORT}" == *:* || "${TAIGA_DOMAIN_PORT}" == *[!0-9]* || -z "${TAIGA_DOMAIN_PORT}" || ${#TAIGA_DOMAIN_PORT} -gt 5 ]] ||
      ((10#${TAIGA_DOMAIN_PORT} < 1 || 10#${TAIGA_DOMAIN_PORT} > 65535)); then
      msg_error "Invalid var_taiga_domain: ${TAIGA_DOMAIN_INPUT} (expected a bare hostname or IPv4 address with an optional :port, no scheme or path; IPv6 literals are not supported - use a hostname)"
      exit 1
    fi
  fi
  if ! is_valid_ipv4 "${TAIGA_DOMAIN_HOST}" &&
    [[ ! "${TAIGA_DOMAIN_HOST}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    msg_error "Invalid var_taiga_domain: ${TAIGA_DOMAIN_INPUT} (expected a bare hostname or IPv4 address with an optional :port, no scheme or path)"
    exit 1
  fi
  TAIGA_DOMAIN="${TAIGA_DOMAIN_INPUT}"
fi

# --- Taiga version pin -------------------------------------------------------
# Empty var_taiga_version installs the pinned release above. Any other
# version is structure-checked here and the digest of every taigaio
# image at that version is resolved live at install time; it cannot be
# pre-verified against a recorded digest the way the pin is, and says
# so. If any of the four images does not exist at the requested
# version the install fails closed instead of mixing releases.
TAIGA_VERSION="${var_taiga_version:-${TAIGA_PINNED_VERSION}}"
if [[ ! "${TAIGA_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_taiga_version: ${TAIGA_VERSION} (expected a Taiga release version such as ${TAIGA_PINNED_VERSION})"
  exit 1
fi

resolve_taiga_digest() {
  local repo="$1" version="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${TAIGA_VERSION}" == "${TAIGA_PINNED_VERSION}" ]]; then
  TAIGA_BACK_DIGEST="${TAIGA_BACK_PINNED_DIGEST}"
  TAIGA_FRONT_DIGEST="${TAIGA_FRONT_PINNED_DIGEST}"
  TAIGA_EVENTS_DIGEST="${TAIGA_EVENTS_PINNED_DIGEST}"
  TAIGA_PROTECTED_DIGEST="${TAIGA_PROTECTED_PINNED_DIGEST}"
else
  msg_warn "var_taiga_version overrides the pinned Taiga ${TAIGA_PINNED_VERSION}; resolving the four taigaio ${TAIGA_VERSION} digests live from Docker Hub (no recorded digests exist for them)"
  TAIGA_BACK_DIGEST="$(resolve_taiga_digest taigaio/taiga-back "${TAIGA_VERSION}")" || {
    msg_error "Could not resolve the taigaio/taiga-back ${TAIGA_VERSION} digest; refusing to install a mixed or unpinned release set"
    exit 1
  }
  TAIGA_FRONT_DIGEST="$(resolve_taiga_digest taigaio/taiga-front "${TAIGA_VERSION}")" || {
    msg_error "Could not resolve the taigaio/taiga-front ${TAIGA_VERSION} digest; refusing to install a mixed or unpinned release set"
    exit 1
  }
  TAIGA_EVENTS_DIGEST="$(resolve_taiga_digest taigaio/taiga-events "${TAIGA_VERSION}")" || {
    msg_error "Could not resolve the taigaio/taiga-events ${TAIGA_VERSION} digest; refusing to install a mixed or unpinned release set"
    exit 1
  }
  TAIGA_PROTECTED_DIGEST="$(resolve_taiga_digest taigaio/taiga-protected "${TAIGA_VERSION}")" || {
    msg_error "Could not resolve the taigaio/taiga-protected ${TAIGA_VERSION} digest; refusing to install a mixed or unpinned release set"
    exit 1
  }
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Taiga ${TAIGA_VERSION}"

install -d -m 0755 "${TAIGA_DIR}" "${TAIGA_DIR}/taiga-gateway"

# Per-install secrets, generated once and never printed: the Django
# SECRET_KEY shared by taiga-back, taiga-events and taiga-protected,
# the PostgreSQL password, the RabbitMQ password used by both brokers,
# and the Erlang cookie shared by the two RabbitMQ instances. This
# deliberately does not copy upstream's committed sample .env, whose
# placeholder credentials must never become live ones.
taiga_secret_key="$(openssl rand -hex 64)"
postgres_password="$(openssl rand -hex 32)"
rabbitmq_password="$(openssl rand -hex 32)"
rabbitmq_erlang_cookie="$(openssl rand -hex 32)"

# Version/digest pins (bumped only by taiga-update), public-URL
# settings, upstream's non-secret defaults and the generated secrets,
# consumed by Compose interpolation. The secrets make this file
# mode 0600 root:root; it is never committed anywhere. SMTP is left at
# upstream's console backend with empty host/credentials: set
# EMAIL_BACKEND=smtp plus EMAIL_HOST/EMAIL_PORT/EMAIL_HOST_USER/
# EMAIL_HOST_PASSWORD/EMAIL_DEFAULT_FROM to send real mail. Telemetry
# is set to upstream's documented opt-out (False): flip it to True in
# this file to enable anonymous telemetry.
{
  printf 'TAIGA_VERSION=%s\n' "${TAIGA_VERSION}"
  printf 'TAIGA_BACK_DIGEST=%s\n' "${TAIGA_BACK_DIGEST}"
  printf 'TAIGA_FRONT_DIGEST=%s\n' "${TAIGA_FRONT_DIGEST}"
  printf 'TAIGA_EVENTS_DIGEST=%s\n' "${TAIGA_EVENTS_DIGEST}"
  printf 'TAIGA_PROTECTED_DIGEST=%s\n' "${TAIGA_PROTECTED_DIGEST}"
  printf 'TAIGA_SCHEME=%s\n' "${TAIGA_SCHEME}"
  printf 'TAIGA_DOMAIN=%s\n' "${TAIGA_DOMAIN}"
  printf 'SUBPATH=\n'
  printf 'WEBSOCKETS_SCHEME=%s\n' "${TAIGA_WEBSOCKETS_SCHEME}"
  printf 'SECRET_KEY=%s\n' "${taiga_secret_key}"
  printf 'POSTGRES_USER=taiga\n'
  printf 'POSTGRES_PASSWORD=%s\n' "${postgres_password}"
  printf 'EMAIL_BACKEND=console\n'
  printf 'EMAIL_HOST=\n'
  printf 'EMAIL_PORT=587\n'
  printf 'EMAIL_HOST_USER=\n'
  printf 'EMAIL_HOST_PASSWORD=\n'
  printf 'EMAIL_DEFAULT_FROM=\n'
  printf 'EMAIL_USE_TLS=True\n'
  printf 'EMAIL_USE_SSL=False\n'
  printf 'RABBITMQ_USER=taiga\n'
  printf 'RABBITMQ_PASS=%s\n' "${rabbitmq_password}"
  printf 'RABBITMQ_VHOST=taiga\n'
  printf 'RABBITMQ_ERLANG_COOKIE=%s\n' "${rabbitmq_erlang_cookie}"
  printf 'ATTACHMENTS_MAX_AGE=360\n'
  printf 'ENABLE_TELEMETRY=False\n'
} >"${TAIGA_DIR}/.env"
chmod 0600 "${TAIGA_DIR}/.env"
unset taiga_secret_key postgres_password rabbitmq_password rabbitmq_erlang_cookie

# Upstream's gateway site, verbatim from taiga-gateway/taiga.conf at
# taiga-docker 6.9.0: / to taiga-front, /api/ and /admin/ to
# taiga-back, /static/ and the internal /_protected/ and
# /media/exports/ locations served from the shared volumes, /media/
# to taiga-protected and /events (websocket upgrade) to taiga-events.
cat >"${TAIGA_DIR}/taiga-gateway/taiga.conf" <<'EOF'
server {
    listen 80 default_server;

    client_max_body_size 100M;
    charset utf-8;

    # Frontend
    location / {
        proxy_pass http://taiga-front/;
        proxy_pass_header Server;
        proxy_set_header Host $http_host;
        proxy_redirect off;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Scheme $scheme;
    }

    # API
    location /api/ {
        proxy_pass http://taiga-back:8000/api/;
        proxy_pass_header Server;
        proxy_set_header Host $http_host;
        proxy_redirect off;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Scheme $scheme;
    }

    # Admin
    location /admin/ {
        proxy_pass http://taiga-back:8000/admin/;
        proxy_pass_header Server;
        proxy_set_header Host $http_host;
        proxy_redirect off;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Scheme $scheme;
    }

    # Static
    location /static/ {
        alias /taiga/static/;
    }

    # Media
    location /_protected/ {
        internal;
        alias /taiga/media/;
        add_header Content-disposition "attachment";
    }

    # Unprotected section
    location /media/exports/ {
        alias /taiga/media/exports/;
        add_header Content-disposition "attachment";
    }

    location /media/ {
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Scheme $scheme;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_pass http://taiga-protected:8003/;
        proxy_redirect off;
    }

    # Events
    location /events {
        proxy_pass http://taiga-events:8888/events;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_connect_timeout 7d;
        proxy_send_timeout 7d;
        proxy_read_timeout 7d;
    }
}
EOF
chmod 0644 "${TAIGA_DIR}/taiga-gateway/taiga.conf"

# The full upstream 6.9.0 stack in one Compose file: services,
# environment anchors, networks and named volumes verbatim from
# docker-compose.yml at that tag, with the four taigaio images moved
# to the tag-and-digest pins from /opt/taiga/.env, the postgres,
# rabbitmq and nginx images digest-pinned alongside upstream's tags,
# and a restart policy added so a Docker daemon restart recovers the
# stack without waiting for the taiga systemd unit. The gateway is
# the only service with a published port (9000, as upstream).
cat >"${TAIGA_DIR}/docker-compose.yml" <<'EOF'
x-environment:
  &default-back-environment
  POSTGRES_DB: "taiga"
  POSTGRES_USER: "${POSTGRES_USER}"
  POSTGRES_PASSWORD: "${POSTGRES_PASSWORD}"
  POSTGRES_HOST: "taiga-db"
  TAIGA_SECRET_KEY: "${SECRET_KEY}"
  TAIGA_SITES_SCHEME: "${TAIGA_SCHEME}"
  TAIGA_SITES_DOMAIN: "${TAIGA_DOMAIN}"
  TAIGA_SUBPATH: "${SUBPATH}"
  EMAIL_BACKEND: "django.core.mail.backends.${EMAIL_BACKEND}.EmailBackend"
  DEFAULT_FROM_EMAIL: "${EMAIL_DEFAULT_FROM}"
  EMAIL_USE_TLS: "${EMAIL_USE_TLS}"
  EMAIL_USE_SSL: "${EMAIL_USE_SSL}"
  EMAIL_HOST: "${EMAIL_HOST}"
  EMAIL_PORT: "${EMAIL_PORT}"
  EMAIL_HOST_USER: "${EMAIL_HOST_USER}"
  EMAIL_HOST_PASSWORD: "${EMAIL_HOST_PASSWORD}"
  RABBITMQ_USER: "${RABBITMQ_USER}"
  RABBITMQ_PASS: "${RABBITMQ_PASS}"
  ENABLE_TELEMETRY: "${ENABLE_TELEMETRY}"

x-volumes:
  &default-back-volumes
  - taiga-static-data:/taiga-back/static
  - taiga-media-data:/taiga-back/media

services:
  taiga-db:
    image: postgres:12.3@sha256:a06e6e6e519b7a329c419f8221edec66cfc45511e8b80e262c12103ba745cf19
    restart: unless-stopped
    environment:
      POSTGRES_DB: "taiga"
      POSTGRES_USER: "${POSTGRES_USER}"
      POSTGRES_PASSWORD: "${POSTGRES_PASSWORD}"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER}"]
      interval: 2s
      timeout: 15s
      retries: 5
      start_period: 3s
    volumes:
      - taiga-db-data:/var/lib/postgresql/data
    networks:
      - taiga

  taiga-back:
    image: taigaio/taiga-back:${TAIGA_VERSION}@${TAIGA_BACK_DIGEST}
    restart: unless-stopped
    environment: *default-back-environment
    volumes: *default-back-volumes
    networks:
      - taiga
    depends_on:
      taiga-db:
        condition: service_healthy
      taiga-events-rabbitmq:
        condition: service_started
      taiga-async-rabbitmq:
        condition: service_started

  taiga-async:
    image: taigaio/taiga-back:${TAIGA_VERSION}@${TAIGA_BACK_DIGEST}
    restart: unless-stopped
    entrypoint: ["/taiga-back/docker/async_entrypoint.sh"]
    environment: *default-back-environment
    volumes: *default-back-volumes
    networks:
      - taiga
    depends_on:
      taiga-db:
        condition: service_healthy
      taiga-events-rabbitmq:
        condition: service_started
      taiga-async-rabbitmq:
        condition: service_started

  taiga-async-rabbitmq:
    image: rabbitmq:3.8-management-alpine@sha256:c3e526769bfd885c898d1132e1008b216800e8543619c30d5959b220285564ef
    restart: unless-stopped
    environment:
      RABBITMQ_ERLANG_COOKIE: "${RABBITMQ_ERLANG_COOKIE}"
      RABBITMQ_DEFAULT_USER: "${RABBITMQ_USER}"
      RABBITMQ_DEFAULT_PASS: "${RABBITMQ_PASS}"
      RABBITMQ_DEFAULT_VHOST: "${RABBITMQ_VHOST}"
    hostname: "taiga-async-rabbitmq"
    volumes:
      - taiga-async-rabbitmq-data:/var/lib/rabbitmq
    networks:
      - taiga

  taiga-front:
    image: taigaio/taiga-front:${TAIGA_VERSION}@${TAIGA_FRONT_DIGEST}
    restart: unless-stopped
    environment:
      TAIGA_URL: "${TAIGA_SCHEME}://${TAIGA_DOMAIN}"
      TAIGA_WEBSOCKETS_URL: "${WEBSOCKETS_SCHEME}://${TAIGA_DOMAIN}"
      TAIGA_SUBPATH: "${SUBPATH}"
    networks:
      - taiga

  taiga-events:
    image: taigaio/taiga-events:${TAIGA_VERSION}@${TAIGA_EVENTS_DIGEST}
    restart: unless-stopped
    environment:
      RABBITMQ_USER: "${RABBITMQ_USER}"
      RABBITMQ_PASS: "${RABBITMQ_PASS}"
      TAIGA_SECRET_KEY: "${SECRET_KEY}"
    networks:
      - taiga
    depends_on:
      taiga-events-rabbitmq:
        condition: service_started

  taiga-events-rabbitmq:
    image: rabbitmq:3.8-management-alpine@sha256:c3e526769bfd885c898d1132e1008b216800e8543619c30d5959b220285564ef
    restart: unless-stopped
    environment:
      RABBITMQ_ERLANG_COOKIE: "${RABBITMQ_ERLANG_COOKIE}"
      RABBITMQ_DEFAULT_USER: "${RABBITMQ_USER}"
      RABBITMQ_DEFAULT_PASS: "${RABBITMQ_PASS}"
      RABBITMQ_DEFAULT_VHOST: "${RABBITMQ_VHOST}"
    hostname: "taiga-events-rabbitmq"
    volumes:
      - taiga-events-rabbitmq-data:/var/lib/rabbitmq
    networks:
      - taiga

  taiga-protected:
    image: taigaio/taiga-protected:${TAIGA_VERSION}@${TAIGA_PROTECTED_DIGEST}
    restart: unless-stopped
    environment:
      MAX_AGE: "${ATTACHMENTS_MAX_AGE}"
      SECRET_KEY: "${SECRET_KEY}"
    networks:
      - taiga

  taiga-gateway:
    image: nginx:1.19-alpine@sha256:07ab71a2c8e4ecb19a5a5abcfb3a4f175946c001c8af288b1aa766d67b0d05d2
    restart: unless-stopped
    ports:
      - "9000:80"
    volumes:
      - ./taiga-gateway/taiga.conf:/etc/nginx/conf.d/default.conf
      - taiga-static-data:/taiga/static
      - taiga-media-data:/taiga/media
    networks:
      - taiga
    depends_on:
      - taiga-front
      - taiga-back
      - taiga-events

volumes:
  taiga-static-data:
  taiga-media-data:
  taiga-db-data:
  taiga-async-rabbitmq-data:
  taiga-events-rabbitmq-data:

networks:
  taiga:
EOF
chmod 0644 "${TAIGA_DIR}/docker-compose.yml"
msg_ok "Installed Taiga ${TAIGA_VERSION} configuration"

msg_info "Validating Compose Configuration"
if ! docker compose --project-directory "${TAIGA_DIR}" -p taiga -f "${TAIGA_DIR}/docker-compose.yml" config >/dev/null; then
  msg_error "The generated Compose configuration does not render (check ${TAIGA_DIR}/.env and ${TAIGA_DIR}/docker-compose.yml)"
  exit 1
fi
msg_ok "Validated Compose Configuration"

msg_info "Creating Taiga Updater"
# taiga-update is the one path install and /usr/bin/update share: it
# resolves the target taiga-docker release, verifies all four taigaio
# images exist at that version and records their digests, moves only
# the version/digest pins in /opt/taiga/.env, pulls the new images
# while the old stack is still running, and only then restarts the
# stack, verifying that the gateway answers afterwards. The generated
# secrets in /opt/taiga/.env and the named volumes are never rewritten
# beyond the pins. If the pull fails the pin is restored and the old
# stack keeps running untouched. Once the new stack has started, the
# taiga-back entrypoint may already have run Django migrations, so a
# pin restore alone cannot undo an upgrade - the updater attempts one
# restart on the restored pin and says so, instead of silently
# downgrading a migrated database.
cat <<'EOF' >/usr/local/bin/taiga-update
#!/usr/bin/env bash
# Usage: taiga-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
compose_file="/opt/taiga/docker-compose.yml"
env_file="/opt/taiga/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Taiga Compose installation found under /opt/taiga" >&2
  exit 1
}
current="$(sed -n 's/^TAIGA_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Taiga version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p taiga --project-directory /opt/taiga -f "${compose_file}" "$@"
}

wait_for_gateway() {
  local _attempt
  for _attempt in {1..60}; do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:9000/ 2>/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

restart_stack() {
  if systemctl is-active --quiet taiga 2>/dev/null; then
    systemctl restart taiga
  else
    systemctl start taiga
  fi
}

resolve_taiga_digest() {
  local repo="$1" version="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://api.github.com/repos/taigaio/taiga-docker/tags?per_page=100' |
    jq -r '.[].name // empty' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Taiga release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet taiga 2>/dev/null; then
    if ! wait_for_gateway; then
      echo "Taiga ${version} is installed but the gateway is not answering; restarting once"
      restart_stack || {
        echo "ERROR: restarting the taiga service failed; see journalctl -u taiga" >&2
        exit 1
      }
      wait_for_gateway || {
        echo "ERROR: Taiga ${version} did not become ready after restart; see journalctl -u taiga" >&2
        exit 1
      }
    fi
    echo "Taiga ${version} is already installed and ready"
  else
    echo "Taiga ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Upstream database upgrades are one-way: never move to an older tag
# than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Taiga ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every taigaio digest before touching the running stack or
# the pin; a version missing any of the four images fails closed and
# leaves the installed release running.
back_digest="$(resolve_taiga_digest taigaio/taiga-back "${version}")" || {
  echo "ERROR: could not resolve the taigaio/taiga-back ${version} digest; leaving ${current} unchanged" >&2
  exit 1
}
front_digest="$(resolve_taiga_digest taigaio/taiga-front "${version}")" || {
  echo "ERROR: could not resolve the taigaio/taiga-front ${version} digest; leaving ${current} unchanged" >&2
  exit 1
}
events_digest="$(resolve_taiga_digest taigaio/taiga-events "${version}")" || {
  echo "ERROR: could not resolve the taigaio/taiga-events ${version} digest; leaving ${current} unchanged" >&2
  exit 1
}
protected_digest="$(resolve_taiga_digest taigaio/taiga-protected "${version}")" || {
  echo "ERROR: could not resolve the taigaio/taiga-protected ${version} digest; leaving ${current} unchanged" >&2
  exit 1
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Taiga ${current} pin in ${env_file}" >&2
}

echo "Updating Taiga ${current} -> ${version}"
sed -i -E "s|^TAIGA_VERSION=.*|TAIGA_VERSION=${version}|; s|^TAIGA_BACK_DIGEST=.*|TAIGA_BACK_DIGEST=${back_digest}|; s|^TAIGA_FRONT_DIGEST=.*|TAIGA_FRONT_DIGEST=${front_digest}|; s|^TAIGA_EVENTS_DIGEST=.*|TAIGA_EVENTS_DIGEST=${events_digest}|; s|^TAIGA_PROTECTED_DIGEST=.*|TAIGA_PROTECTED_DIGEST=${protected_digest}|" \
  "${env_file}"
grep -qxF "TAIGA_VERSION=${version}" "${env_file}" &&
  grep -qxF "TAIGA_BACK_DIGEST=${back_digest}" "${env_file}" &&
  grep -qxF "TAIGA_FRONT_DIGEST=${front_digest}" "${env_file}" &&
  grep -qxF "TAIGA_EVENTS_DIGEST=${events_digest}" "${env_file}" &&
  grep -qxF "TAIGA_PROTECTED_DIGEST=${protected_digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

# Pull before any restart: a failed pull restores the pin and leaves
# the running stack completely untouched.
if ! compose pull; then
  restore_pin
  echo "ERROR: pulling Taiga ${version} failed; the previous release is still running" >&2
  exit 1
fi

start_ok=1
if ! restart_stack; then
  start_ok=0
elif ! wait_for_gateway; then
  start_ok=0
fi

if [[ "${start_ok}" != "1" ]]; then
  # The new taiga-back entrypoint runs Django migrations on startup,
  # so by now the database may already be migrated and the previous
  # release may not read it. Restore the pin and attempt one restart
  # on it, but do not claim a clean rollback: if that stack also
  # fails, the pre-update volume backup is the way back.
  restore_pin
  echo "ERROR: Taiga ${version} did not become ready after restart; restored the ${current} pin in ${env_file} and attempting one restart on the previous release. Caution: the taiga-back entrypoint runs Django migrations on startup, so the database may already be migrated and the previous release may not read it - if the rolled-back stack also fails, restore the pre-update volume backup (above all taiga-db-data) instead of retrying." >&2
  if restart_stack && wait_for_gateway; then
    echo "Rolled back to Taiga ${current} and the gateway is answering; the database migration caveat above still applies" >&2
  else
    echo "ERROR: the rolled-back Taiga ${current} stack also did not become ready; see journalctl -u taiga and restore the pre-update volume backup" >&2
  fi
  exit 1
fi
echo "Updated Taiga to ${version}"
EOF
chmod +x /usr/local/bin/taiga-update
msg_ok "Created Taiga Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/taiga.service <<'EOF'
[Unit]
Description=Taiga project management (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/taiga
ExecStart=/usr/bin/docker compose -p taiga up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p taiga down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Taiga Docker Images"
cd "${TAIGA_DIR}" || exit 1
$STD docker compose -p taiga pull
msg_ok "Pulled Taiga Docker Images"

msg_info "Starting Taiga Service"
$STD systemctl enable --now taiga
msg_ok "Started Taiga Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the
# gateway answers on loopback port 9000 - which proves the gateway and
# the frontend are serving - before claiming success.
msg_info "Waiting for Taiga gateway"
gateway_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:9000/ 2>/dev/null; then
    gateway_ready=1
    break
  fi
  sleep 5
done
if [[ "${gateway_ready}" != "1" ]]; then
  msg_error "Taiga gateway did not become ready on port 9000 (check: journalctl -u taiga -n 50; docker compose -p taiga logs)"
  exit 1
fi
msg_ok "Taiga gateway is ready"

msg_info "Next step: create the first Taiga superuser (interactive, inside this container): docker compose -p taiga --project-directory /opt/taiga exec taiga-back python manage.py createsuperuser"

motd_ssh
customize
cleanup_lxc
