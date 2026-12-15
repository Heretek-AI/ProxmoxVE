#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openfoodfacts/openfoodfacts-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Product Opener (Open Food Facts server) has no single-container or
# native-package install: upstream documents two Docker paths only.
#   * "dev"  (docker/dev.yml): builds the Perl backend/frontend images
#     locally from a full clone, bind-mounts the working tree, and runs
#     the two sibling dependency stacks (openfoodfacts-shared-services,
#     openfoodfacts-auth) via `make dev` one-shot init targets.
#   * "prod" (docker/prod.yml): pulls prebuilt GHCR images
#     (ghcr.io/openfoodfacts/openfoodfacts-server/{backend,frontend}:${TAG},
#     TAG=latest in upstream .env) and attaches to the same shared
#     services (MongoDB/Redis/PostgreSQL/Keycloak) on a shared network;
#     upstream production additionally assumes externally managed NFS
#     volumes, which are replaced here with plain local named volumes.
# This installer follows the documented prod compose path on a single
# host: pinned shallow clones of the three upstream repositories
# (compose files and config bind mounts only; application code ships in
# the GHCR images), the shared-services stack, Keycloak from
# ghcr.io/openfoodfacts/openfoodfacts-auth:main, pre-created external
# volumes/networks, generated credentials, and the same one-shot init
# steps as `make dev` (build taxonomies, build language files, MongoDB
# indexes, ~45 sample products, Postgres tag refresh). The backend
# refuses to start until taxonomies/language files exist in the
# build-cache/podata volumes (verified experimentally: Apache exits
# with "Could not load taxonomy: .../taxonomies-result/units.result").
SERVER_DIR="/opt/product-opener"
SHARED_DIR="/opt/product-opener-shared"
AUTH_DIR="/opt/product-opener-auth"
SERVER_SHA="6e63051ae5c22f70b8aaffcd384031165ab7893c"
SHARED_SHA="2c231da913f8d2c825c52328a2f4ae940cdf4c43"
AUTH_SHA="44343961a47db369fa39a3e8e9ba4c35e4fa7eb4"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  gnupg \
  make \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; it also
# enables and starts docker.
setup_docker

# Product Opener is served from multiple subdomains (world, auth,
# static, images, ...) and Keycloak is reached as auth.<domain> through
# the frontend nginx proxy, so the domain must be a DNS name: an IP
# address cannot be used. Validate per DNS label (RFC 1035) before any
# persistent configuration (Keycloak realm hosts, generated URLs) is
# created. The upstream default openfoodfacts.localhost works when the
# client resolves *.localhost or has matching /etc/hosts entries.
PRODUCT_OPENER_DOMAIN="${var_product_opener_domain:-}"
if [[ -z "$PRODUCT_OPENER_DOMAIN" ]]; then
  read -rp "${TAB3}Enter the Product Opener domain (DNS name, e.g. off.example.com or openfoodfacts.localhost) [openfoodfacts.localhost]: " PRODUCT_OPENER_DOMAIN || PRODUCT_OPENER_DOMAIN=""
  PRODUCT_OPENER_DOMAIN="${PRODUCT_OPENER_DOMAIN:-openfoodfacts.localhost}"
