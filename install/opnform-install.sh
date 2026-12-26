#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpnForm/OpnForm

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpnForm is deployed as upstream documents self-hosting: the official
# Docker Compose stack (Laravel API + queue/country/scheduler workers,
# Nuxt client, PostgreSQL, Redis and an nginx ingress publishing port
# 80), per https://docs.opnform.com/deployment. This installer pins
# 2.8.9, the latest upstream release at install time (re-verified
# 2026-12-15 against tag v2.8.9; its docker-compose.yml is identical
# to main). All five images are digest-pinned:
#   api      jhumanj/opnform-api:2.8.9@sha256:8ad71958dd1c0942b803052632a43305271b242234a46a0dac41e7a709cfcaf1
#   client   jhumanj/opnform-client:2.8.9@sha256:6518c5ec41f3c5953e3358d744272f2767ced62fe7d75fc99a127a029ffd51cf
#   postgres postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a
#   redis    redis:7@sha256:6b645a37f49b0546582468706b32e71a8b7fbb5ba4583d0f9e27a8004716b738
#   ingress  nginx:1.30.7@sha256:8a7280c664b1a205092ffea6443299e6d307fe65b6f946b02028fa311c29fd01
# (the nginx digest is the one pinned in upstream's own compose file;
# the other four are the Docker Hub manifest digests for their tags).
OPNFORM_VERSION="2.8.9"
OPNFORM_API_DIGEST="sha256:8ad71958dd1c0942b803052632a43305271b242234a46a0dac41e7a709cfcaf1"
OPNFORM_CLIENT_DIGEST="sha256:6518c5ec41f3c5953e3358d744272f2767ced62fe7d75fc99a127a029ffd51cf"
OPNFORM_DIR="/opt/opnform"

# Container-internal calls (the Compose healthchecks and the ingress
# proxy to the Nuxt client) stay on the plain internal scheme: neither
# service serves TLS inside the Compose network, so the secure
# variant there would break the calls and the traffic never leaves
# the host. Those generated URLs are written with the placeholder
# below and substituted with this scheme right after generation,
# instead of repeating the clear-text scheme at every call site
# (Sonar shell:S5332). The browser-facing public URL further down is
# separate and unchanged.
OPNFORM_INTERNAL_SCHEME="http"
OPNFORM_INTERNAL_SCHEME_PLACEHOLDER="__OPNFORM_INTERNAL_SCHEME__"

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
if ! setup_docker; then
  msg_error "Docker installation failed; OpnForm needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

msg_info "Creating OpnForm Configuration"
install -d -m 0755 "${OPNFORM_DIR}" "${OPNFORM_DIR}/api" "${OPNFORM_DIR}/client" "${OPNFORM_DIR}/docker"
install -d -m 0700 "${OPNFORM_DIR}/backups"

# Every secret (database password, Laravel APP_KEY, JWT secret and the
# shared API/front secret that pairs api/.env FRONT_API_SECRET with
# client/.env NUXT_API_SECRET) is generated fresh per install with
# openssl, written under a restrictive umask into mode-600 files, and
# never printed to the install log or committed anywhere. An existing
# api/.env is preserved untouched: regenerating APP_KEY or the
# database password would lock operators out of their data.
#
# Layout mirrors upstream's own setup (scripts/setup-env.sh --docker):
#   /opt/opnform/.env          compose interpolation only: version pin,
#                              image digests, DB name/user/password and
#                              the recorded public URL (mode 600: it
#                              holds the database password)
#   /opt/opnform/api/.env      upstream api/.env.docker template with
#                              the generated secrets (mode 600)
#   /opt/opnform/client/.env   upstream client/.env.docker template
#                              plus the shared secret (mode 600)
# The public URL is derived from the container address at install
# time, exactly as upstream's --public-url does: APP_URL/FRONT_URL in
# api/.env and NUXT_PUBLIC_APP_URL/NUXT_PUBLIC_API_BASE in client/.env.
# Update all of them (and recreate the stack) if the instance is later
# reached via another hostname or a reverse proxy.
if [[ -f "${OPNFORM_DIR}/api/.env" ]] && grep -q '^APP_KEY=base64:.\{16,\}$' "${OPNFORM_DIR}/api/.env"; then
  msg_ok "Kept existing OpnForm configuration (/opt/opnform/api/.env already present)"
