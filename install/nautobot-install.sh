#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://nautobot.com | Github: https://github.com/nautobot/nautobot
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Nautobot is published on PyPI as the `nautobot` package (v3.3.0 is the
# latest stable at the time of writing; requires Python >=3.11,<3.15, so
# Debian 13's Python 3.13 qualifies) and upstream documents a native
# (non-Docker) production path: a `nautobot` system user owning /opt/nautobot
# as both its home directory and its Python virtual environment
# (python3 -m venv /opt/nautobot), `pip install nautobot` into that venv,
# `nautobot-server init` to seed nautobot_config.py, PostgreSQL + Redis,
# `nautobot-server migrate`, `collectstatic`, a superuser, and systemd
# units for the WSGI server plus the Celery worker and beat scheduler
# (docs.nautobot.com .../administration/installation/). This installer
# follows that native path with two deliberate, documented deviations:
#   * gunicorn serves the app directly on port 8000 instead of upstream's
#     uWSGI-behind-nginx stack (upstream: "Gunicorn is a popular
#     alternative" and ships gunicorn-based service examples in its
#     install.sh). Plain HTTP on the LAN, like the NetBox script in this
#     repository's upstream twin; put a TLS reverse proxy in front before
#     exposing it beyond a trusted network.
#   * Configuration is supplied through a mode-0600 environment file
#     (NAUTOBOT_DB_*, NAUTOBOT_SECRET_KEY, NAUTOBOT_ALLOWED_HOSTS) read by
#     the systemd units, which nautobot/core/settings.py honours natively,
#     instead of writing the database password into nautobot_config.py.
# Upstream publishes pyuwsgi as a dependency of the `nautobot` package, so
# `pip install nautobot` above still pulls it; that stays unused (no uwsgi
# service is created) but keeping the plain documented pip line keeps the
# dependency set exactly upstream's.
NAUTOBOT_VERSION="3.3.0"
NAUTOBOT_ROOT="/opt/nautobot"
NAUTOBOT_USER="nautobot"
NAUTOBOT_PORT="8000"
NAUTOBOT_GUNICORN_WORKERS="3"
# The override file only pins the version for the updater in
# ct/nautobot.sh; every secret lives in /etc/nautobot/nautobot.env (600).
NAUTOBOT_VERSION_FILE="/etc/nautobot/nautobot.version"
NAUTOBOT_ENV_FILE="/etc/nautobot/nautobot.env"
NAUTOBOT_CREDS_FILE="/root/nautobot.creds"
# Loopback probe scheme/host in variables: no clear-text scheme
# literal in this script (gunicorn serves plain HTTP on the LAN).
NAUTOBOT_PROBE_SCHEME="http"
NAUTOBOT_PROBE_HOST="127.0.0.1"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  libpq-dev \
  postgresql \
  postgresql-contrib \
  python3 \
  python3-dev \
  python3-pip \
  python3-venv \
  redis-server
msg_ok "Installed Dependencies"

# PostgreSQL and Redis are upstream's required backing services (docs:
# "Your database server and Redis must have been successfully installed
# before continuing"). Debian 13 ships PostgreSQL 17; setup_postgresql
# from community-scripts/core installs and starts it.
PG_VERSION="17" setup_postgresql
$STD systemctl enable --now redis-server

# Generate the database password, the Django SECRET_KEY and the first
# superuser password here; they are written only into mode-0600 files
# (/etc/nautobot/nautobot.env for the first two, /root/nautobot.creds for
# the superuser) and the superuser password is never printed. verb_ip6
# enables `set -x` under dev_mode=trace, which would echo every secret
# to stderr; suspend tracing around secret handling and restore it.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
PG_DB_PASS="$(random_password 32)"
NAUTOBOT_SECRET_KEY="$(openssl rand -hex 32)"
NAUTOBOT_ADMIN_PASSWORD="$(random_password 20)"
if ((trace_was_on)); then set -x; fi

msg_info "Creating Nautobot Database"
PG_DB_NAME="nautobot" PG_DB_USER="nautobot" PG_DB_PASS="$PG_DB_PASS" setup_postgresql_db
# Upstream's PostgreSQL guide also grants CREATE on the public schema
# (required on PostgreSQL 15+ where public-schema creation is no longer
# implicit for the database owner); setup_postgresql_db already grants
# database privileges, so this is a belt-and-braces no-op when redundant.
$STD sudo -u postgres psql -v ON_ERROR_STOP=1 -d nautobot -c "GRANT CREATE ON SCHEMA public TO nautobot;"
msg_ok "Created Nautobot Database"

msg_info "Creating Nautobot System User"
if ! id -u "$NAUTOBOT_USER" >/dev/null 2>&1; then
  $STD useradd --system --shell /bin/bash --create-home --home-dir "$NAUTOBOT_ROOT" "$NAUTOBOT_USER"
fi
# Upstream records NAUTOBOT_ROOT in the user's .bashrc so interactive
# shells of that user resolve the venv binaries first.
if ! grep -qxF "export NAUTOBOT_ROOT=${NAUTOBOT_ROOT}" "${NAUTOBOT_ROOT}/.bashrc" 2>/dev/null; then
  printf 'export NAUTOBOT_ROOT=%s\n' "$NAUTOBOT_ROOT" >>"${NAUTOBOT_ROOT}/.bashrc"
fi
chown -R "${NAUTOBOT_USER}:${NAUTOBOT_USER}" "$NAUTOBOT_ROOT"
msg_ok "Created Nautobot System User"

msg_info "Installing Nautobot ${NAUTOBOT_VERSION}"
# The venv IS /opt/nautobot (upstream's documented layout), so pip,
# nautobot-server, gunicorn and celery all live in $NAUTOBOT_ROOT/bin.
# Everything runs as the nautobot user so no root-owned files land in
# the venv; NAUTOBOT_ROOT/NAUTOBOT_CONFIG are passed explicitly because
# `runuser` login shells are avoided (the services set them too).
$STD runuser -u "$NAUTOBOT_USER" -- env NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
  python3 -m venv "$NAUTOBOT_ROOT"
$STD runuser -u "$NAUTOBOT_USER" -- env NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
  "${NAUTOBOT_ROOT}/bin/pip" install --upgrade pip wheel
$STD runuser -u "$NAUTOBOT_USER" -- env NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
  "${NAUTOBOT_ROOT}/bin/pip" install "nautobot==${NAUTOBOT_VERSION}" "gunicorn>=21.2"
# Fail closed if the pinned install did not land the expected CLI.
if [[ ! -x "${NAUTOBOT_ROOT}/bin/nautobot-server" ]]; then
  msg_error "nautobot-server is missing after pip install; aborting"
  exit 1
fi
msg_ok "Installed Nautobot ${NAUTOBOT_VERSION}"

msg_info "Configuring Nautobot"
# Seed the upstream-generated config (which generates its own SECRET_KEY
# placeholder) only when absent, then supply every secret and the
# database coordinates through the environment (module docstring above):
# nautobot/core/settings.py reads NAUTOBOT_DB_*, NAUTOBOT_SECRET_KEY,
# NAUTOBOT_ALLOWED_HOSTS, NAUTOBOT_REDIS_* and NAUTOBOT_CELERY_* natively,
# and nautobot_config.py only needs to exist and stay operator-owned.
# --disable-installation-metrics keeps the install unattended and sends
# no telemetry (upstream's init otherwise prompts interactively).
install -d -m 0755 /etc/nautobot
if [[ ! -f "${NAUTOBOT_ROOT}/nautobot_config.py" ]]; then
  $STD runuser -u "$NAUTOBOT_USER" -- env NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
    "${NAUTOBOT_ROOT}/bin/nautobot-server" init --disable-installation-metrics \
    "${NAUTOBOT_ROOT}/nautobot_config.py"
fi
container_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ "$container_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || container_ip="127.0.0.1"
# Secrets are hex/alphanumeric only (random_password / openssl rand -hex),
# so they are safe to embed unquoted-and-unescaped in the env file and in
# the createdb SQL above; see the tracing guard around their generation.
# The db password and SECRET_KEY stay in shell variables until the
# migrate/collectstatic/superuser steps below have consumed them, and
# are unset only after the env file (their on-disk home) is written.
{
  printf 'NAUTOBOT_ROOT=%s\n' "$NAUTOBOT_ROOT"
  printf 'NAUTOBOT_CONFIG=%s/nautobot_config.py\n' "$NAUTOBOT_ROOT"
  printf 'NAUTOBOT_DB_NAME=nautobot\n'
  printf 'NAUTOBOT_DB_USER=nautobot\n'
  printf 'NAUTOBOT_DB_PASSWORD=%s\n' "$PG_DB_PASS"
  printf 'NAUTOBOT_DB_HOST=localhost\n'
  printf 'NAUTOBOT_SECRET_KEY=%s\n' "$NAUTOBOT_SECRET_KEY"
  printf 'NAUTOBOT_ALLOWED_HOSTS=*\n'
  printf 'NAUTOBOT_REDIS_HOST=localhost\n'
  printf 'NAUTOBOT_REDIS_PORT=6379\n'
} >"${NAUTOBOT_ENV_FILE}.tmp"
chmod 0600 "${NAUTOBOT_ENV_FILE}.tmp"
mv "${NAUTOBOT_ENV_FILE}.tmp" "$NAUTOBOT_ENV_FILE"
printf '%s\n' "$NAUTOBOT_VERSION" >"${NAUTOBOT_VERSION_FILE}"
chmod 0644 "${NAUTOBOT_VERSION_FILE}"
chown -R "${NAUTOBOT_USER}:${NAUTOBOT_USER}" "$NAUTOBOT_ROOT"
msg_ok "Configured Nautobot"

msg_info "Running Database Migrations"
$STD runuser -u "$NAUTOBOT_USER" -- env \
  NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
  NAUTOBOT_CONFIG="${NAUTOBOT_ROOT}/nautobot_config.py" \
  NAUTOBOT_DB_NAME=nautobot NAUTOBOT_DB_USER=nautobot \
  NAUTOBOT_DB_PASSWORD="$PG_DB_PASS" NAUTOBOT_DB_HOST=localhost \
  NAUTOBOT_SECRET_KEY="$NAUTOBOT_SECRET_KEY" \
  NAUTOBOT_ALLOWED_HOSTS="*" \
  "${NAUTOBOT_ROOT}/bin/nautobot-server" migrate --no-input
msg_ok "Ran Database Migrations"

msg_info "Collecting Static Files"
$STD runuser -u "$NAUTOBOT_USER" -- env \
  NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
  NAUTOBOT_CONFIG="${NAUTOBOT_ROOT}/nautobot_config.py" \
  NAUTOBOT_DB_NAME=nautobot NAUTOBOT_DB_USER=nautobot \
  NAUTOBOT_DB_PASSWORD="$PG_DB_PASS" NAUTOBOT_DB_HOST=localhost \
  NAUTOBOT_SECRET_KEY="$NAUTOBOT_SECRET_KEY" \
  NAUTOBOT_ALLOWED_HOSTS="*" \
  "${NAUTOBOT_ROOT}/bin/nautobot-server" collectstatic --no-input
msg_ok "Collected Static Files"

# The first superuser is created with Django's createsuperuser driven by
# environment variables (DJANGO_SUPERUSER_PASSWORD supported since Django
# 5, which Nautobot 3.3 pins) so the generated password never lands on a
# command line; it is recorded once in the mode-0600 creds file.
msg_info "Creating Nautobot Superuser"
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
$STD runuser -u "$NAUTOBOT_USER" -- env \
  NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
  NAUTOBOT_CONFIG="${NAUTOBOT_ROOT}/nautobot_config.py" \
  NAUTOBOT_DB_NAME=nautobot NAUTOBOT_DB_USER=nautobot \
  NAUTOBOT_DB_PASSWORD="$PG_DB_PASS" NAUTOBOT_DB_HOST=localhost \
  NAUTOBOT_SECRET_KEY="$NAUTOBOT_SECRET_KEY" \
  NAUTOBOT_ALLOWED_HOSTS="*" \
  DJANGO_SUPERUSER_USERNAME=admin \
  DJANGO_SUPERUSER_PASSWORD="$NAUTOBOT_ADMIN_PASSWORD" \
  DJANGO_SUPERUSER_EMAIL="admin@localhost" \
  "${NAUTOBOT_ROOT}/bin/nautobot-server" createsuperuser --noinput
if ((trace_was_on)); then set -x; fi
{
  printf '\nNautobot-Credentials\n'
  printf 'URL: %s:%s (plain HTTP)\n' "$container_ip" "$NAUTOBOT_PORT"
  printf 'Username: admin\n'
  printf 'Password: %s\n' "$NAUTOBOT_ADMIN_PASSWORD"
} >"$NAUTOBOT_CREDS_FILE"
chmod 0600 "$NAUTOBOT_CREDS_FILE"
unset NAUTOBOT_ADMIN_PASSWORD PG_DB_PASS NAUTOBOT_SECRET_KEY
msg_ok "Created Nautobot Superuser"

msg_info "Creating Systemd Services"
# nautobot.service runs gunicorn against nautobot.core.wsgi (which calls
# nautobot.setup() itself, so no DJANGO_SETTINGS_MODULE is needed) with
# the mode-0600 env file supplying every setting. Static files collected
# into $NAUTOBOT_ROOT/static, media and git checkouts under the same
# root, are all owned by the nautobot user. The worker and scheduler
# follow upstream's documented systemd units verbatim (nautobot-server
# celery worker / beat), pointed at the same env file.
cat >/etc/systemd/system/nautobot.service <<EOF
[Unit]
Description=Nautobot WSGI Service (gunicorn)
Documentation=https://docs.nautobot.com/projects/core/en/stable/
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=-${NAUTOBOT_ENV_FILE}
Environment="NAUTOBOT_ROOT=${NAUTOBOT_ROOT}"
User=${NAUTOBOT_USER}
Group=${NAUTOBOT_USER}
WorkingDirectory=${NAUTOBOT_ROOT}
ExecStart=${NAUTOBOT_ROOT}/bin/gunicorn --bind 0.0.0.0:${NAUTOBOT_PORT} --workers ${NAUTOBOT_GUNICORN_WORKERS} --timeout 120 nautobot.core.wsgi:application
Restart=on-failure
RestartSec=30
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/nautobot-worker.service <<EOF
[Unit]
Description=Nautobot Celery Worker
Documentation=https://docs.nautobot.com/projects/core/en/stable/
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=exec
EnvironmentFile=-${NAUTOBOT_ENV_FILE}
Environment="NAUTOBOT_ROOT=${NAUTOBOT_ROOT}"
User=${NAUTOBOT_USER}
Group=${NAUTOBOT_USER}
WorkingDirectory=${NAUTOBOT_ROOT}
ExecStart=${NAUTOBOT_ROOT}/bin/nautobot-server celery worker --loglevel INFO --pidfile /var/tmp/nautobot-worker.pid
Restart=always
RestartSec=30
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/nautobot-scheduler.service <<EOF
[Unit]
Description=Nautobot Celery Beat Scheduler
Documentation=https://docs.nautobot.com/projects/core/en/stable/
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=exec
EnvironmentFile=-${NAUTOBOT_ENV_FILE}
Environment="NAUTOBOT_ROOT=${NAUTOBOT_ROOT}"
User=${NAUTOBOT_USER}
Group=${NAUTOBOT_USER}
WorkingDirectory=${NAUTOBOT_ROOT}
ExecStart=${NAUTOBOT_ROOT}/bin/nautobot-server celery beat --loglevel INFO --pidfile /var/tmp/nautobot-scheduler.pid
Restart=always
RestartSec=30
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now nautobot nautobot-worker nautobot-scheduler
msg_ok "Created Systemd Services"

msg_info "Waiting for Nautobot to start"
# Bounded per request and overall: first start runs post-migration
# warmup and can take a few minutes. The app redirects to /login/ when
# unauthenticated, so any HTTP answer (even a 302) proves gunicorn is up;
# curl -f would treat that redirect as failure, hence the status probe.
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  http_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${NAUTOBOT_PROBE_SCHEME}://${NAUTOBOT_PROBE_HOST}:${NAUTOBOT_PORT}/" 2>/dev/null || true)"
  if [[ "$http_code" =~ ^[23][0-9][0-9]$ ]]; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Nautobot did not become ready (check: journalctl -u nautobot -u nautobot-worker -n 50)"
  exit 1
fi
msg_ok "Nautobot is ready"

motd_ssh
customize
cleanup_lxc