fi
PO_LABEL_OK=1
if [[ -z "$PRODUCT_OPENER_DOMAIN" || ${#PRODUCT_OPENER_DOMAIN} -gt 253 || ! "$PRODUCT_OPENER_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] ||
  [[ ! "$PRODUCT_OPENER_DOMAIN" == *.* ]] || [[ "$PRODUCT_OPENER_DOMAIN" == .* ]] || [[ "$PRODUCT_OPENER_DOMAIN" == *. ]] ||
  [[ "$PRODUCT_OPENER_DOMAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  PO_LABEL_OK=0
else
  IFS='.' read -ra PO_LABELS <<<"$PRODUCT_OPENER_DOMAIN"
  for PO_LABEL in "${PO_LABELS[@]}"; do
    if [[ -z "$PO_LABEL" || ${#PO_LABEL} -gt 63 ||
      ! "$PO_LABEL" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]; then
      PO_LABEL_OK=0
      break
    fi
  done
fi
if [[ "$PO_LABEL_OK" != "1" ]]; then
  msg_error "Invalid domain '${PRODUCT_OPENER_DOMAIN}': a DNS name containing a dot is required (e.g. off.example.com or openfoodfacts.localhost); an IP address cannot be used because Product Opener serves world/auth/static subdomains of the domain."
  exit 1
fi
unset PO_LABEL PO_LABELS PO_LABEL_OK

# Generate credentials instead of keeping the upstream development
# defaults (Keycloak root/test, migrations/dev-migrations,
# Secret123!, productopener/productopener, SuperSecret123!). They are
# written only into the root-only .env files of the three clones; the
# Keycloak admin password is also shown at the end of installation.
SHARED_PG_PASSWORD="$(openssl rand -hex 24)"
PG_BOOTSTRAP_PASSWORD_VALUE="$(openssl rand -hex 24)"
KC_DB_PASSWORD_VALUE="$(openssl rand -hex 24)"
KC_ADMIN_PASSWORD_VALUE="$(openssl rand -hex 24)"
KC_MIGRATIONS_PASSWORD_VALUE="$(openssl rand -hex 24)"
PO_PG_PASSWORD_VALUE="$(openssl rand -hex 24)"
HEALTH_CHECK_KEY_VALUE="$(openssl rand -hex 24)"

# Rewrite one KEY=value line in an upstream .env (values used here never
# contain the sed delimiter or '&').
set_env_value() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "$file"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$file"
  elif grep -q "^# ${key}=" "$file"; then
    sed -i "s|^# ${key}=.*|${key}=${value}|" "$file"
  else
    echo "${key}=${value}" >>"$file"
  fi
}

# Pinned shallow clone: fetch one commit directly (GitHub serves
# reachable SHAs), so the compose files and bind-mounted configs are
# exactly the revisions this installer was written against, while the
# application code itself comes from the GHCR images.
clone_pinned() {
  local url="$1" sha="$2" dir="$3"
  msg_info "Cloning ${dir}"
  install -d -m 0755 "$dir"
  git init -q "$dir"
  git -C "$dir" remote add origin "$url"
  git -C "$dir" fetch -q --depth 1 origin "$sha"
  git -C "$dir" checkout -q FETCH_HEAD
  msg_ok "Cloned ${dir}"
}

msg_info "Installing Product Opener"
clone_pinned "https://github.com/openfoodfacts/openfoodfacts-server.git" "$SERVER_SHA" "$SERVER_DIR"
clone_pinned "https://github.com/openfoodfacts/openfoodfacts-shared-services.git" "$SHARED_SHA" "$SHARED_DIR"
clone_pinned "https://github.com/openfoodfacts/openfoodfacts-auth.git" "$AUTH_SHA" "$AUTH_DIR"

# Folders the server compose bind-mounts from the clone (upstream
# `make create_folders`); docker would create root-owned dirs instead.
# The backend image runs as www-data (uid/gid 1000) and must write to
# the log/data bind mounts, so hand them to uid/gid 1000 (in the dev
# setup these are the developer checkout dirs, already owned by 1000).
install -d -m 0755 \
  "${SERVER_DIR}/logs/apache2" \
  "${SERVER_DIR}/logs/nginx" \
  "${SERVER_DIR}/debug" \
  "${SERVER_DIR}/html/data" \
  "${SERVER_DIR}/sftp" \
  "${SHARED_DIR}/import"
chown 1000:1000 \
  "${SERVER_DIR}/logs/apache2" \
  "${SERVER_DIR}/logs/nginx" \
  "${SERVER_DIR}/debug" \
  "${SERVER_DIR}/html/data" \
  "${SERVER_DIR}/sftp" \
  "${SHARED_DIR}/import"

# External networks/volumes the prod compose files attach to. Upstream
# production points the volumes at NFS clones on OFF infrastructure;
# here they are plain local named volumes. Creating them up front is
# what docker/prod.yml's external:true declarations require.
docker network create off_shared_network >/dev/null 2>&1 || true
docker network create po_off_webnet >/dev/null 2>&1 || true
for PO_VOLUME in html_data users products product_images orgs podata export_files build_cache; do
  docker volume create "po_off_${PO_VOLUME}" >/dev/null
done
unset PO_VOLUME

# Server: prod compose file set (prebuilt images) instead of the dev
# set in upstream .env (COMPOSE_FILE=...;docker/dev.yml builds locally).
# Publish the frontend on host port 80; PRODUCT_OPENER_PORT stays 80 so
# generated URLs match. MONGODB_CACHE_SIZE is lowered from upstream's
# 8 GB dev default to what fits an 8 GB container alongside the stack.
set_env_value "${SERVER_DIR}/.env" "COMPOSE_FILE" "docker-compose.yml;docker/prod.yml;docker/run.yml"
set_env_value "${SERVER_DIR}/.env" "PRODUCT_OPENER_EXPOSE" ""
set_env_value "${SERVER_DIR}/.env" "PRODUCT_OPENER_PORT" "80"
set_env_value "${SERVER_DIR}/.env" "PRODUCT_OPENER_HOST_PORT" "80"
set_env_value "${SERVER_DIR}/.env" "PRODUCT_OPENER_DOMAIN" "$PRODUCT_OPENER_DOMAIN"
set_env_value "${SERVER_DIR}/.env" "MINION_QUEUE" "$PRODUCT_OPENER_DOMAIN"
set_env_value "${SERVER_DIR}/.env" "POSTGRES_PASSWORD" "$PO_PG_PASSWORD_VALUE"
set_env_value "${SERVER_DIR}/.env" "MONGODB_CACHE_SIZE" "1"
set_env_value "${SERVER_DIR}/.env" "HEALTH_CHECK_API_KEY" "$HEALTH_CHECK_KEY_VALUE"
chmod 0600 "${SERVER_DIR}/.env"

# Shared services: keep containers restarted after reboot/crash
# (upstream dev default is RESTART_POLICY=no).
set_env_value "${SHARED_DIR}/.env" "RESTART_POLICY" "always"
set_env_value "${SHARED_DIR}/.env" "POSTGRES_PASSWORD" "$SHARED_PG_PASSWORD"
set_env_value "${SHARED_DIR}/.env" "PG_BOOTSTRAP_PASSWORD" "$PG_BOOTSTRAP_PASSWORD_VALUE"
set_env_value "${SHARED_DIR}/.env" "MONGODB_CACHE_SIZE" "1"
chmod 0600 "${SHARED_DIR}/.env"

# Keycloak: serve as auth.<domain> through the frontend nginx proxy
# (upstream docker-compose-run.yml publishes Keycloak directly because
# KC_HOSTNAME points at :5600 in dev), keep it on loopback only, and run
# the hardened prod startup. The auth compose files get an extra
# restart policy because upstream sets none there.
set_env_value "${AUTH_DIR}/.env" "KC_HOSTNAME" "http://auth.${PRODUCT_OPENER_DOMAIN}"
set_env_value "${AUTH_DIR}/.env" "KEYCLOAK_EXPOSE" "127.0.0.1:"
set_env_value "${AUTH_DIR}/.env" "KEYCLOAK_STARTUP" "prod"
set_env_value "${AUTH_DIR}/.env" "KC_BOOTSTRAP_ADMIN_PASSWORD" "$KC_ADMIN_PASSWORD_VALUE"
set_env_value "${AUTH_DIR}/.env" "KC_MIGRATIONS_PASSWORD" "$KC_MIGRATIONS_PASSWORD_VALUE"
set_env_value "${AUTH_DIR}/.env" "KC_DB_PASSWORD" "$KC_DB_PASSWORD_VALUE"
chmod 0600 "${AUTH_DIR}/.env"
cat >"${AUTH_DIR}/product-opener.yml" <<'OVEREOF'
services:
  keycloak:
    restart: always
  smtp:
    restart: always
OVEREOF
msg_ok "Installed Product Opener"

# Note: run compose from inside each clone. The upstream .env files
# select the compose file set via COMPOSE_FILE with relative paths,
# which Compose resolves against the current directory (verified:
# --project-directory alone does not change that), so cd first.
msg_info "Starting shared services (MongoDB, Redis, PostgreSQL)"
(cd "$SHARED_DIR" && $STD docker compose up -d)
PO_PG_READY=0
for _ in $(seq 1 30); do
  if (cd "$SHARED_DIR" && docker compose exec -T postgresql pg_isready -U postgres) >/dev/null 2>&1; then
    PO_PG_READY=1
    break
  fi
  sleep 2
done
if [[ "$PO_PG_READY" != "1" ]]; then
  msg_error "Shared PostgreSQL did not become ready; investigate with: cd ${SHARED_DIR} && docker compose logs postgresql"
  exit 1
fi
unset PO_PG_READY
msg_ok "Started shared services"

# A freshly initialized shared PostgreSQL may ship a pg_hba.conf that
# only trusts loopback, which rejects Keycloak and Product Opener in
# the Docker networks ("no pg_hba.conf entry for host ..."). Ensure a
# password-authenticated host line exists, then reload.
msg_info "Ensuring PostgreSQL host access for the stack networks"
(cd "$SHARED_DIR" && docker compose exec -T postgresql sh -c 'grep -qx "host all all all scram-sha-256" /var/lib/postgresql/data/pg_hba.conf || echo "host all all all scram-sha-256" >>/var/lib/postgresql/data/pg_hba.conf')
(cd "$SHARED_DIR" && docker compose exec -T postgresql psql -U postgres -c "SELECT pg_reload_conf();") >/dev/null
msg_ok "Ensured PostgreSQL host access"

# Keycloak database role/database (upstream shared-services Makefile
# create_user target, as used by openfoodfacts-auth's own create_user).
msg_info "Creating Keycloak database"
(cd "$SHARED_DIR" && make create_user username=keycloak password="$KC_DB_PASSWORD_VALUE")
msg_ok "Created Keycloak database"

msg_info "Starting Keycloak (auth.${PRODUCT_OPENER_DOMAIN})"
(cd "$AUTH_DIR" && $STD docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml pull)
(cd "$AUTH_DIR" && $STD docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml up -d)
PO_KC_READY=0
for _ in $(seq 1 60); do
  if curl -fsS -m 5 "http://127.0.0.1:5600/realms/openfoodfacts/.well-known/openid-configuration" >/dev/null 2>&1; then
    PO_KC_READY=1
    break
  fi
  sleep 5
done
if [[ "$PO_KC_READY" != "1" ]]; then
  msg_error "Keycloak did not become ready; investigate with: cd ${AUTH_DIR} && docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml logs keycloak"
  exit 1
fi
unset PO_KC_READY
msg_ok "Started Keycloak"

PO_JOBS="$(nproc)"
if [[ "$PO_JOBS" -gt 8 ]]; then
  PO_JOBS=8
fi

msg_info "Pulling Product Opener images and initializing data"
(cd "$SERVER_DIR" && $STD docker compose pull)
# Same one-shot init as upstream `make dev` (init_backend), run against
# the prebuilt backend image instead of a locally built one. Taxonomy
# results are fetched from the upstream build-cache repository into
# the build_cache volume; the backend cannot start without them.
(cd "$SERVER_DIR" && docker compose run --rm --no-deps backend scripts/taxonomies/build_tags_taxonomy.pl "*" -j "$PO_JOBS")
(cd "$SERVER_DIR" && docker compose run --rm --no-deps backend perl -I/opt/product-opener/lib -I/opt/perl/local/lib/perl5 /opt/product-opener/scripts/build_lang.pl)
msg_ok "Initialized Product Opener data"

msg_info "Starting Product Opener"
(cd "$SERVER_DIR" && $STD docker compose up -d)
msg_ok "Started Product Opener"

# Post-start one-shots from upstream `make dev`: MongoDB indexes, the
# ~45-product sample dataset (images skipped), and the Postgres tag
# refresh. The refresh targets the optional external Query service;
# it still completes (and the API serves from MongoDB) without it.
msg_info "Indexing MongoDB and importing sample data"
(cd "$SERVER_DIR" && docker compose run --rm backend perl /opt/product-opener/scripts/create_mongodb_indexes.pl)
(cd "$SERVER_DIR" && docker compose run --rm -e SKIP_SAMPLE_IMAGES=1 backend bash /opt/product-opener/scripts/import_sample_data.sh)
(cd "$SERVER_DIR" && docker compose run --rm backend perl /opt/product-opener/scripts/refresh_postgres.pl)
msg_ok "Imported sample data"

# Re-download/updater used by update_script in ct/product-opener.sh.
# It re-pulls all three stacks' images, re-runs the taxonomy/language
# init against the (persisted) build-cache/podata volumes, and
# recreates the containers.
cat >"${SERVER_DIR}/product-opener-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/product-opener-shared
if ! docker compose pull; then
  printf 'docker compose pull (shared services) failed; check journalctl -u product-opener.\n' >&2
  exit 1
fi
docker compose up -d
cd /opt/product-opener-auth
if ! docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml pull; then
  printf 'docker compose pull (Keycloak) failed; check journalctl -u product-opener.\n' >&2
  exit 1
fi
docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml up -d
cd /opt/product-opener
if ! docker compose pull; then
  printf 'docker compose pull (Product Opener) failed; check journalctl -u product-opener.\n' >&2
  exit 1
fi
PO_UPDATE_JOBS="$(nproc)"
if [[ "$PO_UPDATE_JOBS" -gt 8 ]]; then
  PO_UPDATE_JOBS=8
fi
docker compose run --rm --no-deps backend scripts/taxonomies/build_tags_taxonomy.pl "*" -j "$PO_UPDATE_JOBS"
docker compose run --rm --no-deps backend perl -I/opt/product-opener/lib -I/opt/perl/local/lib/perl5 /opt/product-opener/scripts/build_lang.pl
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${SERVER_DIR}/product-opener-update.src"
unset PO_JOBS

msg_info "Creating systemd service"
cat >/etc/systemd/system/product-opener.service <<'SVCEOF'
[Unit]
Description=Product Opener (Open Food Facts server) Docker Compose stacks
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=0
ExecStart=/bin/bash -c 'cd /opt/product-opener-shared && docker compose up -d && cd /opt/product-opener-auth && docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml up -d && cd /opt/product-opener && docker compose up -d'
ExecStop=/bin/bash -c 'cd /opt/product-opener && docker compose down; cd /opt/product-opener-auth && docker compose -f docker-compose.yml -f docker-compose-run.yml -f product-opener.yml down; cd /opt/product-opener-shared && docker compose down'

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
$STD systemctl enable product-opener
msg_ok "Created systemd service"

msg_info "Keycloak admin at http://auth.${PRODUCT_OPENER_DOMAIN}/admin (user: root, password: ${KC_ADMIN_PASSWORD_VALUE})"
msg_info "Product Opener at http://world.${PRODUCT_OPENER_DOMAIN} (point DNS for ${PRODUCT_OPENER_DOMAIN} and its subdomains at this container, or add /etc/hosts entries on your client)"
msg_info "Account verification e-mails are captured by the local smtp4dev container at http://127.0.0.1:5605/ inside this container (e.g. over an SSH tunnel)"

motd_ssh
customize
cleanup_lxc
