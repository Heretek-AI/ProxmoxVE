#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/instructure/canvas-lms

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

# Canvas LMS upstream (instructure/canvas-lms) publishes no current
# container images: the Docker Hub instructure/canvas-lms tags (master,
# stable, beta) date from 2019, and there are no GitHub releases to take
# digests from. The supported single-host path upstream ships is its
# docker-compose.yml (re-verified 2026-12-15 at v5.14.2, the newest v*
# tag): a web service built from the repo-root Dockerfile (on the
# instructure/ruby-passenger base), a jobs service running delayed_job
# from the same image, a PostgreSQL service built from
# docker-compose/postgres (postgres:14 plus pgvector and Canvas's
# postgresql.conf.sample tuning), and redis:alpine. Upstream's manual
# Docker flow (doc/docker/developing_with_docker.md) copies
# docker-compose/config/*.yml into config/, builds the images, runs
# script/install_assets.sh (bundle install, yarn install, asset
# compile), then `rake db:create db:initial_setup`, then starts the
# stack. This installer follows that flow inside the LXC with only the
# documented adaptations in the generated Compose file: the web
# service publishes port 80 on the LXC's own network namespace (upstream
# publishes nothing and expects a host proxy), PostgreSQL and Redis get
# healthchecks and explicit depends_on conditions, Redis is pinned by
# digest instead of the floating alpine tag, and every secret comes
# from the mode-0600 /opt/canvas-lms/.env this installer generates
# instead of upstream's published example values (its example
# PostgreSQL password and example ENCRYPTION_KEY). The first build happens at install
# time inside the container and is long — plan for it (see the JSON
# notes).
CANVAS_DIR="/opt/canvas-lms"
CANVAS_SOURCE_DIR="${CANVAS_DIR}/source"
CANVAS_BACKUP_DIR="${CANVAS_DIR}/backups"
# Pinned to v5.14.2, the newest v* tag upstream publishes (the daily
# release/YYYY-MM-DD tags are development snapshots, and the GitHub
# releases API returns none for this repo). The SHA-256 is the
# codeload tarball digest for this tag, recorded so the download is
# verified before anything is extracted; re-verify (download
# https://github.com/instructure/canvas-lms/archive/refs/tags/v5.14.2.tar.gz
# and sha256sum it) before bumping either pin.
CANVAS_PINNED_VERSION="v5.14.2"
CANVAS_PINNED_SHA256="63c57cc0dc9010764457d1e9f7758df56185740c29f0db2e09fb3ba2ceb0960e"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gzip \
  iproute2 \
  openssl \
  tar
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; Canvas LMS needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# --- Canvas domain -------------------------------------------------------------
# Canvas builds absolute links (and mail, LTI and file URLs) from the host
# in config/domain.yml, so it wants a real FQDN whose DNS record points at
# this container — override at create time with
# var_canvas_domain=<fqdn-you-own>. Without it the container's first IPv4
# address is used: Canvas still serves, but hostname-dependent features
# (outgoing mail links, LTI tool launches) carry the IP until
# source/config/domain.yml is edited and the stack is restarted.
CANVAS_DOMAIN="${var_canvas_domain:-}"
CANVAS_DOMAIN="$(printf '%s' "${CANVAS_DOMAIN}" | tr '[:upper:]' '[:lower:]')"
if [[ -z "${CANVAS_DOMAIN}" ]]; then
  CANVAS_DOMAIN="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
fi
if [[ -z "${CANVAS_DOMAIN}" ]]; then
  msg_error "Could not determine this container's IP address; set var_canvas_domain to a hostname or IP and re-create."
  exit 1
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

CANVAS_DOMAIN_IS_IP=0
if is_valid_ipv4 "${CANVAS_DOMAIN}"; then
  CANVAS_DOMAIN_IS_IP=1
