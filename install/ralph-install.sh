#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/allegro/ralph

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

# Ralph (allegro/ralph; asset management / DCIM / CMDB system for data
# centres and back offices, Apache-2.0) is documented by upstream for
# production self-hosting only as the five-service Docker Compose
# stack in docker/docker-compose.yml (re-verified 2026-12-15 against
# tag 20261203.1 on branch ng): the Django application under Gunicorn
# (web, internal port 8000), an nginx static/proxy front end (nginx,
# the only published port, 80:80, serving /static and /media and
# proxying everything else to web:8000), MySQL 8.4 (db, internal
# only), Redis (redis, internal only; upstream pins the ancient
# redis:3.0 - see the pin note below), and a separate PDF worker
# (inkpy: a supervisord running an rqworker consuming the
# ralph_ext_pdf queue plus headless LibreOffice on internal port
# 2002 for ODT-to-PDF conversion). This installer deploys that same
# stack with Docker Compose inside the LXC. The compose file embedded
# below is upstream tag 20261203.1's docker/docker-compose.yml with
# only these adaptations:
#   1. every image is pinned by tag AND digest (upstream leaves
#      allegro/ralph:latest, allegro/ralph-static-nginx:latest,
#      mysql:8.4 and redis:3.0 floating, and builds inkpy locally
#      from docker/Dockerfile-inkpy); the versioned images take their
#      tag/digest from .env so the updater can bump and roll back the
#      pin without editing the compose file. inkpy is deployed from
#      upstream's own published image (allegro/inkpy:20261203.1,
#      Cmd ["supervisord", "-n"] with the same supervisor.conf the
#      Dockerfile copies in - verified against the image config)
#      instead of a local build, which would need to fetch the
#      unpinned uv installer at build time;
#   2. ONLY the nginx port is published (RALPH_HTTP_PUBLISH, default
#      80 <host>:80; set it to 127.0.0.1:80 in .env to keep Ralph
#      loopback-only behind a same-host proxy). Upstream publishes
#      web on an ephemeral host port ("8000") and redis on an
#      ephemeral host port ("6379") besides nginx 80:80; both are
#      dropped here, because web is only ever reached through nginx
#      and MySQL/Redis must never be LAN-facing (a host ports mapping
#      also bypasses host firewalls via Docker iptables rules).
#      MySQL publishes no host port, exactly as upstream;
#   3. every secret upstream leaves at a well-known example value in
#      its compose file (DATABASE_PASSWORD, MYSQL_ROOT_PASSWORD,
#      MYSQL_PASSWORD, REDIS_PASSWORD - all literally "ralph_ng" or
#      "" upstream) is generated per install (openssl rand -hex)
#      into /opt/ralph/.env (mode 0600, never committed, never
#      printed) instead of being left at the upstream example.
#      SECRET_KEY (Django signing key; upstream settings default it
#      to the literal CHANGE_ME) is generated the same way;
#   4. the superuser password is generated too
#      (RALPH_DEFAULT_SUPERUSER_PASSWORD in .env). Upstream's init
#      step (docker/provision/createsuperuser.py, verified at tag
#      20261203.1) reads RALPH_DEFAULT_SUPERUSER_NAME/_PASSWORD/_EMAIL
#      from the environment non-interactively, so the documented
#      'docker compose run --rm web init' can be run unattended here.
#      Its built-in fallback password is the well-known string
#      "ralph", so keeping the generated value in .env matters: the
#      upstream entrypoint exports plain environment variables into
#      Django settings, and the generated password is hex (safe for
#      the entrypoint's sed-based conf rewriting - see the .env note
#      in ralph-update);
#   5. Redis password auth: upstream's compose sets an empty
#      REDIS_PASSWORD and runs plain redis:3.0 with no auth. This
#      installer generates a password and requires it
#      (redis-server --requirepass), passing the same value to web
#      and inkpy. That is a deliberate, documented deviation: Redis
#      publishes no host port here, so the risk is only lateral
#      inside the Compose network, and an authenticated internal
#      Redis removes a credential-free hop if a future port mapping
#      is ever added. If you remove --requirepass, also empty
#      REDIS_PASSWORD in .env.
# Health-gated ordering is added where upstream relies on 'links'
# plus the init script's wait-for-it: db and redis carry healthchecks
# and nginx/web/inkpy depend on them being healthy, so a cold
# 'compose up -d' cannot race MySQL first-boot initialisation.
# There is no trimmed variant: without MySQL and Redis the Django
# settings cannot even build their database/queue connections, and
# without inkpy none of the PDF reports are generated. Docker runs
# inside this unprivileged LXC (nesting/keyctl are enabled by
# ct/ralph.sh); no host Docker socket is passed through.
#
# Pinned redis note (honest deviation): this installer keeps
# upstream's redis:3.0.7 (digest-pinned) rather than silently moving
# to a modern Redis. Ralph's pinned Python client stack
# (redis-py via requirements/prod.txt at this tag) talks RESP2, which
# every Redis still speaks, so 3.0.7 is expected to keep working - but
# 3.0.x is unmaintained upstream and carries known CVEs. Treat
# redis:3.0.7 as a compatibility pin, not a recommendation: bump it
# in docker-compose.yml manually after validating async transitions
# and PDF generation, exactly as the static mysql pin below.
RALPH_DIR="/opt/ralph"

