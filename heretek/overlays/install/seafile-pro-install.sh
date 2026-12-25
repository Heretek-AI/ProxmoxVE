#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/haiwen/seafile

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker images. SeaFile Professional Edition is
# published as Docker images (haiwen/seafile-admin-docs manual
# setup_pro_by_docker; since 12.0 the images are on Docker Hub with no
# credentials needed), so this installer deploys upstream's documented
# PE Docker stack inside the LXC: the Seafile Pro server
# (seafileltd/seafile-pro-mc, which bundles Seahub/Seafile/file
# server), MariaDB, Redis (the integrated cache since Seafile 13.0;
# memcached is no longer recommended) and SeaSearch
# (seafileltd/seasearch, the default search indexer since 14.0 -
# unlike CE, PE enables search by default). Re-verified 2026-12-15
# against the Seafile admin manual (setup/setup_pro_by_docker and
# setup/system_requirements: Docker deployment with SeaSearch needs
# 2 cores / 2 GiB minimum; the setup page recommends at least 4 GiB
# RAM and a 4-core CPU, which this installer uses) and the PE
# templates at manual.seafile.com/14.0/repo/docker/pro (env,
# seafile-server.yml, seasearch.yml): SEAFILE_IMAGE=
# seafileltd/seafile-pro-mc:14.0-latest, db mariadb:10.11, redis
# integrated, SeaSearch required SEASEARCH_TOKEN, persistent dirs
# /opt/seafile-data (server), /opt/seafile-mysql/db (database) and
# /opt/seasearch-data (search index). Honest deviations from the
# upstream template, all documented in the frontend notes: upstream
# puts the optional Caddy (caddy-docker-proxy, label-driven, needs
# the Docker socket) in front and leaves the Seafile container's
# "80:80" port commented out; inside an LXC this installer publishes
# the Seafile container on port 80 directly and omits Caddy (put a
# TLS reverse proxy in front yourself - see upstream's caddy.yml /
# HTTPS docs). The optional SeaDoc service (seafileltd/sdoc-server,
# ENABLE_SEADOC - upstream's PE template defaults it on) is omitted,
# exactly as the CE installer omits it: it is a separate service with
# its own database, disabled here, core sync and share work without
# it. The notification/metadata servers likewise stay disabled.
# Digests are the Docker Hub manifest digests for the pinned tags
# (re-verify before bumping:
# https://hub.docker.com/v2/repositories/seafileltd/seafile-pro-mc/tags/14.0.12,
# https://hub.docker.com/v2/repositories/seafileltd/seasearch/tags/1.0-latest,
# https://hub.docker.com/v2/repositories/library/mariadb/tags/10.11,
# https://hub.docker.com/v2/repositories/library/redis/tags/7.4).
SEAFILE_PRO_VERSION="14.0.12"
SEAFILE_PRO_DIGEST="sha256:36d290a633426d74c20b1d97275ea37bf06508f4c1695c6601c78981bd1c49bd"
MARIADB_VERSION="10.11"
MARIADB_DIGEST="sha256:aed943ea1f5904cc600bc1459fb25fe09b1a4cf76b6c1ef9a65af57a8b9f1738"
REDIS_VERSION="7.4"
REDIS_DIGEST="sha256:6b645a37f49b0546582468706b32e71a8b7fbb5ba4583d0f9e27a8004716b738"
SEASEARCH_VERSION="1.0-latest"
SEASEARCH_DIGEST="sha256:1d5c3f0bbbae5716be0c4b6222ac80e0310233d31683a7e989b4dfd9976514af"
SEAFILE_DIR="/opt/seafile"
SEAFILE_DATA_DIR="/opt/seafile-data"
SEAFILE_MYSQL_DIR="/opt/seafile-mysql/db"
SEASEARCH_DATA_DIR="/opt/seasearch-data"
READY_URL="http://127.0.0.1:80/"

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

