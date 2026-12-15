#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/TheSpaghettiDetective/obico-server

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

# Obico (formerly The Spaghetti Detective) is an AI-powered monitoring
# and control server for 3D printers running OctoPrint or Klipper.
# Upstream publishes it two ways (re-verified 2026-12-15 against
# docker-compose.yml and .github/workflows/build-images.yaml in
# TheSpaghettiDetective/obico-server): the compose file builds the web
# and ml_api images from source over bind-mounted source trees, and
# the build-images workflow publishes the same images prebuilt to
# GHCR for Kubernetes/Helm users (ghcr.io/thespaghettidetective/
# obico-web, and the slim CPU/ONNX
# ghcr.io/thespaghettidetective/obico-ml-api-cpu with the model
# weights baked in at build time). This installer deploys the same
# four services as upstream's compose file — web (Django/Daphne on
# 3334, entrypoint runs migrate/collectstatic), tasks (Celery worker
# with embedded beat), redis and ml_api (Flask/gunicorn on 3333) —
# with the prebuilt images pinned by CalVer and digest, published on
# port 3334 only, and persistent bind mounts under /opt/obico. The
# prebuilt web image already contains the backend and the built
# frontend, so there are no source bind mounts to shadow them; the
# SQLite database and media live on the data/media volumes instead
# of inside the bind-mounted source tree upstream's compose relies
# on. ml_api and redis publish no ports, exactly as in upstream's
# compose file: web and tasks reach them by service name on the
# Compose network, and the ml_api additionally gets a generated
# ML_API_TOKEN so it stays authenticated if it is ever published.
OBICO_DIR="/opt/obico"
# Pinned to the Obico 2026.12.5 release (the newest upstream GitHub
# release at the time of writing; the GHCR release and latest tags
# carry the same digests). Re-verify the digests against
# https://ghcr.io/v2/thespaghettidetective/obico-web/manifests/2026.12.5
# and the obico-ml-api-cpu equivalent before bumping.
OBICO_PINNED_VERSION="2026.12.5"
OBICO_PINNED_WEB_DIGEST="sha256:3764007b4fded7dd598f05731385d73da4659aef66f1477d0d67c7e62c385e4b"
OBICO_PINNED_ML_DIGEST="sha256:4932349fa2dfd11dfe58ade46b868eaf851242095980c1d5e2d450029bf7815e"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Obico version pin -------------------------------------------------------
# Empty var_obico_version installs the pinned release above. Any other
# version is structure-checked here and both GHCR digests are resolved
# live at install time; they cannot be pre-verified against recorded
# digests the way the pin is, and this says so.
OBICO_VERSION="${var_obico_version:-${OBICO_PINNED_VERSION}}"
if [[ ! "${OBICO_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_obico_version: ${OBICO_VERSION} (expected an Obico CalVer release such as ${OBICO_PINNED_VERSION})"
  exit 1
fi

resolve_obico_digest() {
  local repository="$1" version="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repository}/manifests/${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${OBICO_VERSION}" == "${OBICO_PINNED_VERSION}" ]]; then
  OBICO_WEB_DIGEST="${OBICO_PINNED_WEB_DIGEST}"
  OBICO_ML_DIGEST="${OBICO_PINNED_ML_DIGEST}"
else
  msg_warn "var_obico_version overrides the pinned Obico ${OBICO_PINNED_VERSION}; resolving the ${OBICO_VERSION} digests live from GHCR (no recorded digests exist for it)"
  OBICO_WEB_DIGEST="$(resolve_obico_digest thespaghettidetective/obico-web "${OBICO_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for Obico web ${OBICO_VERSION}; refusing to install unpinned"
    exit 1
  }
  OBICO_ML_DIGEST="$(resolve_obico_digest thespaghettidetective/obico-ml-api-cpu "${OBICO_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for Obico ml-api-cpu ${OBICO_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Obico ${OBICO_VERSION}"

install -d -m 0755 "${OBICO_DIR}" "${OBICO_DIR}/data" "${OBICO_DIR}/media"

# Per-install secrets: the Django secret key and the ml_api bearer
# token. Upstream's compose leaves DJANGO_SECRET_KEY unset and the
# server generates one on first start into BASE_DIR/.django_secret_key,
# which only persists because compose bind-mounts the source tree over
# /app; in the prebuilt image that file would die with the container.
# A generated key is therefore persisted here in the mode-0600 .env
# and passed to web/tasks as DJANGO_SECRET_KEY (upstream's documented
# override), so sessions and signed media URLs survive recreates.
django_secret_key="$(openssl rand -hex 32)"
ml_api_token="$(openssl rand -hex 32)"

# Version/digest pins and the secrets, consumed by Compose
# interpolation and bumped by the update path (obico-update). The
# secrets make this file mode 0600 root:root. Additional operator
# settings (EMAIL_*, SITE_USES_HTTPS, DATABASE_URL, ...) may be added
# to this file; obico-update only rewrites the pin lines below.
{
  printf 'OBICO_VERSION=%s\n' "${OBICO_VERSION}"
  printf 'OBICO_WEB_DIGEST=%s\n' "${OBICO_WEB_DIGEST}"
  printf 'OBICO_ML_DIGEST=%s\n' "${OBICO_ML_DIGEST}"
  printf 'DJANGO_SECRET_KEY=%s\n' "${django_secret_key}"
  printf 'ML_API_TOKEN=%s\n' "${ml_api_token}"
} >"${OBICO_DIR}/.env"
chmod 0600 "${OBICO_DIR}/.env"

# The four upstream compose services with the prebuilt images: the
# web/tasks environment mirrors upstream's x-web-defaults verbatim
# except DATABASE_URL, whose upstream default sqlite:////app/db.sqlite3
# only works inside the source bind mount — with the image's code in
# /app it points at the persistent data volume instead (the same
# sqlite:////data/db.sqlite3 layout upstream's Helm chart uses for
# the prebuilt images), while still allowing an operator to set
# DATABASE_URL in .env (e.g. an external PostgreSQL). Likewise the
# Celery beat schedule upstream leaves in the working directory is
# placed on the data volume (again as upstream's Helm chart does),
# so it survives recreates of the tasks container. Media is mounted
# nested at /app/static_build/media — MEDIA_ROOT under STATIC_ROOT —
# so uploads and timelapses persist while collectstatic regenerates
# the static assets around them on every web start.
cat >"${OBICO_DIR}/docker-compose.yml" <<'EOF'
x-web-defaults: &web-defaults
  restart: unless-stopped
  depends_on:
    - redis
  environment:
    OCTOPRINT_TUNNEL_PORT_RANGE: '0-0'
    EMAIL_HOST: '${EMAIL_HOST-}'
    EMAIL_HOST_USER: '${EMAIL_HOST_USER-}'
    EMAIL_HOST_PASSWORD: '${EMAIL_HOST_PASSWORD-}'
    EMAIL_PORT: '${EMAIL_PORT-587}'
    EMAIL_USE_TLS: '${EMAIL_USE_TLS-True}'
    DEFAULT_FROM_EMAIL: '${DEFAULT_FROM_EMAIL-changeme@example.com}'
    DEBUG: '${DEBUG-False}'
    ADMIN_IP_WHITELIST: '${ADMIN_IP_WHITELIST-}'
    SITE_USES_HTTPS: '${SITE_USES_HTTPS-False}'
    SITE_IS_PUBLIC: '${SITE_IS_PUBLIC-False}'
    CSRF_TRUSTED_ORIGINS: '${CSRF_TRUSTED_ORIGINS-}'
    NUM_TRUSTED_PROXIES: '${NUM_TRUSTED_PROXIES-0}'
    SOCIAL_LOGIN: '${SOCIAL_LOGIN-False}'
    REDIS_URL: '${REDIS_URL-redis://redis:6379}'
    DATABASE_URL: '${DATABASE_URL-sqlite:////data/db.sqlite3}'
    INTERNAL_MEDIA_HOST: '${INTERNAL_MEDIA_HOST-http://web:3334}'
    ML_API_HOST: '${ML_API_HOST-http://ml_api:3333}'
    ML_API_TOKEN: '${ML_API_TOKEN-}'
    ACCOUNT_ALLOW_SIGN_UP: '${ACCOUNT_ALLOW_SIGN_UP-False}'
    WEBPACK_LOADER_ENABLED: '${WEBPACK_LOADER_ENABLED-False}'
    TELEGRAM_BOT_TOKEN: '${TELEGRAM_BOT_TOKEN-}'
    TWILIO_ACCOUNT_SID: '${TWILIO_ACCOUNT_SID-}'
    TWILIO_AUTH_TOKEN: '${TWILIO_AUTH_TOKEN-}'
    TWILIO_FROM_NUMBER: '${TWILIO_FROM_NUMBER-}'
    SENTRY_DSN: '${SENTRY_DSN-}'
    PUSHOVER_APP_TOKEN: '${PUSHOVER_APP_TOKEN-}'
    SLACK_CLIENT_ID: '${SLACK_CLIENT_ID-}'
    SLACK_CLIENT_SECRET: '${SLACK_CLIENT_SECRET-}'
    DJANGO_SECRET_KEY: '${DJANGO_SECRET_KEY-}'
    SYNDICATE: '${SYNDICATE-}'
    LLM_API_KEY: '${LLM_API_KEY-}'
    LLM_BASE_URL: '${LLM_BASE_URL-https://api.openai.com/v1}'
    LLM_MODEL_NAME: '${LLM_MODEL_NAME-gpt-4o}'
    VLM_API_KEY: '${VLM_API_KEY-}'
    VLM_BASE_URL: '${VLM_BASE_URL-https://api.openai.com/v1}'
    VLM_MODEL_NAME: '${VLM_MODEL_NAME-gpt-4o}'
    JUSPRIN_BRAND_NAME: '${JUSPRIN_BRAND_NAME-JusPrin}'

services:
  ml_api:
    hostname: ml_api
    restart: unless-stopped
    image: ghcr.io/thespaghettidetective/obico-ml-api-cpu:${OBICO_VERSION}@${OBICO_ML_DIGEST}
    container_name: obico-ml-api
    environment:
      ML_API_TOKEN: ${ML_API_TOKEN}
    tty: true
    # No published port, as in upstream's compose file: only web and
    # tasks call it, by service name. The CPU image loads the ONNX
    # model (weights baked in at build) inside worker boot, hence
    # --timeout 120 and the long healthcheck start period. The image
    # ships curl but no wget, so the healthcheck uses curl.
    command: bash -c "gunicorn --bind 0.0.0.0:3333 --workers 1 --timeout 120 wsgi"
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:3333/hc/ >/dev/null"]
      start_period: 140s
      interval: 30s
      timeout: 10s
      retries: 3

  web:
    <<: *web-defaults
    hostname: web
    image: ghcr.io/thespaghettidetective/obico-web:${OBICO_VERSION}@${OBICO_WEB_DIGEST}
    container_name: obico-web
    ports:
      - "3334:3334"
    # Explicit, not just ml_api: a service-level depends_on replaces
    # (does not merge with) the anchor's, which carries redis.
    depends_on:
      - ml_api
      - redis
    volumes:
      - /opt/obico/data:/data
      - /opt/obico/media:/app/static_build/media
    command: sh -c 'python manage.py migrate && python manage.py resign_media_urls --once-per-key && python manage.py collectstatic -v 2 --noinput && daphne -b 0.0.0.0 -p 3334 config.routing:application'
    healthcheck:
      test: ["CMD-SHELL", "wget --no-verbose --tries=1 --spider --no-check-certificate http://web:3334/hc/"]
      start_period: 30s
      interval: 90s
      timeout: 20s
      retries: 3

  tasks:
    <<: *web-defaults
    hostname: tasks
    image: ghcr.io/thespaghettidetective/obico-web:${OBICO_VERSION}@${OBICO_WEB_DIGEST}
    container_name: obico-tasks
    volumes:
      - /opt/obico/data:/data
      - /opt/obico/media:/app/static_build/media
    command: sh -c "celery -A config worker --beat --schedule=/data/celerybeat-schedule -l info -c 2 -Q realtime,celery"
    healthcheck:
      test: ["CMD-SHELL", "celery -A config inspect ping"]
      start_period: 15s
      interval: 30s
      timeout: 10s
      retries: 3

  redis:
    restart: unless-stopped
    # Pinned 2026-12-15 against the Docker Hub redis:7.2-alpine
    # manifest; re-verify before bumping.
    image: redis:7.2-alpine@sha256:2f66de68111e64c3927859f158f8e666066dae2b97d9f82770a6f37a5aa1c335
    container_name: obico-redis
    healthcheck:
      test: ["CMD", "redis-cli", "--raw", "incr", "ping"]
      start_period: 15s
      interval: 15s
      timeout: 10s
      retries: 20
EOF
chmod 0644 "${OBICO_DIR}/docker-compose.yml"
msg_ok "Installed Obico ${OBICO_VERSION} configuration"

msg_info "Creating Obico Updater"
# obico-update is the one path install and /usr/bin/update share: it
# resolves the target Obico CalVer release and both GHCR digests,
# moves only the pins in /opt/obico/.env, pulls while the old stack
# is still running, and restarts the stack, verifying that the web
# service answers afterwards (the web entrypoint runs migrate on
# start). /opt/obico/data (SQLite database, beat schedule),
# /opt/obico/media and the secrets in /opt/obico/.env beyond the pin
# lines are never rewritten.
cat <<'EOF' >/usr/local/bin/obico-update
#!/usr/bin/env bash
# Usage: obico-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
compose_file="/opt/obico/docker-compose.yml"
env_file="/opt/obico/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Obico Compose installation found under /opt/obico" >&2
  exit 1
}
current="$(sed -n 's/^OBICO_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Obico version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p obico --project-directory /opt/obico -f "${compose_file}" "$@"
}

wait_for_web() {
  local _attempt
  for _attempt in {1..60}; do
    if curl -fsS --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:3334/hc/ 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  return 1
}

resolve_obico_digest() {
  local repository="$1" version="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repository}/manifests/${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${requested}" == "latest" ]]; then
  # Upstream cuts GitHub releases named by CalVer. If the newest
  # release is ever a non-CalVer tag (e.g. a model-weights release),
  # the version check below refuses to update instead of guessing.
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/TheSpaghettiDetective/obico-server/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve an Obico CalVer release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet obico 2>/dev/null; then
    if ! wait_for_web; then
      echo "Obico ${version} is installed but the web service is not answering; restarting once"
      systemctl restart obico || {
        echo "ERROR: restarting the obico service failed; see journalctl -u obico" >&2
        exit 1
      }
      wait_for_web || {
        echo "ERROR: Obico ${version} did not become ready after restart; see journalctl -u obico" >&2
        exit 1
      }
    fi
    echo "Obico ${version} is already installed and ready"
  else
    echo "Obico ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Upstream database migrations are one-way: never move to an older