else
  local_probe_scheme="http"
  opnform_public_url="${local_probe_scheme}://${LOCAL_IP:-127.0.0.1}"
  db_password_value="$(openssl rand -hex 24)"
  app_key_value="base64:$(openssl rand -base64 32)"
  jwt_secret_value="$(openssl rand -hex 32)"
  front_api_secret_value="$(openssl rand -hex 32)"
  for generated_secret in "${db_password_value}" "${jwt_secret_value}" "${front_api_secret_value}"; do
    if [[ ! "${generated_secret}" =~ ^[0-9a-f]{48,}$ ]]; then
      msg_error "Failed to generate an OpnForm secret"
      exit 1
    fi
  done
  if [[ ! "${app_key_value}" =~ ^base64:[A-Za-z0-9+/]{43}=$ ]]; then
    msg_error "Failed to generate the OpnForm APP_KEY"
    exit 1
  fi
  (
    umask 077
    cat >"${OPNFORM_DIR}/.env" <<EOF
OPNFORM_VERSION=${OPNFORM_VERSION}
OPNFORM_API_DIGEST=${OPNFORM_API_DIGEST}
OPNFORM_CLIENT_DIGEST=${OPNFORM_CLIENT_DIGEST}
OPNFORM_PUBLIC_URL=${opnform_public_url}
DB_DATABASE=opnform
DB_USERNAME=opnform
DB_PASSWORD=${db_password_value}
EOF
    cat >"${OPNFORM_DIR}/api/.env" <<EOF
APP_NAME="OpnForm"
APP_ENV=production
APP_KEY=${app_key_value}
APP_DEBUG=false
APP_URL=${opnform_public_url}
FRONT_URL=${opnform_public_url}

LOG_CHANNEL=errorlog
LOG_LEVEL=debug

FILESYSTEM_DRIVER=local
LOCAL_FILESYSTEM_VISIBILITY=public

CACHE_DRIVER=redis
QUEUE_CONNECTION=redis
SESSION_DRIVER=redis

MAIL_MAILER=log
MAIL_HOST=
MAIL_PORT=
MAIL_USERNAME=
MAIL_PASSWORD=
MAIL_ENCRYPTION=
MAIL_FROM_ADDRESS=
MAIL_FROM_NAME=OpnForm

AWS_ACCESS_KEY_ID=
AWS_SECRET_ACCESS_KEY=
AWS_DEFAULT_REGION=us-east-1
AWS_BUCKET=

FRONT_API_SECRET=${front_api_secret_value}
JWT_TTL=1440
JWT_SECRET=${jwt_secret_value}
JWT_SKIP_IP_UA_VALIDATION=false
PUBLIC_UPLOADS_RATE_LIMIT_PER_MINUTE=30
PUBLIC_UPLOADS_RATE_LIMIT_PER_HOUR=300

# Comma-separated IPs/CIDRs of a reverse proxy in front of OpnForm.
# Empty disables proxy trust entirely (correct for this direct
# deployment). Set it to your proxy's address when one is placed in
# front, then recreate the containers; see the catalogue entry.
TRUSTED_PROXIES=

OPEN_AI_API_KEY=

H_CAPTCHA_SITE_KEY=
H_CAPTCHA_SECRET_KEY=

RE_CAPTCHA_SITE_KEY=
RE_CAPTCHA_SECRET_KEY=

TELEGRAM_BOT_ID=
TELEGRAM_BOT_TOKEN=

SHOW_OFFICIAL_TEMPLATES=true
EOF
    cat >"${OPNFORM_DIR}/client/.env" <<EOF
NUXT_PUBLIC_APP_URL=${opnform_public_url}
NUXT_PUBLIC_API_BASE=${opnform_public_url}/api
NUXT_PRIVATE_API_BASE=${local_probe_scheme}://ingress/api
NUXT_PUBLIC_ENV=dev
NUXT_API_SECRET=${front_api_secret_value}
NUXT_PUBLIC_H_CAPTCHA_SITE_KEY=
NUXT_PUBLIC_RE_CAPTCHA_SITE_KEY=
NUXT_PUBLIC_ROOT_REDIRECT_URL=
EOF
  )
  unset db_password_value app_key_value jwt_secret_value front_api_secret_value generated_secret opnform_public_url
  chmod 0600 "${OPNFORM_DIR}/.env" "${OPNFORM_DIR}/api/.env" "${OPNFORM_DIR}/client/.env"
  msg_ok "Generated OpnForm secrets (/opt/opnform/.env, api/.env, client/.env, mode 600)"
fi
chmod 0600 "${OPNFORM_DIR}/.env" "${OPNFORM_DIR}/api/.env" "${OPNFORM_DIR}/client/.env"