# SEAFILE_SERVER_HOSTNAME is required by upstream compose (the :?
# interpolation fails closed without it) and is baked into the server
# config (SERVER_IP) and the MariaDB seafile user host on first boot.
# Prefer an explicitly supplied hostname; fall back to this container's
# IP for LAN-only first access (editable later in .env - note the
# built-in nginx and Seahub still validate against it, so set the real
# hostname before exposing the service). Refuse a value that is
# neither a DNS name/IP nor safe to embed unquoted in .env: reject
# whitespace, quotes and shell/compose metacharacters outright rather
# than quoting around them.
SEAFILE_SERVER_HOSTNAME="${var_seafile_pro_hostname:-}"
if [[ -z "$SEAFILE_SERVER_HOSTNAME" ]]; then
  if [[ -n "${LOCAL_IP:-}" ]]; then
    SEAFILE_SERVER_HOSTNAME="$LOCAL_IP"
  elif [ -t 0 ]; then
    read -rp "${TAB3}Enter the SeaFile Pro server hostname or IP (e.g. seafile.example.com): " SEAFILE_SERVER_HOSTNAME || SEAFILE_SERVER_HOSTNAME=""
  fi
fi
if [[ -z "$SEAFILE_SERVER_HOSTNAME" ||
  ! "$SEAFILE_SERVER_HOSTNAME" =~ ^[A-Za-z0-9._-]+$ ||
  "$SEAFILE_SERVER_HOSTNAME" == .* || "$SEAFILE_SERVER_HOSTNAME" == *. ]]; then
  msg_error "Invalid or missing SeaFile Pro server hostname '${SEAFILE_SERVER_HOSTNAME}': supply a DNS name or IP via var_seafile_pro_hostname (e.g. seafile.example.com). Refusing to write a .env upstream would reject or misparse."
  exit 1
fi

# Optional timezone override, validated the same way (it lands in the
# .env and the container environment; upstream expects e.g. Etc/UTC).
SEAFILE_TIME_ZONE="${var_seafile_pro_timezone:-Etc/UTC}"
if [[ ! "$SEAFILE_TIME_ZONE" =~ ^[A-Za-z0-9._+\/-]+$ ]]; then
  msg_error "Invalid timezone '${SEAFILE_TIME_ZONE}': refusing to write it into the SeaFile Pro .env."
  exit 1
fi