# tag than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Obico ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve both new image digests before touching the running stack;
# anything unparseable fails closed and leaves ${current} running.
web_digest="$(resolve_obico_digest thespaghettidetective/obico-web "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for Obico web ${version}; leaving ${current} unchanged" >&2
  exit 1
}
ml_digest="$(resolve_obico_digest thespaghettidetective/obico-ml-api-cpu "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for Obico ml-api-cpu ${version}; leaving ${current} unchanged" >&2
  exit 1
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Obico ${current} pin in ${env_file}" >&2
}

echo "Updating Obico ${current} -> ${version} (back up /opt/obico/data, /opt/obico/media and /opt/obico/.env first: the web entrypoint migrates the database on start and a migrated database cannot be assumed readable by ${current})"
sed -i -E "s|^OBICO_VERSION=.*|OBICO_VERSION=${version}|; s|^OBICO_WEB_DIGEST=.*|OBICO_WEB_DIGEST=${web_digest}|; s|^OBICO_ML_DIGEST=.*|OBICO_ML_DIGEST=${ml_digest}|" \
  "${env_file}"
grep -qxF "OBICO_VERSION=${version}" "${env_file}" &&
  grep -qxF "OBICO_WEB_DIGEST=${web_digest}" "${env_file}" &&
  grep -qxF "OBICO_ML_DIGEST=${ml_digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