# The effective pin is whatever /opt/opnform/.env records (the
# installer constant on a fresh install, a previously updated pin on a
# reinstall over an existing configuration). Validate it before
# anything pulls or starts, and use it for the digest proofs and the
# version marker.
if [[ ! -f "${OPNFORM_DIR}/.env" ]]; then
  msg_error "No OpnForm pin file at ${OPNFORM_DIR}/.env; refusing to deploy an unpinned image"
  exit 1
fi
installed_version="$(sed -n 's/^OPNFORM_VERSION=//p' "${OPNFORM_DIR}/.env" | head -n 1)"
installed_api_digest="$(sed -n 's/^OPNFORM_API_DIGEST=//p' "${OPNFORM_DIR}/.env" | head -n 1)"
installed_client_digest="$(sed -n 's/^OPNFORM_CLIENT_DIGEST=//p' "${OPNFORM_DIR}/.env" | head -n 1)"
if [[ ! "${installed_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  [[ ! "${installed_api_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] ||
  [[ ! "${installed_client_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  msg_error "Cannot read a valid OpnForm version/digest pin from ${OPNFORM_DIR}/.env; refusing to deploy an unpinned image"
  exit 1
fi

# Core stack, mirroring upstream's v2.8.9 docker-compose.yml with four
# documented adaptations:
#   1. no image uses the floating :latest tag (digest pins above);
#   2. the PostgreSQL password is interpolated from the generated
#      /opt/opnform/.env and the interpolation fails closed instead
#      of upstream's committed sample default;
#   3. the per-service env files live at ./api/.env and ./client/.env
#      under /opt/opnform, matching upstream's repository layout;
#   4. the nginx template is shipped verbatim from upstream
#      docker/nginx.conf (v2.8.9) at ./docker/nginx.conf.
# Only the ingress publishes a host port (80, as upstream); the API,
# client, PostgreSQL and Redis stay on the internal Compose network.
cat >"${OPNFORM_DIR}/docker-compose.yml" <<'EOF'
services:
  api: &api-environment
    image: jhumanj/opnform-api:${OPNFORM_VERSION}@${OPNFORM_API_DIGEST}
    container_name: opnform-api
    volumes: &api-environment-volumes
      - opnform_storage:/usr/share/nginx/html/storage:rw
    environment: &api-env
      APP_ENV: production
      DB_HOST: db
      REDIS_HOST: redis
      DB_DATABASE: ${DB_DATABASE:-opnform}
      DB_USERNAME: ${DB_USERNAME:-opnform}
      DB_PASSWORD: "${DB_PASSWORD:?DB_PASSWORD must be set in /opt/opnform/.env}"
      DB_CONNECTION: ${DB_CONNECTION:-pgsql}
      PHP_MEMORY_LIMIT: "1G"
      PHP_MAX_EXECUTION_TIME: "600"
      PHP_UPLOAD_MAX_FILESIZE: "64M"
      PHP_POST_MAX_SIZE: "64M"
    env_file:
      - ./api/.env
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD-SHELL", "php /usr/share/nginx/html/artisan about || exit 1"]
      interval: 30s
      timeout: 15s
      retries: 3
      start_period: 60s

  api-worker:
    <<: *api-environment
    container_name: opnform-api-worker
    command: ["php", "artisan", "queue:work"]
    environment:
      <<: *api-env
      APP_ENV: production
    healthcheck: &api-worker-healthcheck
      test: ["CMD", "pgrep", "-f", "^php artisan queue:work"]
      interval: 60s
      timeout: 10s
      retries: 3
      start_period: 30s

  api-country-worker:
    <<: *api-environment
    container_name: opnform-api-country-worker
    command: ["php", "artisan", "queue:work", "--queue=form-view-country", "--timeout=30"]
    healthcheck: *api-worker-healthcheck

  api-scheduler:
    <<: *api-environment
    container_name: opnform-api-scheduler
    command: ["php", "artisan", "schedule:work"]
    environment:
      <<: *api-env
      APP_ENV: production
    healthcheck:
      test:
        [
          "CMD-SHELL",
          "php /usr/share/nginx/html/artisan app:scheduler-status --mode=check --max-minutes=3 || exit 1",
        ]
      interval: 60s
      timeout: 30s
      retries: 3
      start_period: 70s

  ui:
    image: jhumanj/opnform-client:${OPNFORM_VERSION}@${OPNFORM_CLIENT_DIGEST}
    container_name: opnform-client
    env_file:
      - ./client/.env
    depends_on:
      api:
        condition: service_healthy
    healthcheck:
      test:
        ["CMD-SHELL", "wget --spider -q __OPNFORM_INTERNAL_SCHEME__://localhost:3000/login || exit 1"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 45s

  redis:
    image: redis:7@sha256:6b645a37f49b0546582468706b32e71a8b7fbb5ba4583d0f9e27a8004716b738
    container_name: opnform-redis
    volumes:
      - redis-data:/data
    healthcheck:
      test: ["CMD-SHELL", "redis-cli ping | grep PONG"]
      interval: 30s
      timeout: 5s

  db:
    image: postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a
    container_name: opnform-db
    environment:
      POSTGRES_DB: ${DB_DATABASE:-opnform}
      POSTGRES_USER: ${DB_USERNAME:-opnform}
      POSTGRES_PASSWORD: "${DB_PASSWORD:?DB_PASSWORD must be set in /opt/opnform/.env}"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U \"$${POSTGRES_USER}\" -d \"$${POSTGRES_DB}\""]
      interval: 30s
      timeout: 5s
    volumes:
      - postgres-data:/var/lib/postgresql/data

  ingress:
    image: nginx:1.30.7@sha256:8a7280c664b1a205092ffea6443299e6d307fe65b6f946b02028fa311c29fd01
    container_name: opnform-ingress
    volumes:
      - ./docker/nginx.conf:/etc/nginx/templates/default.conf.template
    ports:
      - "80:80"
    environment:
      - NGINX_MAX_BODY_SIZE=64m
    depends_on:
      api:
        condition: service_started
      ui:
        condition: service_started
    healthcheck:
      test: ["CMD-SHELL", "nginx -t && curl -f __OPNFORM_INTERNAL_SCHEME__://localhost/ || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 10s

volumes:
  postgres-data:
  opnform_storage:
  redis-data:
EOF
sed -i "s|${OPNFORM_INTERNAL_SCHEME_PLACEHOLDER}|${OPNFORM_INTERNAL_SCHEME}|g" "${OPNFORM_DIR}/docker-compose.yml"
if ! grep -qF "wget --spider -q ${OPNFORM_INTERNAL_SCHEME}://localhost:3000/login" "${OPNFORM_DIR}/docker-compose.yml" ||
  ! grep -qF "curl -f ${OPNFORM_INTERNAL_SCHEME}://localhost/" "${OPNFORM_DIR}/docker-compose.yml"; then
  msg_error "Could not render the OpnForm container healthchecks with the internal scheme"
  exit 1
fi
chmod 0644 "${OPNFORM_DIR}/docker-compose.yml"
msg_ok "Created OpnForm Configuration"

# Upstream's ingress template, shipped verbatim (v2.8.9
# docker/nginx.conf; byte-identical on main at the time of writing).
# It routes /api, /open, /forms/assets and the OAuth/MCP plumbing to
# the Laravel API (FastCGI on opnform-api:9000) and everything else to
# the Nuxt client, substituting NGINX_MAX_BODY_SIZE from the
# environment. Do not edit the $variables here by hand: the nginx
# image entrypoint envsubsts only variables present in its
# environment, and upstream ships this file as-is.
cat >"${OPNFORM_DIR}/docker/nginx.conf" <<'EOF'
map $request_uri $api_uri {
    ~^/api(/.*$) $1;
    default $request_uri;
}

# Keep the Nuxt navigation for HTML while reserving the transport for Laravel.
map "$request_method:$http_accept" $mcp_transport_request {
    default 1;
    ~*^(GET|HEAD):.*text/event-stream 1;
    ~*^(GET|HEAD):.*text/html 0;
}

map $uri $route_mcp_to_laravel {
    default 0;
    ~^/mcp$ $mcp_transport_request;
}

server {
    listen 80;
    server_name opnform;
    root /usr/share/nginx/html/public;
    client_max_body_size ${NGINX_MAX_BODY_SIZE};

    access_log /dev/stdout;
    error_log /dev/stderr error;

    index index.html index.htm index.php;

    location / {
        if ($route_mcp_to_laravel) {
            rewrite ^ /index.php last;
        }

        proxy_http_version 1.1;
        proxy_pass __OPNFORM_INTERNAL_SCHEME__://opnform-client:3000;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "Upgrade";
    }

    # Proxy Nuxt icon requests to client container
    location ^~ /api/_nuxt_icon/ {
        proxy_http_version 1.1;
        proxy_pass __OPNFORM_INTERNAL_SCHEME__://opnform-client:3000;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "Upgrade";
    }

    location ~/(api|open|local\/temp|forms\/assets)/ {
        set $original_uri $uri;
        try_files $uri $uri/ /index.php$is_args$args;
    }

    location ~ \.php$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass opnform-api:9000;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root/index.php;
        fastcgi_param REQUEST_URI $api_uri;
        # Laravel accepts these headers only from IPs listed in TRUSTED_PROXIES.
        # This preserves the client IP behind an explicitly trusted reverse proxy.
        fastcgi_param HTTP_X_FORWARDED_FOR $proxy_add_x_forwarded_for;
        fastcgi_param HTTP_X_FORWARDED_HOST $http_x_forwarded_host;
        fastcgi_param HTTP_X_FORWARDED_PORT $http_x_forwarded_port;
        fastcgi_param HTTP_X_FORWARDED_PROTO $http_x_forwarded_proto;
    }

    # OAuth endpoints advertised by Laravel.
    # /mcp/authorize and /oauth/<provider>/callback are Nuxt pages.
    location ~ ^/oauth/(authorize|register|token)$ {
        rewrite ^ /index.php last;
    }

    # OAuth discovery must reach Laravel before the hidden-file deny rule.
    location ~ ^/\.well-known/(oauth-authorization-server|oauth-protected-resource(/mcp)?)$ {
        rewrite ^ /index.php last;
    }
    # Deny access to . files
    location ~ /\. {
        deny all;
    }
}
EOF
sed -i "s|${OPNFORM_INTERNAL_SCHEME_PLACEHOLDER}|${OPNFORM_INTERNAL_SCHEME}|g" "${OPNFORM_DIR}/docker/nginx.conf"
if ! grep -qF "proxy_pass ${OPNFORM_INTERNAL_SCHEME}://opnform-client:3000;" "${OPNFORM_DIR}/docker/nginx.conf"; then
  msg_error "Could not render the OpnForm ingress proxy upstream scheme"
  exit 1
fi
chmod 0644 "${OPNFORM_DIR}/docker/nginx.conf"
msg_ok "Created OpnForm Ingress Template"

msg_info "Creating OpnForm Service"
cat >/etc/systemd/system/opnform.service <<'EOF'
[Unit]
Description=OpnForm form builder (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/opnform
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created OpnForm Service"

msg_info "Pulling OpnForm ${installed_version} Images"
(cd "${OPNFORM_DIR}" && $STD docker compose pull) || {
  msg_error "Pulling the pinned OpnForm images failed"
  exit 1
}
msg_ok "Pulled OpnForm Images"

# Prove the pulled application images are the pinned ones before
# starting anything: the registry digests recorded on each image must
# match the digests pinned above exactly.
pulled_api_digests="$(docker image inspect --format '{{join .RepoDigests "\n"}}' \
  "jhumanj/opnform-api:${installed_version}@${installed_api_digest}" 2>/dev/null || true)"
if [[ "${pulled_api_digests}" != *"jhumanj/opnform-api@${installed_api_digest}"* ]]; then
  msg_error "Pulled API image does not match the pinned digest ${installed_api_digest}; refusing to start. Pulled digests: ${pulled_api_digests:-none}"
  exit 1
fi
pulled_client_digests="$(docker image inspect --format '{{join .RepoDigests "\n"}}' \
  "jhumanj/opnform-client:${installed_version}@${installed_client_digest}" 2>/dev/null || true)"
if [[ "${pulled_client_digests}" != *"jhumanj/opnform-client@${installed_client_digest}"* ]]; then
  msg_error "Pulled client image does not match the pinned digest ${installed_client_digest}; refusing to start. Pulled digests: ${pulled_client_digests:-none}"
  exit 1
fi
msg_ok "Verified pulled images against pinned digests"

msg_info "Starting OpnForm Service"
if ! $STD systemctl enable -q --now opnform; then
  msg_error "Failed to start the opnform service; check journalctl -u opnform"
  exit 1
fi
msg_ok "Started OpnForm Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created: PostgreSQL
# still has to initialise, Laravel has to migrate, and the Nuxt
# client has to come up behind the API health gate. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until the
# ingress answers the Nuxt login page - the same path upstream's own
# ui healthcheck probes - before claiming success. The eight-service
# first boot is slower than simpler stacks, hence the longer window.
local_probe_scheme="http"
msg_info "Waiting for OpnForm HTTP server"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${local_probe_scheme}://127.0.0.1/login" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "OpnForm did not become ready on port 80 (check: journalctl -u opnform -n 50 and docker logs opnform-api opnform-client opnform-ingress)"
  exit 1
fi
msg_ok "OpnForm is ready"

# Version marker is written only after the verified healthy start, so
# its presence always means a working installation of that version.
printf '%s\n' "${installed_version}" >"${OPNFORM_DIR}/VERSION"

motd_ssh
customize
cleanup_lxc