# Optional SeaFile Pro license (upstream Customer Center file
# seafile-license.txt). The operator supplies the license file content
# at install time via var_seafile_pro_license; it is written verbatim
# (mode 600, under umask 077, through a temp file swapped into place)
# to ${SEAFILE_DATA_DIR}/seafile-license.txt - the volume root inside
# the container - BEFORE the stack first starts, and then dropped
# from this script's environment. It is never written into .env and
# never committed anywhere. An unset or whitespace-only value means
# no license file: upstream explicitly supports running PE without a
# paid license in a trial mode limited to three users ("If the
# license file has a different name or cannot be read, Seafile server
# will start in trial mode with most THREE users" - activating the
# license section of setup_pro_by_docker), so an absent license is a
# warning, not an install failure. Validate only shape (printable
# text, bounded length): the license format is upstream's, and
# rejecting a valid license over format assumptions would be worse
# than trying it. Operators who already hold the file can also skip
# this variable entirely and copy seafile-license.txt into
# ${SEAFILE_DATA_DIR} after install, then restart the seafile
# service - the same upstream activation flow.
SEAFILE_PRO_LICENSE="${var_seafile_pro_license:-}"
case "${SEAFILE_PRO_LICENSE//[[:space:]]/}" in
"") SEAFILE_PRO_LICENSE="" ;;
esac
LICENSE_INSTALLED=0
if [[ -n "$SEAFILE_PRO_LICENSE" ]]; then
  if [[ ${#SEAFILE_PRO_LICENSE} -gt 16384 ||
    "$SEAFILE_PRO_LICENSE" =~ [^[:print:][:space:]] ]]; then
    msg_error "Invalid SeaFile Pro license supplied via var_seafile_pro_license: refusing to write non-printable or oversized (>16 KiB) license content. Supply the seafile-license.txt content as printable text, or leave the variable unset to run in trial mode (max 3 users)."
    exit 1
  fi
fi

# Generated secrets, never committed and never reused across installs.
# Upstream requires JWT_PRIVATE_KEY of at least 32 characters; the
# database and Redis passwords and the initial admin password are
# likewise random hex generated here (openssl rand -hex). They live
# only in /opt/seafile/.env (mode 600, written under umask 077 so the
# file is never briefly world-readable). The initial admin password
# is additionally recorded once in /opt/seafile/.admin-credentials
# (mode 600) for the operator; the INIT_* values are scrubbed from
# .env after the first successful start (they are only consumed on
# first boot - see below).
# SeaSearch admin: upstream's template defaults INIT_SS_ADMIN_* to
# the Seafile admin credentials and derives SEASEARCH_TOKEN as
# base64(INIT_SS_ADMIN_USER:INIT_SS_ADMIN_PASSWORD). That token must
# stay in .env permanently (the Seafile container presents it on
# every start), so reusing the Seafile admin password would leave a
# long-lived base64 copy of it behind after the scrub. Instead this
# installer generates a DISTINCT SeaSearch admin password: the token
# then decodes only to the SeaSearch credential, which is recorded in
# .admin-credentials and scrubbed from .env like the other INIT_*
# bootstrap values. The SeaSearch first admin is created from
# INIT_SS_ADMIN_* on first boot only.
SEAFILE_JWT_PRIVATE_KEY="$(openssl rand -hex 32)"
SEAFILE_MYSQL_DB_PASSWORD="$(openssl rand -hex 32)"
SEAFILE_MYSQL_ROOT_PASSWORD="$(openssl rand -hex 32)"
REDIS_PASSWORD="$(openssl rand -hex 32)"
INIT_SEAFILE_ADMIN_PASSWORD="$(openssl rand -hex 24)"
INIT_SS_ADMIN_PASSWORD="$(openssl rand -hex 32)"
for secret_value in "$SEAFILE_JWT_PRIVATE_KEY" "$SEAFILE_MYSQL_DB_PASSWORD" "$SEAFILE_MYSQL_ROOT_PASSWORD" "$REDIS_PASSWORD" "$INIT_SS_ADMIN_PASSWORD"; do
  [[ "$secret_value" =~ ^[0-9a-f]+$ ]] || {
    msg_error "Failed to generate a SeaFile Pro secret; refusing to install with a weak or empty secret."
    exit 1
  }
done
[[ "$INIT_SEAFILE_ADMIN_PASSWORD" =~ ^[0-9a-f]+$ ]] || {
  msg_error "Failed to generate the SeaFile Pro initial admin password; refusing to install."
  exit 1
}
INIT_SEAFILE_ADMIN_EMAIL="${var_seafile_pro_admin_email:-admin@${SEAFILE_SERVER_HOSTNAME}}"
if [[ "$INIT_SEAFILE_ADMIN_EMAIL" != *"@"* ]] ||
  [[ ! "$INIT_SEAFILE_ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.-]+$ ]]; then
  msg_error "Invalid SeaFile Pro initial admin email '${INIT_SEAFILE_ADMIN_EMAIL}': refusing to seed an unusable administrator."
  exit 1
fi
INIT_SS_ADMIN_USER="$INIT_SEAFILE_ADMIN_EMAIL"
SEASEARCH_TOKEN="$(printf '%s:%s' "$INIT_SS_ADMIN_USER" "$INIT_SS_ADMIN_PASSWORD" | base64 | tr -d '\n')"
[[ "$SEASEARCH_TOKEN" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || {
  msg_error "Failed to generate the SeaSearch token; refusing to install."
  exit 1
}
unset secret_value

msg_info "Installing SeaFile Pro ${SEAFILE_PRO_VERSION}"
install -d -m 0755 "$SEAFILE_DIR" "$SEAFILE_DATA_DIR" "$SEAFILE_MYSQL_DIR" "$SEASEARCH_DATA_DIR"

# Write the operator-supplied license (validated above) into the
# data volume before the stack starts. The container's entrypoint
# and services run as root (upstream's PE Dockerfile sets no USER),
# so a root-owned mode-600 file is readable by the server and by
# nothing else on this host. The temp file is created under umask
# 077 in the same directory and swapped atomically.
if [[ -n "$SEAFILE_PRO_LICENSE" ]]; then
  (
    umask 077
    printf '%s\n' "$SEAFILE_PRO_LICENSE" >"${SEAFILE_DATA_DIR}/seafile-license.txt.tmp" || {
      msg_error "Failed to write the SeaFile Pro license file; aborting before first start."
      rm -f "${SEAFILE_DATA_DIR}/seafile-license.txt.tmp"
      exit 1
    }
    chmod 600 "${SEAFILE_DATA_DIR}/seafile-license.txt.tmp"
    mv "${SEAFILE_DATA_DIR}/seafile-license.txt.tmp" "${SEAFILE_DATA_DIR}/seafile-license.txt"
  ) || exit 1
  LICENSE_INSTALLED=1
  unset SEAFILE_PRO_LICENSE
  msg_ok "Installed SeaFile Pro license from var_seafile_pro_license"
else
  unset SEAFILE_PRO_LICENSE
fi

# Version pins consumed by compose interpolation and bumped by the
# update path in ct/seafile-pro.sh (SEAFILE_PRO_VERSION/
# SEAFILE_PRO_DIGEST only; every other line is preserved verbatim
# there - the SeaSearch pin is deliberately not auto-updated, bump
# SEASEARCH_VERSION/SEASEARCH_DIGEST manually). The full .env is a
# secret-bearing file: created under umask 077 and kept mode 600.
# CSRF_TRUSTED_ORIGINS mirrors upstream's own env template and lets
# the first LAN/IP access pass Seahub's CSRF check; tighten it to your
# real origin(s) once a hostname is in use. SeaDoc and the optional
# notification/metadata servers stay disabled (ENABLE_SEADOC=false
# and no seadoc service - see the header notes).
(
  umask 077
  cat >"${SEAFILE_DIR}/.env" <<EOF2
SEAFILE_PRO_VERSION=${SEAFILE_PRO_VERSION}
SEAFILE_PRO_DIGEST=${SEAFILE_PRO_DIGEST}
MARIADB_VERSION=${MARIADB_VERSION}
MARIADB_DIGEST=${MARIADB_DIGEST}
REDIS_VERSION=${REDIS_VERSION}
REDIS_DIGEST=${REDIS_DIGEST}
SEASEARCH_VERSION=${SEASEARCH_VERSION}
SEASEARCH_DIGEST=${SEASEARCH_DIGEST}
SEAFILE_SERVER_HOSTNAME=${SEAFILE_SERVER_HOSTNAME}
SEAFILE_SERVER_PROTOCOL=http
TIME_ZONE=${SEAFILE_TIME_ZONE}
JWT_PRIVATE_KEY=${SEAFILE_JWT_PRIVATE_KEY}
SEAFILE_MYSQL_DB_HOST=db
SEAFILE_MYSQL_DB_PORT=3306
SEAFILE_MYSQL_DB_USER=seafile
SEAFILE_MYSQL_DB_PASSWORD=${SEAFILE_MYSQL_DB_PASSWORD}
SEAFILE_MYSQL_DB_CCNET_DB_NAME=ccnet_db
SEAFILE_MYSQL_DB_SEAFILE_DB_NAME=seafile_db
SEAFILE_MYSQL_DB_SEAHUB_DB_NAME=seahub_db
INIT_SEAFILE_MYSQL_ROOT_PASSWORD=${SEAFILE_MYSQL_ROOT_PASSWORD}
INIT_SEAFILE_ADMIN_EMAIL=${INIT_SEAFILE_ADMIN_EMAIL}
INIT_SEAFILE_ADMIN_PASSWORD=${INIT_SEAFILE_ADMIN_PASSWORD}
INIT_SS_ADMIN_USER=${INIT_SS_ADMIN_USER}
INIT_SS_ADMIN_PASSWORD=${INIT_SS_ADMIN_PASSWORD}
SEASEARCH_TOKEN=${SEASEARCH_TOKEN}
SEASEARCH_URL=http://seasearch:4080
SEARCH_ENGINE=seasearch
ENABLE_SEARCH=true
ENABLE_FULL_TEXT_SEARCH=true
CACHE_PROVIDER=redis
REDIS_HOST=redis
REDIS_PORT=6379
REDIS_PASSWORD=${REDIS_PASSWORD}
ENABLE_SEADOC=false
ENABLE_NOTIFICATION_SERVER=false
ENABLE_METADATA_MANAGEMENT=false
CSRF_TRUSTED_ORIGINS=["http://${SEAFILE_SERVER_HOSTNAME}"]
EOF2
)
chmod 600 "${SEAFILE_DIR}/.env"

# Operator record of the generated initial administrators (mode 600).
# The SeaFile container also writes conf/admin.txt from INIT_* on
# first boot and deletes it once the admin is created, so this file
# is the installer's own durable copy for handover. The SeaSearch
# admin (distinct generated password, see above) is recorded here
# too; its INIT_* values are scrubbed from .env after first start.
(
  umask 077
  cat >"${SEAFILE_DIR}/.admin-credentials" <<EOF2
SeaFile Pro initial administrators (generated by the installer)
Seafile admin email: ${INIT_SEAFILE_ADMIN_EMAIL}
Seafile admin password: ${INIT_SEAFILE_ADMIN_PASSWORD}
SeaSearch admin user: ${INIT_SS_ADMIN_USER}
SeaSearch admin password: ${INIT_SS_ADMIN_PASSWORD}
Server hostname: ${SEAFILE_SERVER_HOSTNAME}
EOF2
)
chmod 600 "${SEAFILE_DIR}/.admin-credentials"

# Compose stack mirroring upstream's PE seafile-server.yml +
# seasearch.yml (services db/seafile/redis/seasearch, network
# seafile-net, MariaDB/SeaFile healthchecks and depends_on) with the
# Seafile container's port 80 published directly instead of behind
# Caddy labels. Volumes are the upstream host paths /opt/seafile-data
# (server data at /shared), /opt/seafile-mysql/db (database at
# /var/lib/mysql) and /opt/seasearch-data (index at
# /opt/seasearch/data). Environment passing mirrors upstream's PE
# template values and defaults, minus the caddy labels, the S3
# storage block (local disk storage is used; see upstream's S3 docs
# to switch) and the SeaDoc/notification/metadata wiring.
cat >"${SEAFILE_DIR}/docker-compose.yml" <<'EOF'
services:
  db:
    image: mariadb:${MARIADB_VERSION}@${MARIADB_DIGEST}
    container_name: seafile-mysql
    restart: unless-stopped
    environment:
      - MYSQL_ROOT_PASSWORD=${INIT_SEAFILE_MYSQL_ROOT_PASSWORD:-}
      - MYSQL_LOG_CONSOLE=true
      - MARIADB_AUTO_UPGRADE=1
    volumes:
      - /opt/seafile-mysql/db:/var/lib/mysql
    networks:
      - seafile-net
    healthcheck:
      test:
        [
          "CMD",
          "/usr/local/bin/healthcheck.sh",
          "--connect",
          "--mariadbupgrade",
          "--innodb_initialized",
        ]
      interval: 20s
      start_period: 30s
      timeout: 5s
      retries: 10

  redis:
    image: redis:${REDIS_VERSION}@${REDIS_DIGEST}
    container_name: seafile-redis
    restart: unless-stopped
    command:
      - /bin/sh
      - -c
      - exec redis-server --requirepass "$$REDIS_PASSWORD" --save "" --appendonly no
    environment:
      - REDIS_PASSWORD=${REDIS_PASSWORD:-}
    networks:
      - seafile-net

  seasearch:
    image: seafileltd/seasearch:${SEASEARCH_VERSION}@${SEASEARCH_DIGEST}
    container_name: seafile-seasearch
    restart: unless-stopped
    volumes:
      - /opt/seasearch-data:/opt/seasearch/data
    environment:
      - SS_FIRST_ADMIN_USER=${INIT_SS_ADMIN_USER:-}
      - SS_FIRST_ADMIN_PASSWORD=${INIT_SS_ADMIN_PASSWORD:-}
      - SS_MAX_OBJ_CACHE_SIZE=${SS_MAX_OBJ_CACHE_SIZE:-10GB}
      - SS_STORAGE_TYPE=disk
      - SS_LOG_TO_STDOUT=${SS_LOG_TO_STDOUT:-false}
      - SS_LOG_DIR=/opt/seasearch/data/log
      - SS_LOG_LEVEL=${SS_LOG_LEVEL:-info}
    networks:
      - seafile-net

  seafile:
    image: seafileltd/seafile-pro-mc:${SEAFILE_PRO_VERSION}@${SEAFILE_PRO_DIGEST}
    container_name: seafile
    restart: unless-stopped
    ports:
      - "80:80"
    volumes:
      - /opt/seafile-data:/shared
    environment:
      - SEAFILE_MYSQL_DB_HOST=${SEAFILE_MYSQL_DB_HOST:-db}
      - SEAFILE_MYSQL_DB_PORT=${SEAFILE_MYSQL_DB_PORT:-3306}
      - SEAFILE_MYSQL_DB_USER=${SEAFILE_MYSQL_DB_USER:-seafile}
      - SEAFILE_MYSQL_DB_PASSWORD=${SEAFILE_MYSQL_DB_PASSWORD:?Variable is not set or empty}
      - INIT_SEAFILE_MYSQL_ROOT_PASSWORD=${INIT_SEAFILE_MYSQL_ROOT_PASSWORD:-}
      - SEAFILE_MYSQL_DB_CCNET_DB_NAME=${SEAFILE_MYSQL_DB_CCNET_DB_NAME:-ccnet_db}
      - SEAFILE_MYSQL_DB_SEAFILE_DB_NAME=${SEAFILE_MYSQL_DB_SEAFILE_DB_NAME:-seafile_db}
      - SEAFILE_MYSQL_DB_SEAHUB_DB_NAME=${SEAFILE_MYSQL_DB_SEAHUB_DB_NAME:-seahub_db}
      - TIME_ZONE=${TIME_ZONE:-Etc/UTC}
      - INIT_SEAFILE_ADMIN_EMAIL=${INIT_SEAFILE_ADMIN_EMAIL:-me@example.com}
      - INIT_SEAFILE_ADMIN_PASSWORD=${INIT_SEAFILE_ADMIN_PASSWORD:-asecret}
      - SEAFILE_SERVER_HOSTNAME=${SEAFILE_SERVER_HOSTNAME:?Variable is not set or empty}
      - SEAFILE_SERVER_PROTOCOL=${SEAFILE_SERVER_PROTOCOL:-http}
      - SITE_ROOT=${SITE_ROOT:-/}
      - JWT_PRIVATE_KEY=${JWT_PRIVATE_KEY:?Variable is not set or empty}
      - ENABLE_GO_FILESERVER=true
      - ENABLE_SEAFDAV=false
      - SEAFDAV_WORKERS=5
      - ENABLE_SEADOC=false
      - CACHE_PROVIDER=${CACHE_PROVIDER:-redis}
      - REDIS_HOST=${REDIS_HOST:-redis}
      - REDIS_PORT=${REDIS_PORT:-6379}
      - REDIS_PASSWORD=${REDIS_PASSWORD:-}
      - ENABLE_NOTIFICATION_SERVER=false
      - ENABLE_METADATA_MANAGEMENT=false
      - CSRF_TRUSTED_ORIGINS=${CSRF_TRUSTED_ORIGINS}
      - ENABLE_SEARCH=${ENABLE_SEARCH:-true}
      - SEARCH_ENGINE=${SEARCH_ENGINE:-seasearch}
      - ENABLE_FULL_TEXT_SEARCH=${ENABLE_FULL_TEXT_SEARCH:-true}
      - SEASEARCH_URL=${SEASEARCH_URL:-http://seasearch:4080}
      - SEASEARCH_TOKEN=${SEASEARCH_TOKEN:-}
    healthcheck:
      test: ["CMD-SHELL", "curl -f http://localhost:80 || exit 1"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 10s
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_started
    networks:
      - seafile-net

networks:
  seafile-net:
    name: seafile-net
EOF
chmod 0644 "${SEAFILE_DIR}/docker-compose.yml"
msg_ok "Installed SeaFile Pro ${SEAFILE_PRO_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/seafile.service <<'EOF'
[Unit]
Description=SeaFile Pro file sync and share (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/seafile
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling SeaFile Pro Docker Images"
cd "$SEAFILE_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled SeaFile Pro Docker Images"

msg_info "Starting SeaFile Pro Service"
$STD systemctl enable --now seafile
msg_ok "Started SeaFile Pro Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. MariaDB first
# boot initialises the data directory and the SeaFile Pro container
# then creates the ccnet/seafile/seahub databases and the initial
# admin, so readiness is polled with a long bounded deadline: any
# HTTP response on port 80 (even a redirect or error page while
# Seahub starts) means the embedded nginx is serving; silence past
# the deadline fails the install loudly instead of claiming success.
msg_info "Waiting for SeaFile Pro HTTP server"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$READY_URL" 2>/dev/null || true)"
  if [[ "$http_code" != "000" && -n "$http_code" ]]; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "SeaFile Pro did not become ready on port 80 (check: journalctl -u seafile -n 50, docker logs seafile, docker logs seafile-mysql)"
  exit 1
fi
msg_ok "SeaFile Pro is ready"

# First boot has consumed the INIT_* values (MariaDB root password is
# only used to create the seafile databases/user; the initial admins
# are created from INIT_SEAFILE_ADMIN_* / INIT_SS_ADMIN_*). Scrub
# them from .env so the bootstrap-only secrets do not sit in a second
# long-lived copy, then stop the service so the scrubbed .env is what
# the next start reads. SEASEARCH_TOKEN deliberately stays: the
# Seafile container presents it to SeaSearch on every start (it
# encodes only the SeaSearch admin password, whose plain value is
# scrubbed here and survives in .admin-credentials). The license
# file lives in the data volume, outside .env, and is untouched.
# Rebuild through a temp file in the same directory and swap
# atomically; the temp file is created under umask 077 (mode 600) and
# removed on any failure path below.
msg_info "Scrubbing bootstrap-only secrets from .env"
$STD systemctl stop seafile
(
  umask 077
  grep -v -E '^(INIT_SEAFILE_MYSQL_ROOT_PASSWORD|INIT_SEAFILE_ADMIN_EMAIL|INIT_SEAFILE_ADMIN_PASSWORD|INIT_SS_ADMIN_USER|INIT_SS_ADMIN_PASSWORD)=' "${SEAFILE_DIR}/.env" >"${SEAFILE_DIR}/.env.scrubbed" || {
    msg_error "Failed to scrub the bootstrap secrets from ${SEAFILE_DIR}/.env; aborting with the service stopped (recover the .env manually, then start seafile)."
    rm -f "${SEAFILE_DIR}/.env.scrubbed"
    exit 1
  }
  chmod 600 "${SEAFILE_DIR}/.env.scrubbed"
  mv "${SEAFILE_DIR}/.env.scrubbed" "${SEAFILE_DIR}/.env"
) || exit 1
msg_ok "Scrubbed bootstrap-only secrets from .env"

msg_info "Restarting SeaFile Pro Service"
$STD systemctl start seafile
msg_ok "Restarted SeaFile Pro Service"

# Re-prove readiness after the scrub+restart before claiming success:
# the same any-HTTP-response probe with the same bounded deadline.
msg_info "Waiting for SeaFile Pro HTTP server after restart"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$READY_URL" 2>/dev/null || true)"
  if [[ "$http_code" != "000" && -n "$http_code" ]]; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "SeaFile Pro did not become ready on port 80 after the secret scrub (check: journalctl -u seafile -n 50, docker logs seafile)"
  exit 1
fi
msg_ok "SeaFile Pro is ready after restart"
echo -e "${INFO}${YW} Initial administrator: ${INIT_SEAFILE_ADMIN_EMAIL} (generated password in ${SEAFILE_DIR}/.admin-credentials, mode 600).${CL}"
if [[ "$LICENSE_INSTALLED" == "1" ]]; then
  echo -e "${INFO}${YW} SeaFile Pro license installed at ${SEAFILE_DATA_DIR}/seafile-license.txt (mode 600).${CL}"
else
  echo -e "${INFO}${YW} No SeaFile Pro license supplied: running in trial mode limited to 3 users. To activate a paid license, supply var_seafile_pro_license at install time or place seafile-license.txt in ${SEAFILE_DATA_DIR} and restart the seafile service.${CL}"
fi

motd_ssh
customize
cleanup_lxc