elif [[ ! "${CANVAS_DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]] ||
  [[ "${#CANVAS_DOMAIN}" -gt 253 ]]; then
  msg_error "Invalid var_canvas_domain: ${CANVAS_DOMAIN} (expected a bare DNS hostname or IPv4 address, no scheme, port or path)"
  exit 1
fi

if [[ "${CANVAS_DOMAIN_IS_IP}" -eq 1 ]]; then
  CANVAS_MAIL_DOMAIN="canvas.local"
  msg_warn "var_canvas_domain is unset and the container IP ${CANVAS_DOMAIN} is used: Canvas wants a real FQDN. Edit ${CANVAS_SOURCE_DIR}/config/domain.yml (and outgoing_mail.yml) once DNS exists, then restart canvas-lms (systemctl restart canvas-lms)."
else
  CANVAS_MAIL_DOMAIN="${CANVAS_DOMAIN}"
fi

# --- Canvas version pin ----------------------------------------------------------
# Only the recorded pinned release can be installed: its tarball digest
# above is the verification anchor, and no digest exists for any other
# tag. A newer upstream snapshot becomes installable only by bumping
# CANVAS_PINNED_VERSION + CANVAS_PINNED_SHA256 in this file (and the
# copies in the generated canvas-update helper) after verifying the new
# tarball.
CANVAS_VERSION="${var_canvas_version:-${CANVAS_PINNED_VERSION}}"
if [[ ! "${CANVAS_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_canvas_version: ${CANVAS_VERSION} (expected a Canvas release tag such as ${CANVAS_PINNED_VERSION})"
  exit 1
fi
if [[ "${CANVAS_VERSION}" != "${CANVAS_PINNED_VERSION}" ]]; then
  msg_error "var_canvas_version ${CANVAS_VERSION} is not the pinned Canvas release ${CANVAS_PINNED_VERSION}; refusing to install an unverified tarball. Bump CANVAS_PINNED_VERSION and CANVAS_PINNED_SHA256 in install/canvas-lms-install.sh after verifying the newer upstream snapshot."
  exit 1
fi

if [[ -e "${CANVAS_DIR}" ]] && [[ -n "$(ls -A "${CANVAS_DIR}" 2>/dev/null)" ]]; then
  msg_error "${CANVAS_DIR} already exists; refusing to overwrite an existing installation"
  exit 1
fi

# Per-install secrets, mirroring upstream's own generators: the
# encryption_key db:generate_security_key writes is SecureRandom.hex(64)
# (128 hex chars); the PostgreSQL password and the first administrator's
# password are random hex. Upstream's docker initial setup reads the
# administrator from CANVAS_LMS_ADMIN_EMAIL /
# CANVAS_LMS_ADMIN_PASSWORD (db:configure_admin) and the account name
# from CANVAS_LMS_ACCOUNT_NAME, so all three are passed to
# db:initial_setup below — nothing interactive, no published defaults.
# Every secret lives only in /opt/canvas-lms/.env (mode 0600, root:root);
# Compose interpolates it and passes selected values into the services.
encryption_key="$(openssl rand -hex 64)"
postgres_password="$(openssl rand -hex 32)"
admin_password="$(openssl rand -hex 20)"
admin_email="admin@${CANVAS_MAIL_DOMAIN}"
account_name="Canvas LMS"

msg_info "Installing Canvas LMS ${CANVAS_VERSION}"
install -d -m 0755 "${CANVAS_DIR}" "${CANVAS_SOURCE_DIR}"
install -d -m 0700 "${CANVAS_BACKUP_DIR}"
{
  printf 'CANVAS_LMS_VERSION=%s\n' "${CANVAS_VERSION}"
  printf 'CANVAS_DOMAIN=%s\n' "${CANVAS_DOMAIN}"
  printf 'ENCRYPTION_KEY=%s\n' "${encryption_key}"
  printf 'POSTGRES_PASSWORD=%s\n' "${postgres_password}"
  printf 'CANVAS_LMS_ADMIN_EMAIL=%s\n' "${admin_email}"
  printf 'CANVAS_LMS_ADMIN_PASSWORD=%s\n' "${admin_password}"
  printf 'CANVAS_LMS_ACCOUNT_NAME="%s"\n' "${account_name}"
  printf 'CANVAS_LMS_STATS_COLLECTION=opt_out\n'
} >"${CANVAS_DIR}/.env"
chmod 0600 "${CANVAS_DIR}/.env"

# Download and verify the pinned source tarball before extracting it.
tarball_tmp="$(mktemp)"
trap 'rm -f "${tarball_tmp}"' EXIT
msg_info "Downloading Canvas LMS ${CANVAS_VERSION} source tarball (about 200 MB)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 900 \
  -o "${tarball_tmp}" \
  "https://github.com/instructure/canvas-lms/archive/refs/tags/${CANVAS_VERSION}.tar.gz"
if ! printf '%s  %s\n' "${CANVAS_PINNED_SHA256}" "${tarball_tmp}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded Canvas LMS ${CANVAS_VERSION} tarball failed SHA-256 verification; refusing to install."
  exit 1
fi
tar -xzf "${tarball_tmp}" -C "${CANVAS_SOURCE_DIR}" --strip-components=1
rm -f "${tarball_tmp}"
trap - EXIT
for required in Dockerfile docker-compose.yml \
  docker-compose/config/security.yml docker-compose/postgres/Dockerfile \
  script/install_assets.sh; do
  if [[ ! -f "${CANVAS_SOURCE_DIR}/${required}" ]]; then
    msg_error "Extracted Canvas LMS tarball is missing ${required}; refusing to continue."
    exit 1
  fi
done
msg_ok "Downloaded and verified Canvas LMS ${CANVAS_VERSION} source"

# Upstream's Docker flow copies docker-compose/config/*.yml into
# config/ (database.yml reads POSTGRES_PASSWORD from the environment,
# redis/cache/delayed-job configs point at the compose service names,
# security.yml takes ENCRYPTION_KEY from the environment). Two files
# are then adapted for this single-host install: domain.yml carries
# this container's host instead of upstream's example host, and
# outgoing_mail.yml points at a local SMTP address instead of upstream's
# mailcatcher example — no mail server is installed here, so edit
# config/outgoing_mail.yml to a real SMTP server before relying on
# Canvas notifications.
cp "${CANVAS_SOURCE_DIR}"/docker-compose/config/*.yml "${CANVAS_SOURCE_DIR}/config/"
cat >"${CANVAS_SOURCE_DIR}/config/domain.yml" <<EOF
development:
  domain: "${CANVAS_DOMAIN}"

production:
  domain: "${CANVAS_DOMAIN}"
  ssl: true
EOF
cat >"${CANVAS_SOURCE_DIR}/config/outgoing_mail.yml" <<EOF
development: &default
  address: "127.0.0.1"
  port: 25
  domain: "${CANVAS_MAIL_DOMAIN}"
  outgoing_address: "canvas@${CANVAS_MAIL_DOMAIN}"
  default_name: "Canvas LMS"

production:
  <<: *default
EOF
# Migrations dump schema to db/structure.sql inside the bind-mounted
# source tree, whose files are root-owned here while the container runs
# as its docker user; upstream's docker_dev_setup.sh touches the file
# world-writable for exactly this reason, and so does this installer
# (the canvas-update helper does the same on the staging tree).
install -m 0666 /dev/null "${CANVAS_SOURCE_DIR}/db/structure.sql"
chmod 0644 "${CANVAS_SOURCE_DIR}/config/domain.yml" \
  "${CANVAS_SOURCE_DIR}/config/outgoing_mail.yml"
msg_warn "No SMTP server is installed in this container: outgoing mail will fail until ${CANVAS_SOURCE_DIR}/config/outgoing_mail.yml points at a real server (then restart canvas-lms)."

# The adapted Compose file. Services, build contexts and the named
# volumes match upstream's docker-compose.yml +
# config/docker-compose.override.yml.example; the deltas are the ones
# listed in the header comment (published web port, healthchecks,
# pinned Redis, generated secrets instead of the example literals, and
# a redis_data volume so the cache/queue data survives recreation).
# web is Canvas's passenger/nginx image on port 80 inside the LXC
# network namespace — publishing "80:80" there is the whole point of
# running this as its own container, so no other port mapping exists.
cat >"${CANVAS_DIR}/docker-compose.yml" <<'EOF'
x-canvas-app: &canvas-app
  build:
    context: /opt/canvas-lms/source
  links:
    - postgres
    - redis
  depends_on:
    postgres:
      condition: service_healthy
    redis:
      condition: service_healthy
  environment:
    POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    ENCRYPTION_KEY: ${ENCRYPTION_KEY}
    RAILS_ENV: development
  volumes: &canvas-volumes
    - /opt/canvas-lms/source:/usr/src/app
    - api_docs:/usr/src/app/public/doc/api
    - brandable_css_brands:/usr/src/app/app/stylesheets/brandable_css_brands
    - bundler:/home/docker/.bundle
    - canvas-docker-gems:/home/docker/.gem
    - js-utils_es:/usr/src/app/packages/js-utils/es
    - js-utils_lib:/usr/src/app/packages/js-utils/lib
    - js-utils_node_modules:/usr/src/app/packages/js-utils/node_modules
    - locales:/usr/src/app/config/locales/generated
    - log:/usr/src/app/log
    - node_modules:/usr/src/app/node_modules
    - pacts:/usr/src/app/pacts
    - public_dist:/usr/src/app/public/dist
    - reports:/usr/src/app/reports
    - styleguide:/usr/src/app/app/views/info
    - tmp:/usr/src/app/tmp
    - translations:/usr/src/app/public/javascripts/translations
    - yardoc:/usr/src/app/.yardoc
    - yarn-cache:/home/docker/.cache/yarn

services:
  postgres:
    build:
      context: /opt/canvas-lms/source/docker-compose/postgres
    container_name: canvas-lms-postgres
    restart: unless-stopped
    environment:
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    volumes:
      - pg_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 5s
      timeout: 5s
      retries: 20
      start_period: 20s

  # Upstream pins nothing here (redis:alpine); the digest is the
  # alpine manifest recorded at authoring time. Re-verify against
  # https://hub.docker.com/v2/repositories/library/redis/tags/alpine
  # before bumping.
  redis:
    image: redis:alpine@sha256:7c001f908c1ff6b7cb87fabf75dce17abea4de0f4a4a1e26d94a43a7c2a4ddb2
    container_name: canvas-lms-redis
    restart: unless-stopped
    volumes:
      - redis_data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 5s
      retries: 20
      start_period: 10s

  web:
    <<: *canvas-app
    container_name: canvas-lms-web
    restart: unless-stopped
    ports:
      - "80:80"

  jobs:
    <<: *canvas-app
    container_name: canvas-lms-jobs
    restart: unless-stopped
    command: bundle exec script/delayed_job run

volumes:
  api_docs: {}
  brandable_css_brands: {}
  bundler: {}
  canvas-docker-gems: {}
  js-utils_es: {}
  js-utils_lib: {}
  js-utils_node_modules: {}
  locales: {}
  log: {}
  node_modules: {}
  pacts: {}
  pg_data: {}
  public_dist: {}
  redis_data: {}
  reports: {}
  styleguide: {}
  tmp: {}
  translations: {}
  yardoc: {}
  yarn-cache: {}
EOF
chmod 0644 "${CANVAS_DIR}/docker-compose.yml"
msg_ok "Installed Canvas LMS ${CANVAS_VERSION} configuration"

msg_info "Creating Canvas LMS Updater"
# canvas-update is the one path install and /usr/bin/update share for
# bringing the source forward. It re-downloads the SHA-256-verified
# pinned tarball into a staging tree, takes a pg_dump of the
# development database (the RAILS_ENV this stack runs) into
# /opt/canvas-lms/backups, swaps the source tree, rebuilds the
# web/postgres images, reinstalls gems and assets
# (script/install_assets.sh), runs the Canvas migrations
# (rake db:migrate) and restarts the stack. CANVAS_LMS_VERSION in
# .env is advanced only after the web service answers on port 80, and
# any failure before that point leaves the recorded version untouched
# with the previous source kept at source.prev plus the dump path
# printed — after the migration step a downgrade is a restore from
# that dump, not a tag flip, and the helper says so instead of
# pretending otherwise. Only the pinned release recorded here can be
# built: newer upstream snapshots need a maintainer pin bump in this
# install script (see the header pin comment).
cat <<'EOF' >/usr/local/bin/canvas-update
#!/usr/bin/env bash
# Usage: canvas-update [<pinned-version>]
set -euo pipefail

requested="${1:-}"
CANVAS_DIR="/opt/canvas-lms"
SOURCE_DIR="${CANVAS_DIR}/source"
PREVIOUS_SOURCE_DIR="${CANVAS_DIR}/source.prev"
ENV_FILE="${CANVAS_DIR}/.env"
COMPOSE_FILE="${CANVAS_DIR}/docker-compose.yml"
BACKUP_DIR="${CANVAS_DIR}/backups"
PINNED_VERSION="v5.14.2"
PINNED_SHA256="63c57cc0dc9010764457d1e9f7758df56185740c29f0db2e09fb3ba2ceb0960e"

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" && -d "${SOURCE_DIR}" ]] || {
  echo "ERROR: no Canvas LMS Compose installation found under ${CANVAS_DIR}" >&2
  exit 1
}
current="$(sed -n 's/^CANVAS_LMS_VERSION=//p' "${ENV_FILE}" | head -n 1)"
[[ "${current}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Canvas version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
target="${requested:-${PINNED_VERSION}}"
if [[ "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  target="v${target}"
fi
[[ "${target}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Canvas version '${requested}' (expected the pinned release ${PINNED_VERSION})" >&2
  exit 1
}
if [[ "${target}" != "${PINNED_VERSION}" ]]; then
  echo "ERROR: canvas-update only builds the pinned Canvas ${PINNED_VERSION} (its tarball SHA-256 is recorded in the updater); ${target} has no recorded digest. Bump CANVAS_PINNED_VERSION and CANVAS_PINNED_SHA256 in install/canvas-lms-install.sh after verifying the newer upstream snapshot, reinstall the updater, and retry." >&2
  exit 1
fi

compose() {
  docker compose -p canvas-lms --project-directory "${CANVAS_DIR}" -f "${COMPOSE_FILE}" "$@"
}

wait_ready() {
  local _attempt code
  for _attempt in {1..120}; do
    code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null || true)"
    case "${code}" in
      2* | 3*) return 0 ;;
    esac
    sleep 5
  done
  return 1
}

wait_for_postgres() {
  local _attempt
  for _attempt in {1..60}; do
    if compose exec -T postgres pg_isready -U postgres >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${target}" == "${current}" ]]; then
  # A deliberately stopped service must stay stopped; only an
  # active-but-unanswering stack is restarted once here.
  if systemctl is-active --quiet canvas-lms 2>/dev/null; then
    if ! wait_ready; then
      echo "Canvas LMS ${target} is installed but the web service is not answering; restarting once"
      systemctl restart canvas-lms || {
        echo "ERROR: restarting the canvas-lms service failed; see journalctl -u canvas-lms" >&2
        exit 1
      }
      wait_ready || {
        echo "ERROR: Canvas LMS ${target} did not become ready after restart; see journalctl -u canvas-lms" >&2
        exit 1
      }
    fi
    echo "Canvas LMS ${target} is already installed and ready"
  else
    echo "Canvas LMS ${target} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

canvas_domain="$(sed -n 's/^CANVAS_DOMAIN=//p' "${ENV_FILE}" | head -n 1)"
[[ -n "${canvas_domain}" ]] || {
  echo "ERROR: cannot read CANVAS_DOMAIN from ${ENV_FILE}; refusing to rebuild with an unknown host" >&2
  exit 1
}
case "${canvas_domain}" in
  *.*) mail_domain="${canvas_domain}" ;;
  *) mail_domain="canvas.local" ;;
esac
# A bare IPv4 host also matches *.* above, and canvas.local is the
# right mail domain for it; detect the IPv4 shape explicitly.
if [[ "${canvas_domain}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  mail_domain="canvas.local"
fi

staging_dir="$(mktemp -d "${CANVAS_DIR}/.update-staging.XXXXXX")"
trap 'rm -rf "${staging_dir}"' EXIT
tarball="${staging_dir}/canvas.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 900 \
  -o "${tarball}" \
  "https://github.com/instructure/canvas-lms/archive/refs/tags/${target}.tar.gz"
printf '%s  %s\n' "${PINNED_SHA256}" "${tarball}" | sha256sum -c - >/dev/null 2>&1 || {
  echo "ERROR: downloaded Canvas LMS ${target} tarball failed SHA-256 verification; leaving ${current} untouched" >&2
  exit 1
}
install -d -m 0755 "${staging_dir}/source"
tar -xzf "${tarball}" -C "${staging_dir}/source" --strip-components=1
for required in Dockerfile docker-compose.yml \
  docker-compose/config/security.yml docker-compose/postgres/Dockerfile \
  script/install_assets.sh; do
  [[ -f "${staging_dir}/source/${required}" ]] || {
    echo "ERROR: extracted Canvas LMS ${target} tarball is missing ${required}; leaving ${current} untouched" >&2
    exit 1
  }
done
cp "${staging_dir}/source"/docker-compose/config/*.yml "${staging_dir}/source/config/"
install -m 0666 /dev/null "${staging_dir}/source/db/structure.sql"
cat >"${staging_dir}/source/config/domain.yml" <<YML
development:
  domain: "${canvas_domain}"

production:
  domain: "${canvas_domain}"
  ssl: true
YML
cat >"${staging_dir}/source/config/outgoing_mail.yml" <<YML
development: &default
  address: "127.0.0.1"
  port: 25
  domain: "${mail_domain}"
  outgoing_address: "canvas@${mail_domain}"
  default_name: "Canvas LMS"

production:
  <<: *default
YML

install -d -m 0700 "${BACKUP_DIR}"
stamp="$(date +%Y%m%d%H%M%S)"
dump_file="${BACKUP_DIR}/canvas-development-${stamp}.sql.gz"
dump_tmp="${dump_file}.tmp"
compose up -d postgres redis || {
  echo "ERROR: starting PostgreSQL/Redis for the pre-update dump failed; leaving ${current} untouched" >&2
  exit 1
}
wait_for_postgres || {
  echo "ERROR: PostgreSQL did not become ready for the pre-update dump; leaving ${current} untouched" >&2
  exit 1
}
compose exec -T postgres pg_dump -U postgres -d canvas_development | gzip >"${dump_tmp}" || {
  rm -f "${dump_tmp}"
  echo "ERROR: pre-update pg_dump failed; leaving ${current} untouched" >&2
  exit 1
}
gzip -t "${dump_tmp}" && [[ -s "${dump_tmp}" ]] || {
  rm -f "${dump_tmp}"
  echo "ERROR: pre-update pg_dump is empty or corrupt; leaving ${current} untouched" >&2
  exit 1
}
mv "${dump_tmp}" "${dump_file}"
chmod 0600 "${dump_file}"
cp -a "${ENV_FILE}" "${BACKUP_DIR}/env-${stamp}.bak"
chmod 0600 "${BACKUP_DIR}/env-${stamp}.bak"
echo "Pre-update database dump: ${dump_file}"

was_active=0
if systemctl is-active --quiet canvas-lms 2>/dev/null; then
  was_active=1
fi
compose down || {
  echo "ERROR: stopping the Canvas LMS stack failed; ${current} is still installed (dump: ${dump_file})" >&2
  exit 1
}

rm -rf "${PREVIOUS_SOURCE_DIR}"
mv "${SOURCE_DIR}" "${staging_dir}/source-old"
if ! mv "${staging_dir}/source" "${SOURCE_DIR}"; then
  mv "${staging_dir}/source-old" "${SOURCE_DIR}"
  echo "ERROR: swapping in the ${target} source tree failed; restored ${current} source" >&2
  exit 1
fi
mv "${staging_dir}/source-old" "${PREVIOUS_SOURCE_DIR}"

rollback_hint="previous source kept at ${PREVIOUS_SOURCE_DIR}; pre-update database dump at ${dump_file}; recorded version left at ${current} in ${ENV_FILE}"
if ! compose build; then
  echo "ERROR: building Canvas LMS ${target} images failed; ${rollback_hint}" >&2
  exit 1
fi
compose up -d postgres redis || {
  echo "ERROR: starting PostgreSQL/Redis on ${target} failed; ${rollback_hint}" >&2
  exit 1
}
wait_for_postgres || {
  echo "ERROR: PostgreSQL did not become ready on ${target}; ${rollback_hint}" >&2
  exit 1
}
if ! compose run --rm web ./script/install_assets.sh; then
  echo "ERROR: reinstalling gems/assets for ${target} failed; ${rollback_hint}" >&2
  exit 1
fi
if ! compose run --rm web bundle exec rake db:migrate; then
  echo "ERROR: Canvas ${target} database migration failed; the migrated database may no longer be readable by ${current} - restore ${dump_file} into canvas_development (and put ${PREVIOUS_SOURCE_DIR} back at ${SOURCE_DIR}) before retrying; ${rollback_hint}" >&2
  exit 1
fi

if [[ "${was_active}" == "1" ]]; then
  systemctl restart canvas-lms || {
    echo "ERROR: restarting the canvas-lms service on ${target} failed; see journalctl -u canvas-lms; ${rollback_hint}" >&2
    exit 1
  }
else
  compose up -d || {
    echo "ERROR: starting Canvas LMS ${target} failed; see journalctl -u canvas-lms; ${rollback_hint}" >&2
    exit 1
  }
fi
wait_ready || {
  echo "ERROR: Canvas LMS ${target} did not become ready on port 80; see journalctl -u canvas-lms and docker compose -f ${COMPOSE_FILE} logs; ${rollback_hint}" >&2
  exit 1
}

# The recorded version moves only now that the new stack has been
# verified answering, so a failed update never labels the old install
# as the new release.
sed -i -E "s|^CANVAS_LMS_VERSION=.*|CANVAS_LMS_VERSION=${target}|" "${ENV_FILE}"
grep -qxF "CANVAS_LMS_VERSION=${target}" "${ENV_FILE}" || {
  echo "ERROR: version marker update did not apply to ${ENV_FILE}; ${target} is running but unrecorded - fix the marker manually; ${rollback_hint}" >&2
  exit 1
}
echo "Updated Canvas LMS to ${target} (previous source kept at ${PREVIOUS_SOURCE_DIR})"
EOF
chmod +x /usr/local/bin/canvas-update
msg_ok "Created Canvas LMS Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/canvas-lms.service <<'EOF'
[Unit]
Description=Canvas LMS (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/canvas-lms
ExecStart=/usr/bin/docker compose -p canvas-lms up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p canvas-lms down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

compose_canvas() {
  docker compose -p canvas-lms --project-directory "${CANVAS_DIR}" -f "${CANVAS_DIR}/docker-compose.yml" "$@"
}

# Build the web/jobs and postgres images from the verified source.
# This is the slow step of the install: the ruby-passenger base,
# Canvas's gems and the pgvector PostgreSQL build all happen here, on
# this container's own CPU, because upstream publishes no current
# images to pull instead.
msg_info "Building Canvas LMS images (first build; this can take a long time)"
cd "${CANVAS_DIR}" || exit 1
$STD compose_canvas build
msg_ok "Built Canvas LMS images"

msg_info "Starting PostgreSQL and Redis"
$STD compose_canvas up -d postgres redis
msg_ok "Started PostgreSQL and Redis"

msg_info "Waiting for PostgreSQL"
db_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if compose_canvas exec -T postgres pg_isready -U postgres >/dev/null 2>&1; then
    db_ready=1
    break
  fi
  sleep 5
done
if [[ "${db_ready}" != "1" ]]; then
  msg_error "PostgreSQL did not become ready (check: docker compose -p canvas-lms logs postgres)"
  exit 1
fi
msg_ok "PostgreSQL is ready"

# Upstream's manual Docker flow, in upstream's order: bundle/yarn
# install and asset compile first (writes into the named volumes the
# web service serves from), then db:create + db:initial_setup, which
# migrates the development database and loads the initial data —
# default accounts, notifications and, from the CANVAS_LMS_ADMIN_*
# environment above, the first administrator. The test database
# upstream's setup script also migrates is a development artifact and
# is deliberately not created here.
msg_info "Installing Canvas LMS gems and compiling assets (this can take a long time)"
$STD compose_canvas run --rm web ./script/install_assets.sh
msg_ok "Installed gems and compiled assets"

msg_info "Initializing Canvas LMS database and first administrator"
$STD compose_canvas run --rm --env-file "${CANVAS_DIR}/.env" \
  web bundle exec rake db:create db:initial_setup
msg_ok "Initialized Canvas LMS database"

msg_info "Starting Canvas LMS Service"
$STD systemctl enable --now canvas-lms
msg_ok "Started Canvas LMS Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the web
# service answers on port 80 with a success or redirect response
# before claiming success.
msg_info "Waiting for Canvas LMS to answer"
services_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  services_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null || true)"
  case "${services_code}" in
  2* | 3*)
    services_ready=1
    break
    ;;
  esac
  sleep 5
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "Canvas LMS did not become ready on port 80 (check: journalctl -u canvas-lms -n 50; docker compose -p canvas-lms logs)"
  exit 1
fi
msg_ok "Canvas LMS is answering on port 80"

msg_info "First administrator: ${admin_email} — the generated password is in ${CANVAS_DIR}/.env (CANVAS_LMS_ADMIN_PASSWORD, mode 0600). Sign in and change it right away."

motd_ssh
customize
cleanup_lxc