# Pinned to Ralph 20261203.1 (the newest upstream release tag at the
# time of writing; the Docker Hub "latest" tags carried the same
# digests when re-verified 2026-12-15 via the registry manifest API,
# and allegro/inkpy:20261203.1 is the CI-built form of
# docker/Dockerfile-inkpy at this tag). All Ralph images are
# linux/amd64 only upstream, so the compose file keeps upstream's
# platform: linux/amd64 pin. Re-verify every digest before bumping:
#   allegro/ralph:20261203.1,
#   allegro/ralph-static-nginx:20261203.1,
#   allegro/inkpy:20261203.1 (Docker Hub);
#   mysql:8.4.10, redis:3.0.7 (Docker Hub, kept static by the updater).
RALPH_VERSION="20261203.1"
WEB_PINNED_DIGEST="sha256:51eeefcc543bd3890a2fda3bae94b903cf8280f7d1d58ee5ee00a56b2e297d8d"
NGINX_PINNED_DIGEST="sha256:0de375536f3308f036870380b1e3d7b039a4cedbf5a49a4acc5c8a1eb36ecd28"
INKPY_PINNED_DIGEST="sha256:91355216b6a29c8079dc6ddbd6018abe175963039580fabc13f25a683899a767"
MYSQL_PINNED_DIGEST="sha256:8dbcf531a03aade657e181b9cf2f1d1803ce621a1d55610cb44cb531ab7d7db6"
REDIS_PINNED_DIGEST="sha256:730b765df9fe96af414da64a2b67f3a5f70b8fd13a31e5096fee4807ed802e20"

# Bounded probe: the web UI root behind nginx must answer HTTP 2xx or
# 3xx before success is claimed. Ralph has no dedicated anonymous
# health endpoint, and the login page redirects, so any 2xx/3xx on /
# proves nginx -> web -> Django is serving; connection failures and
# 5xx are retried until the deadline. First boot runs MySQL
# initialisation, the 'web init' migrations and a cold Gunicorn start
# inside this window.
ralph_wait_for_http() {
  local deadline=$((SECONDS + 900))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 10 http://127.0.0.1:80/ 2>/dev/null || true)"
    case "${code}" in
    2* | 3*) return 0 ;;
    *) ;;
    esac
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

# --- Ralph public URL ----------------------------------------------------------
# The recorded public origin is informational (upstream settings take
# ALLOWED_HOSTS=* and nginx proxies by Host header, so no setting
# here gates the UI). Set var_ralph_url=https://ralph.example.com (or
# http://...) before creating the container when a TLS reverse proxy
# will serve Ralph under that origin; its DNS must point at this
# container (or at the proxy in front of it). Without the variable
# the container's first IPv4 address is used as http://<ip>:80.
RALPH_PUBLIC_URL="${var_ralph_url:-}"
if [[ -z "${RALPH_PUBLIC_URL}" ]]; then
  ralph_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "${ralph_ip}" ]]; then
    msg_error "Could not determine this container's IP address; set var_ralph_url to the public origin and re-create."
    exit 1
  fi
  RALPH_PUBLIC_URL="http://${ralph_ip}:80"
  msg_warn "var_ralph_url is unset and the container IP ${ralph_ip} is used: Ralph serves plain HTTP on port 80 - put a TLS reverse proxy in front for untrusted networks, and set var_ralph_url to the public origin on re-create (or edit RALPH_PUBLIC_URL in ${RALPH_DIR}/.env; it is informational only)"