# Pull while the old stack is still running: a pull failure restores
# the old pin and changes nothing else.
if ! compose pull; then
  restore_pin
  echo "ERROR: pulling Obico ${version} failed" >&2
  exit 1
fi

# From here the web entrypoint runs migrate, and a migrated database
# cannot be read by the older release: if the restart fails, leave
# the new pin live and point at the pre-update backup instead of
# silently downgrading the tag.
if systemctl is-active --quiet obico 2>/dev/null; then
  systemctl restart obico || {
    echo "ERROR: restarting the obico service on ${version} failed; see journalctl -u obico" >&2
    exit 1
  }
else
  compose up -d || {
    echo "ERROR: starting Obico ${version} failed; see journalctl -u obico" >&2
    exit 1
  }
fi
wait_for_web || {
  echo "ERROR: Obico ${version} did not become ready on port 3334; see journalctl -u obico and docker compose -f ${compose_file} logs. The database may already be migrated by ${version}: to roll back, restore /opt/obico/data and /opt/obico/media from your pre-update backup, restore the ${current} pins in ${env_file}, and restart obico" >&2
  exit 1
}
echo "Updated Obico to ${version}"
EOF
chmod +x /usr/local/bin/obico-update
msg_ok "Created Obico Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/obico.service <<'EOF'
[Unit]
Description=Obico 3D printer monitoring server (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/obico
ExecStart=/usr/bin/docker compose -p obico up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p obico down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Obico Docker Images"
cd "${OBICO_DIR}" || exit 1
$STD docker compose -p obico pull
msg_ok "Pulled Obico Docker Images"

msg_info "Starting Obico Service"
$STD systemctl enable --now obico
msg_ok "Started Obico Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until the
# web service answers on 127.0.0.1:3334/hc/ (which also queries the
# database and Redis) and the ml_api answers inside its container
# before claiming success. First start also pulls nothing, but
# migrate, collectstatic and the ml_api model load inside worker
# boot can take minutes on a small container.
msg_info "Waiting for Obico services"
services_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:3334/hc/ 2>/dev/null &&
    docker compose -p obico exec -T ml_api curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:3333/hc/ >/dev/null 2>&1; then
    services_ready=1
    break
  fi
  sleep 10
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "Obico services did not become ready (check: journalctl -u obico -n 50; docker compose -p obico logs)"
  exit 1
fi
msg_ok "Obico services are ready"

# A fresh upstream install only works on localhost until its Django
# site matches the address it is reached at. Register this
# container's <IP>:3334 site (upstream's documented non-interactive
# equivalent of the Admin step), best effort: if the address later
# changes, or a domain/reverse proxy is put in front, re-run the
# same command with that host:port and set SITE_USES_HTTPS /
# CSRF_TRUSTED_ORIGINS in /opt/obico/.env (see the JSON notes).
OBICO_SITE_HOST="$(hostname -I 2>/dev/null | tr ' ' '\n' |
  grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
if [[ -n "${OBICO_SITE_HOST}" ]]; then
  if $STD docker compose -p obico exec -T web python manage.py site --add "${OBICO_SITE_HOST}:3334"; then
    msg_ok "Registered Django site ${OBICO_SITE_HOST}:3334"
  else
    msg_warn "Could not register the Django site for ${OBICO_SITE_HOST}:3334 automatically; run: docker compose -p obico exec web python manage.py site --add ${OBICO_SITE_HOST}:3334"
  fi
else
  msg_warn "Could not determine this container's IP address; register the site manually once known: docker compose -p obico exec web python manage.py site --add <IP>:3334"
fi

msg_info "Next step: log in at http://<container-ip>:3334/admin/ as root@example.com / supersecret (seeded by upstream's migrations) and change that password immediately; printers then connect from OctoPrint/Klipper to this server (see the Obico server guides)"

motd_ssh
customize
cleanup_lxc