else
  RALPH_PUBLIC_URL="${RALPH_PUBLIC_URL%/}"
  if [[ ! "${RALPH_PUBLIC_URL}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
    msg_error "Invalid var_ralph_url: ${RALPH_PUBLIC_URL} (expected a bare origin such as https://ralph.example.com, no path, query or credentials)"
    exit 1
  fi
  ralph_url_hostport="${RALPH_PUBLIC_URL#*://}"
  ralph_url_host="${ralph_url_hostport%%:*}"
  if [[ "${ralph_url_hostport}" == *:* ]]; then
    ralph_url_port="${ralph_url_hostport##*:}"
    if ((10#${ralph_url_port} < 1 || 10#${ralph_url_port} > 65535)); then
      msg_error "Invalid var_ralph_url port: ${ralph_url_port} (expected 1-65535)"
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
  ralph_url_host_ok=0
  if is_valid_ipv4 "${ralph_url_host}"; then
    ralph_url_host_ok=1
  elif [[ ! "${ralph_url_host}" =~ ^[0-9.]+$ &&
    "${ralph_url_host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    ralph_url_host_ok=1
  fi
  if [[ "${ralph_url_host_ok}" != "1" ]]; then
    msg_error "Invalid var_ralph_url host: ${ralph_url_host} (expected a DNS hostname or IPv4 address)"
    exit 1
  fi
  if [[ "${RALPH_PUBLIC_URL}" == http://* ]]; then
    msg_warn "var_ralph_url uses plain HTTP: Ralph itself has no TLS listener, so terminate TLS in a reverse proxy in front of port 80 before exposing it to untrusted networks"
  fi
fi

# --- Ralph version input -------------------------------------------------------
# var_ralph_version is exported by ct/ralph.sh so it reaches this
# script through lxc-attach. The initial install always installs the
# pinned release above (its digests are recorded here and verified);
# a non-empty var_ralph_version is honoured later by /usr/bin/update
# (ralph-update resolves that release and its digests live), never
# silently ignored. A malformed value fails the install here instead
# of failing obscurely at update time. Ralph releases are
# date-stamped tags (YYYYMMDD.N, sometimes YYYYMMDD.N.patchN), not
# semver, so the accepted shape is a date stamp with an optional
# suffix.
if [[ -n "${var_ralph_version:-}" && "${var_ralph_version}" != "latest" ]]; then
  if [[ ! "${var_ralph_version}" =~ ^[0-9]{8}\.[0-9]+(\.[0-9]+)?$ ]]; then
    msg_error "Invalid var_ralph_version: ${var_ralph_version} (expected empty, 'latest' or a date-stamped release such as 20261203.1)"
    exit 1
  fi
  msg_warn "var_ralph_version=${var_ralph_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Ralph ${RALPH_VERSION}, then run update to move to ${var_ralph_version}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Ralph ${RALPH_VERSION}"
install -d -m 0755 "${RALPH_DIR}" "${RALPH_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: DATABASE_PASSWORD/MYSQL_PASSWORD guard the Ralph
# database account, MYSQL_ROOT_PASSWORD guards MySQL root,
# REDIS_PASSWORD authenticates web/inkpy against Redis, SECRET_KEY
# signs Django sessions/tokens (upstream defaults it to the literal
# CHANGE_ME when unset), and RALPH_DEFAULT_SUPERUSER_PASSWORD is the
# initial superuser password. Generate a fresh high-entropy value
# per secret (openssl rand -hex; never committed, never reused).
# Hex values are also safe for the upstream entrypoint, which
# rewrites its conf files with sed using these values verbatim.
# Changing MYSQL_ROOT_PASSWORD/DATABASE_PASSWORD after the MySQL
# volume was created does not change the live passwords (MySQL
# applies them only on first init), so an existing .env is preserved
# verbatim on reinstall and only chmodded. The file is written under
# a restrictive umask so it is never briefly world-readable. The
# superuser password stays in this file on purpose: createsuperuser.py
# only creates the account when it does not exist, and removing the
# line would make a later 'web init' silently fall back to the
# well-known upstream default password - change the password in the
# UI instead and keep (or deliberately rotate) this line.
if [[ ! -e "${RALPH_DIR}/.env" ]]; then
  database_password="$(openssl rand -hex 24)"
  mysql_root_password="$(openssl rand -hex 24)"
  redis_password="$(openssl rand -hex 24)"
  secret_key="$(openssl rand -hex 32)"
  superuser_password="$(openssl rand -hex 16)"
  for _secret in "${database_password}" "${mysql_root_password}" \
    "${redis_password}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{48}$ ]] || {
      msg_error "Failed to generate a Ralph secret"
      exit 1
    }
  done
  [[ "${secret_key}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the Ralph SECRET_KEY"
    exit 1
  }
  [[ "${superuser_password}" =~ ^[0-9a-f]{32}$ ]] || {
    msg_error "Failed to generate the Ralph superuser password"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${RALPH_DIR}/.env"
# Ralph runtime configuration (upstream docker/docker-compose.yml .env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe - losing it loses the database, Redis and
# superuser credentials with it (the upstream superuser fallback
# password is a well-known string, so never delete the superuser line).
RALPH_VERSION=${RALPH_VERSION}
WEB_DIGEST=${WEB_PINNED_DIGEST}
NGINX_DIGEST=${NGINX_PINNED_DIGEST}
INKPY_DIGEST=${INKPY_PINNED_DIGEST}
RALPH_HTTP_PUBLISH=80
RALPH_PUBLIC_URL=${RALPH_PUBLIC_URL}

# Secrets pertaining to the system (generated; do not commit)
DATABASE_NAME=ralph_ng
DATABASE_USER=ralph_ng
DATABASE_PASSWORD=${database_password}
MYSQL_ROOT_PASSWORD=${mysql_root_password}
REDIS_PASSWORD=${redis_password}
SECRET_KEY=${secret_key}
RALPH_DEFAULT_SUPERUSER_NAME=ralph
RALPH_DEFAULT_SUPERUSER_PASSWORD=${superuser_password}
RALPH_DEFAULT_SUPERUSER_EMAIL=
EOF
  )
  chmod 0600 "${RALPH_DIR}/.env"
fi
chmod 0600 "${RALPH_DIR}/.env"
msg_ok "Created Ralph Config"

# The full upstream 20261203.1 stack (see the header comment for the
# documented adaptations). State lives in the named volumes
# ralph_dbdata, ralph_media and ralph_static exactly as upstream
# defines them; they are created by Compose on first start and are
# never removed by this installer or the updater. Note: nginx shares
# ralph_static with web upstream only through the image-baked static
# files (the nginx image carries its own /opt/static copy); the
# volume mount below is kept exactly as upstream defines it
# (ralph_media only) so static serving matches upstream behaviour.
cat >"${RALPH_DIR}/docker-compose.yml" <<'EOF'
# Ralph stack (upstream docker/docker-compose.yml at tag 20261203.1,
# with every image digest-pinned - see install script header).
services:
  web:
    platform: linux/amd64
    env_file:
      - path: .env
        required: false
    image: allegro/ralph:${RALPH_VERSION}@${WEB_DIGEST}
    restart: always
    # Not published to the host: nginx is the only entry point and
    # proxies / to web:8000 (upstream publishes an ephemeral host
    # port for web - dropped here so Gunicorn is never LAN-facing).
    expose:
      - "8000"
    volumes:
      - ralph_media:/var/local/ralph/media
      - ralph_static:/usr/share/ralph/static
    environment:
      DATABASE_NAME: ${DATABASE_NAME:-ralph_ng}
      DATABASE_USER: ${DATABASE_USER:-ralph_ng}
      DATABASE_PASSWORD: '${DATABASE_PASSWORD:?is required. Set it in .env to the output of: openssl rand -hex 24}'
      DATABASE_HOST: db
      DATABASE_PORT: 3306
      REDIS_HOST: redis
      REDIS_PASSWORD: ${REDIS_PASSWORD:-}
      REDIS_PORT: 6379
      REDIS_DB: 0
      SECRET_KEY: '${SECRET_KEY:?is required. Set it in .env to the output of: openssl rand -hex 32}'
      RALPH_DEFAULT_SUPERUSER_NAME: ${RALPH_DEFAULT_SUPERUSER_NAME:-ralph}
      RALPH_DEFAULT_SUPERUSER_PASSWORD: ${RALPH_DEFAULT_SUPERUSER_PASSWORD:-}
      RALPH_DEFAULT_SUPERUSER_EMAIL: ${RALPH_DEFAULT_SUPERUSER_EMAIL:-}
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy

  nginx:
    platform: linux/amd64
    env_file:
      - path: .env
        required: false
    image: allegro/ralph-static-nginx:${RALPH_VERSION}@${NGINX_DIGEST}
    restart: always
    # The only published port. Set RALPH_HTTP_PUBLISH=127.0.0.1:80 in
    # .env to expose Ralph only to a proxy on this host.
    ports:
      - '${RALPH_HTTP_PUBLISH:-80}:80'
    volumes:
      - ralph_media:/opt/media
    depends_on:
      web:
        condition: service_started

  db:
    platform: linux/amd64
    env_file:
      - path: .env
        required: false
    image: mysql:8.4.10@sha256:8dbcf531a03aade657e181b9cf2f1d1803ce621a1d55610cb44cb531ab7d7db6
    restart: always
    # Not published to the host: web reaches it over the Compose
    # network as db:3306. A host ports mapping would put the
    # database on the network and bypass host firewalls. For host
    # access use: docker compose -p ralph --project-directory
    # /opt/ralph exec db mysql -uralph_ng -p
    environment:
      MYSQL_DATABASE: ${DATABASE_NAME:-ralph_ng}
      MYSQL_ROOT_PASSWORD: '${MYSQL_ROOT_PASSWORD:?is required. Set it in .env to the output of: openssl rand -hex 24}'
      MYSQL_USER: ${DATABASE_USER:-ralph_ng}
      MYSQL_PASSWORD: '${DATABASE_PASSWORD:?is required. Set it in .env to the output of: openssl rand -hex 24}'
    volumes:
      - ralph_dbdata:/var/lib/mysql
    command: mysqld --character-set-server=utf8mb4 --collation-server=utf8mb4_unicode_ci
    healthcheck:
      test: ['CMD-SHELL', 'mysqladmin ping -h 127.0.0.1 -uroot -p"$${MYSQL_ROOT_PASSWORD}" --silent']
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 30s

  redis:
    platform: linux/amd64
    env_file:
      - path: .env
        required: false
    # Compatibility pin: upstream ships redis:3.0 (see header note).
    image: redis:3.0.7@sha256:730b765df9fe96af414da64a2b67f3a5f70b8fd13a31e5096fee4807ed802e20
    restart: always
    # Not published to the host (upstream publishes an ephemeral
    # port - dropped here). Authenticated: web and inkpy pass the
    # same generated password; remove --requirepass together with
    # REDIS_PASSWORD in .env to run without auth as upstream does.
    command: ['redis-server', '--requirepass', '${REDIS_PASSWORD:-}', '--appendonly', 'yes']
    volumes:
      - ralph_redisdata:/data
    healthcheck:
      # redis-cli -a prints a warning to stderr; requirepass itself
      # is taken from the container environment, never hardcoded.
      test: ['CMD-SHELL', 'redis-cli -a "$${REDIS_PASSWORD:-}" ping | grep -q PONG']
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 10s

  inkpy:
    platform: linux/amd64
    env_file:
      - path: .env
        required: false
    # Upstream's own published CI image for docker/Dockerfile-inkpy
    # (Cmd ["supervisord", "-n"]: the rqworker for ralph_ext_pdf plus
    # headless LibreOffice on internal port 2002).
    image: allegro/inkpy:${RALPH_VERSION}@${INKPY_DIGEST}
    restart: always
    environment:
      REDIS_HOST: redis
      REDIS_PASSWORD: ${REDIS_PASSWORD:-}
      REDIS_PORT: 6379
      REDIS_DB: 0
    depends_on:
      redis:
        condition: service_healthy

volumes:
  ralph_dbdata:
  ralph_media:
  ralph_static:
  ralph_redisdata:
EOF
chmod 0644 "${RALPH_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constants above and by ralph-update).
for _digest in "${WEB_PINNED_DIGEST}" "${NGINX_PINNED_DIGEST}" \
  "${INKPY_PINNED_DIGEST}" "${MYSQL_PINNED_DIGEST}" "${REDIS_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
unpinned_images="$(grep -E '^[[:space:]]+image:' "${RALPH_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Ralph ${RALPH_VERSION} configuration"

msg_info "Creating Ralph Updater"
# ralph-update is the one path install and /usr/bin/update share:
# it resolves the target Ralph release (date-stamped tags only) and
# every versioned image digest (Docker Hub for allegro/ralph,
# allegro/ralph-static-nginx, allegro/inkpy), pulls the new images
# BEFORE touching the running stack, stops the stack, snapshots
# .env/docker-compose.yml, moves only the version/digest pins in
# .env, runs the upstream 'web upgrade' step (docker compose run
# --rm web upgrade: waits for the database, applies migrations,
# rebuilds the menu) against the new image, and restarts the stack,
# verifying that the web UI root answers HTTP 2xx/3xx afterwards. On
# failure after the pin moved, the previous pin is restored and the
# stack is brought back best-effort. The named volumes are never
# copied, removed or auto-restored: 'web upgrade' migrates the
# database before the new release serves, so a migrated database
# cannot be assumed readable by the older release - the config
# snapshot is not a data rollback (see the updater).
# The static infrastructure pins (mysql:8.4.10, redis:3.0.7) are
# deliberately not moved here; bump them in docker-compose.yml
# manually after review.
cat <<'SUPDATE' >/usr/local/bin/ralph-update
#!/usr/bin/env bash
# Usage: ralph-update [latest | YYYYMMDD.N[.patchN]]
set -euo pipefail

RALPH_DIR="/opt/ralph"
COMPOSE_FILE="${RALPH_DIR}/docker-compose.yml"
ENV_FILE="${RALPH_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/ralph-update.lock"
if ! flock -n 9; then
  echo "ERROR: another ralph-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Ralph installation found at ${RALPH_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p ralph --project-directory "${RALPH_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line=""
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated date-stamped version tag or sha256 digest), so
# the sed below cannot break out of the value.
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
# pull token -> manifest HEAD). Fails closed: any unparseable/missing
# digest aborts.
resolve_dockerhub_digest() {
  local repo="$1" tag="$2" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.oci.image.manifest.v1+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# Bounded probe: the web UI root behind nginx must answer HTTP 2xx or
# 3xx (Ralph has no anonymous health endpoint and the login page
# redirects, so any 2xx/3xx on / proves nginx -> web -> Django is
# serving; 5xx and connection failures are retried).
wait_for_http() {
  local deadline=$((SECONDS + 900))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 10 http://127.0.0.1:80/ 2>/dev/null || true)"
    case "${code}" in
    2* | 3*) return 0 ;;
    esac
    sleep 5
  done
  return 1
}

previous_version="$(env_get RALPH_VERSION)"
previous_web_digest="$(env_get WEB_DIGEST)"
previous_nginx_digest="$(env_get NGINX_DIGEST)"
previous_inkpy_digest="$(env_get INKPY_DIGEST)"
[[ "${previous_version}" =~ ^[0-9]{8}\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "ERROR: cannot read the installed Ralph version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
for _digest in "${previous_web_digest}" "${previous_nginx_digest}" \
  "${previous_inkpy_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
done

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://hub.docker.com/v2/repositories/allegro/ralph/tags/latest |
    jq -r '.name // empty')" || version=""
fi
# Ralph releases are date-stamped tags (YYYYMMDD.N[.patchN]), never
# semver and never the docker publishing "latest" alias: refuse
# anything else loudly instead of pinning a moving tag.
[[ "${version}" =~ ^[0-9]{8}\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "ERROR: could not resolve a Ralph release version from '${requested}' (got '${version}'); refusing to update" >&2
  exit 1
}
if [[ "${version}" == "latest" ]]; then
  echo "ERROR: refusing to pin the floating 'latest' tag" >&2
  exit 1
fi

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet ralph 2>/dev/null; then
    if ! wait_for_http; then
      echo "Ralph ${version} is installed but the web UI is not answering; restarting once"
      systemctl restart ralph || {
        echo "ERROR: restarting the ralph service failed; see journalctl -u ralph" >&2
        exit 1
      }
      wait_for_http || {
        echo "ERROR: Ralph ${version} did not become ready after restart; see journalctl -u ralph" >&2
        exit 1
      }
    fi
    echo "Ralph ${version} is already installed and ready"
  else
    echo "Ralph ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate the database in place during
# 'web upgrade', after which the older release cannot be assumed to
# read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Ralph ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new digest BEFORE touching the running stack;
# anything unparseable fails closed and leaves the installed release
# serving. All three versioned images are published per release;
# a missing inkpy/web/nginx tag aborts loudly instead of falling
# back to a floating tag.
new_web_digest="$(resolve_dockerhub_digest allegro/ralph "${version}")" || new_web_digest=""
new_nginx_digest="$(resolve_dockerhub_digest allegro/ralph-static-nginx "${version}")" || new_nginx_digest=""
new_inkpy_digest="$(resolve_dockerhub_digest allegro/inkpy "${version}")" || new_inkpy_digest=""
for _digest in "${new_web_digest}" "${new_nginx_digest}" \
  "${new_inkpy_digest}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Ralph ${version}; leaving ${previous_version} unchanged" >&2
    exit 1
  }
done

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Ralph ${previous_version} -> ${version}"
for _image in \
  "allegro/ralph:${version}@${new_web_digest}" \
  "allegro/ralph-static-nginx:${version}@${new_nginx_digest}" \
  "allegro/inkpy:${version}@${new_inkpy_digest}"; do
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
  echo "ERROR: ${why}; rolling the Ralph pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old images.
  env_set RALPH_VERSION "${previous_version}" || true
  env_set WEB_DIGEST "${previous_web_digest}" || true
  env_set NGINX_DIGEST "${previous_nginx_digest}" || true
  env_set INKPY_DIGEST "${previous_inkpy_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart ralph >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The ralph_dbdata, ralph_media, ralph_static and ralph_redisdata volumes were preserved and never removed. If ${version} migrated the database during web upgrade before failing, the restored ${previous_version} pin cannot be assumed to read it: restore the volumes from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digests validated and the images pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# stack, then copy the config files (.env, compose file). Honest
# scope: this snapshot does NOT contain the MySQL, media, static or
# Redis data - that lives in Docker named volumes, which are
# preserved untouched (never copied here, never removed, no down -v
# anywhere). Back those volumes up yourself (e.g. stop the stack and
# tar each volume) before updating if you need a data-level rollback.
# A failed stop aborts before the copy: never snapshot a live stack.
recovery_needed=1
systemctl stop ralph
backup_dir="${RALPH_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set RALPH_VERSION "${version}" || { echo "ERROR: failed to pin RALPH_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set WEB_DIGEST "${new_web_digest}" || { echo "ERROR: failed to pin WEB_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set NGINX_DIGEST "${new_nginx_digest}" || { echo "ERROR: failed to pin NGINX_DIGEST in ${ENV_FILE}" >&2; exit 1; }
env_set INKPY_DIGEST "${new_inkpy_digest}" || { echo "ERROR: failed to pin INKPY_DIGEST in ${ENV_FILE}" >&2; exit 1; }

# Upstream upgrade ordering (docs/installation/installation.md):
# apply migrations with the NEW image before the new release serves:
#   docker compose run --rm web upgrade
# (waits for the database, runs migrate + sitetree_resync_apps, no
# superuser prompt). Only then is the stack (re)created below. The
# one-shot run starts db/redis through depends_on health gates; MySQL
# first-boot after a restore can take a couple of minutes, all inside
# this bounded step. A failed upgrade aborts into the rollback trap
# above - note the migration caveat there: if the upgrade already
# migrated the database, the old pin cannot be assumed to read it.
compose run --rm web upgrade || {
  echo "ERROR: 'web upgrade' for Ralph ${version} failed; see docker compose -p ralph --project-directory ${RALPH_DIR} logs" >&2
  exit 1
}

systemctl restart ralph || {
  echo "ERROR: restarting the ralph service on ${version} failed; see journalctl -u ralph" >&2
  exit 1
}
wait_for_http || {
  echo "ERROR: Ralph ${version} did not become ready on port 80; see journalctl -u ralph and docker compose -p ralph --project-directory ${RALPH_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Ralph to ${version}"
SUPDATE
chmod +x /usr/local/bin/ralph-update
msg_ok "Created Ralph Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/ralph.service <<'EOF'
[Unit]
Description=Ralph DCIM/CMDB asset management (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/ralph
ExecStart=/usr/bin/docker compose -p ralph --project-directory /opt/ralph -f /opt/ralph/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p ralph --project-directory /opt/ralph -f /opt/ralph/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Ralph Docker Images"
$STD docker compose -p ralph --project-directory "${RALPH_DIR}" -f "${RALPH_DIR}/docker-compose.yml" pull
msg_ok "Pulled Ralph Docker Images"

msg_info "Initializing Ralph Database (web init)"
# Upstream first-run step (docs/installation/installation.md):
#   docker compose run --rm web init
# waits for the database (30s inside the upstream script, retried a
# few times here because a cold MySQL first-boot initialisation
# routinely takes longer than that), applies migrations, rebuilds
# the menu and creates the superuser. createsuperuser.py reads
# RALPH_DEFAULT_SUPERUSER_NAME/_PASSWORD/_EMAIL from the environment,
# so this is fully non-interactive with the generated password in
# .env (mode 0600). It never overwrites an existing superuser.
# On a reinstall against an existing database this is a harmless
# no-op migrate plus the existing-account check.
init_done=0
for _try in 1 2 3; do
  if $STD docker compose -p ralph --project-directory "${RALPH_DIR}" -f "${RALPH_DIR}/docker-compose.yml" run --rm web init; then
    init_done=1
    break
  fi
  msg_warn "web init attempt ${_try} failed (database may still be initialising); retrying"
  sleep 15
done
if [[ "${init_done}" != "1" ]]; then
  msg_error "Ralph database initialisation (docker compose run --rm web init) failed after 3 attempts; check: docker compose -p ralph --project-directory ${RALPH_DIR} logs db web"
  exit 1
fi
msg_ok "Initialized Ralph Database"

msg_info "Starting Ralph Service"
$STD systemctl enable --now ralph
msg_ok "Started Ralph Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the web UI root answers HTTP 2xx/3xx before claiming success;
# first boot runs MySQL initialisation, the init migrations above
# and a cold Gunicorn start inside this window.
msg_info "Waiting for Ralph web UI on port 80"
if ! ralph_wait_for_http; then
  msg_error "Ralph did not become ready on port 80 (check: journalctl -u ralph -n 50; docker compose -p ralph --project-directory ${RALPH_DIR} logs)"
  exit 1
fi
msg_ok "Ralph is ready"

msg_info "Next step: open ${RALPH_PUBLIC_URL} and log in as superuser ralph - the generated password is RALPH_DEFAULT_SUPERUSER_PASSWORD in ${RALPH_DIR}/.env (mode 0600); change it after first login. Optional: set RALPH_HTTP_PUBLISH=127.0.0.1:80 in ${RALPH_DIR}/.env and restart ralph to keep Ralph loopback-only behind a same-host TLS proxy."

motd_ssh
customize
cleanup_lxc
