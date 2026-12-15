#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dannyvfilms/Floppy

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  file \
  nginx \
  redis-server
msg_ok "Installed Dependencies"

for bin in /usr/sbin/nginx /usr/bin/redis-server; do
  if [[ ! -x "$bin" ]]; then
    msg_error "Required binary $bin is missing after the dependency install"
    exit 1
  fi
done

# Code lives in /opt/floppy (replaced wholesale on update); all mutable
# state lives beside it in /opt/floppy-data, mirroring upstream's native
# installer layout (repo checkout next to db/, backups/, logs/, redis/).
msg_info "Creating Data Directories"
mkdir -p /opt/floppy-data/db \
  /opt/floppy-data/backups \
  /opt/floppy-data/logs \
  /opt/floppy-data/redis \
  /opt/floppy-data/run \
  /opt/floppy-data/nginx-tmp
chmod 700 /opt/floppy-data/run
# nginx workers run unprivileged (www-data) and must be able to
# traverse into — and write — every temporary path. The parent
# runtime dir stays root-only 0700 for the Supervisor socket and
# private configs, so the temp tree lives outside it and is owned
# by the worker user.
if id www-data >/dev/null 2>&1; then
  chown -R www-data:www-data /opt/floppy-data/nginx-tmp
fi
chmod 750 /opt/floppy-data/nginx-tmp
msg_ok "Created Data Directories"

fetch_and_deploy_gh_release "floppy" "dannyvfilms/Floppy" "tarball"

# fetch_and_deploy_gh_release records the new version in ~/.floppy
# immediately. Hold it back until the dependency sync and migrations
# below succeed, so a failed install is retried instead of being
# mistaken for a completed one.
FLOPPY_VERSION_FILE="$HOME/.floppy"
FLOPPY_NEW_VERSION=""
if [[ -f "$FLOPPY_VERSION_FILE" ]]; then
  FLOPPY_NEW_VERSION="$(cat "$FLOPPY_VERSION_FILE")"
  rm -f "$FLOPPY_VERSION_FILE"
fi

# uv honours the exact pin in upstream's pyproject.toml
# (required-version) via UV_PROJECT_DIR, and installs the Python 3.12
# runtime the project requires.
UV_PROJECT_DIR="/opt/floppy" PYTHON_VERSION="3.12" setup_uv

msg_info "Installing Floppy Dependencies (Patience)"
cd /opt/floppy
$STD uv sync --locked --no-default-groups
if [[ ! -x /opt/floppy/.venv/bin/python ]]; then
  msg_error "Expected a virtual environment at /opt/floppy/.venv"
  exit 1
fi
msg_ok "Installed Floppy Dependencies"

# The signing key Floppy uses to encrypt saved integration credentials.
# Generated exactly like upstream's native installer: only the owner can
# read it, and the env file references it by path so it is never printed.
msg_info "Generating Secret Key"
if [[ ! -s /opt/floppy-data/db/secret_key ]]; then
  (
    umask 077
    /opt/floppy/.venv/bin/python -c \
      'import pathlib, secrets, sys; pathlib.Path(sys.argv[1]).write_text(secrets.token_urlsafe(50))' \
      /opt/floppy-data/db/secret_key
  )
  chmod 600 /opt/floppy-data/db/secret_key
fi
msg_ok "Generated Secret Key"

msg_info "Writing Configuration"
FLOPPY_TZ_VALUE="UTC"
if [[ -r /etc/timezone ]]; then
  FLOPPY_TZ_VALUE="$(tr -d "'\"\r\n " </etc/timezone)"
  [[ -n "$FLOPPY_TZ_VALUE" ]] || FLOPPY_TZ_VALUE="UTC"
fi
# Restrict Django's Host check to this container's addresses instead
# of accepting any Host header (which would let a forged Host reach
# absolute-URL building such as password-reset/OAuth callbacks). The
# list is the current LAN address(es) plus loopback; a DHCP lease
# change invalidates the LAN entry, so pin a stable IP reservation
# for this container in the router/DHCP server (or edit
# /opt/floppy-data/floppy.env after assigning a new address).
FLOPPY_ALLOWED_HOSTS="$(hostname -I 2>/dev/null | tr ' ' ',' | sed 's/,$//'),127.0.0.1,localhost"
if [[ ! -f /opt/floppy-data/floppy.env ]]; then
  # Sourced by the service wrapper with 'set -a', so every value is
  # quoted. Created under a restrictive umask: it points at the secret
  # file and must never be briefly world-readable.
  (
    umask 077
    cat <<EOF >/opt/floppy-data/floppy.env
TZ='${FLOPPY_TZ_VALUE}'
DEBUG='False'
ADMIN_ENABLED='False'
DEMO_ACCOUNT_ENABLED='False'
REGISTRATION='True'
ALLOWED_HOSTS='${FLOPPY_ALLOWED_HOSTS}'
SECRET_FILE='/opt/floppy-data/db/secret_key'
FLOPPY_DATA_DIR='/opt/floppy-data/db'
BACKUP_DIR='/opt/floppy-data/backups'
LOG_DIR='/opt/floppy-data/logs'
REDIS_URL='redis://127.0.0.1:6479'
PYTHONPATH='/opt/floppy/src'
DJANGO_SETTINGS_MODULE='config.settings'
EOF
  )
  chmod 600 /opt/floppy-data/floppy.env
fi
msg_ok "Wrote Configuration"

# Runtime configuration adapted from upstream's native-install templates
# (scripts/install/templates at the deployed release): one supervisord
# group holds a dedicated loopback Redis, nginx on the public port
# proxying to gunicorn on 127.0.0.1:8001, and the Celery workers whose
# queue split is decided by the wrapper's resource probe.
msg_info "Writing Service Configuration"
cat <<'EOF' >/opt/floppy-data/run/redis.conf
# A dedicated loopback Redis for this installation only.
bind 127.0.0.1
protected-mode yes
port 6479
dir "/opt/floppy-data/redis"
appendonly yes
appendfilename "floppy.aof"
save ""
maxmemory 256mb
maxmemory-policy volatile-lru
daemonize no
logfile ""
EOF

cat <<'EOF' >/opt/floppy-data/run/nginx.conf
# Mirrors upstream's listener: one access log at the reverse-proxy
# boundary with no URLs or referrers, since even path segments can carry
# bearer tokens.
# Workers must run as www-data (this config sets no other user): the
# compiled default `nobody` cannot write the www-data-owned 0750 temp
# tree, so any body over client_body_buffer_size would fail with a 500
# when nginx tries to spool it to client-body temp files.
user www-data;
worker_processes 1;
pid "/opt/floppy-data/run/nginx.pid";
error_log "/opt/floppy-data/logs/nginx-error.log" warn;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    # Preserve a view's explicit policy (the YouTube player needs an origin),
    # while retaining same-origin everywhere else.
    map $upstream_http_referrer_policy $floppy_referrer_policy {
        default $upstream_http_referrer_policy;
        "" "same-origin";
    }

    client_body_temp_path "/opt/floppy-data/nginx-tmp/client-body";
    proxy_temp_path "/opt/floppy-data/nginx-tmp/proxy";
    fastcgi_temp_path "/opt/floppy-data/nginx-tmp/fastcgi";
    uwsgi_temp_path "/opt/floppy-data/nginx-tmp/uwsgi";
    scgi_temp_path "/opt/floppy-data/nginx-tmp/scgi";

    log_format floppy_safe '$remote_addr [$time_local] '
                           '"$request_method $server_protocol" '
                           '$status $body_bytes_sent '
                           'rt=$request_time urt=$upstream_response_time '
                           'uct=$upstream_connect_time rid=$request_id';
    access_log "/opt/floppy-data/logs/nginx-access.log" floppy_safe;

    sendfile on;
    tcp_nodelay on;
    keepalive_timeout 65;
    client_max_body_size 512M;
    client_body_buffer_size 256k;

    gzip on;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml text/javascript;

    upstream app_server {
        server 127.0.0.1:8001;
    }

    server {
        listen 0.0.0.0:8000;
        server_name _;

        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Referrer-Policy $floppy_referrer_policy always;

        location / {
            proxy_hide_header Referrer-Policy;
            proxy_pass http://app_server;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Request-ID $request_id;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $http_x_forwarded_proto;
        }

        location /health/ {
            access_log off;
            proxy_hide_header Referrer-Policy;
            proxy_pass http://app_server;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Request-ID $request_id;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $http_x_forwarded_proto;
        }

        location /static/ {
            alias "/opt/floppy/src/staticfiles/";
            expires 30d;
            add_header Cache-Control "public";
        }
    }
}
EOF

cat <<'EOF' >/opt/floppy-data/run/supervisord.conf
; The same process group upstream's container runs, adapted to this
; installation's paths and started by systemd through
; /opt/floppy-data/run/floppy-supervisord. That wrapper loads the env
; file and probes the resource profile once, so every program below
; agrees about the sizing decision.

[supervisord]
nodaemon=true
logfile=/opt/floppy-data/logs/supervisord.log
logfile_maxbytes=10MB
logfile_backups=3
pidfile=/opt/floppy-data/run/supervisord.pid
childlogdir=/opt/floppy-data/logs
# HOME stays /root for the abc programs otherwise; libpq then fails to read
# /root/.postgresql, drops each TLS handshake and floods Postgres logs (#2051).
environment=PATH="/opt/floppy/.venv/bin:%(ENV_PATH)s",VIRTUAL_ENV="/opt/floppy/.venv",HOME="/nonexistent"

[unix_http_server]
file=/opt/floppy-data/run/supervisor.sock
chmod=0700

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///opt/floppy-data/run/supervisor.sock

[program:redis]
command="/usr/bin/redis-server" "/opt/floppy-data/run/redis.conf"
directory=/opt/floppy-data/redis
priority=1
autorestart=true
startsecs=3
stdout_logfile=/opt/floppy-data/logs/redis.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true

[program:nginx]
command="/usr/sbin/nginx" -c "/opt/floppy-data/run/nginx.conf" -p "/opt/floppy-data/run" -g "daemon off;"
priority=5
autorestart=true
startsecs=3
stdout_logfile=/opt/floppy-data/logs/nginx.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true

[program:gunicorn]
command=gunicorn --config python:config.gunicorn config.wsgi:application
directory=/opt/floppy/src
priority=10
autorestart=true
startsecs=5
stopasgroup=true
stopwaitsecs=30
stdout_logfile=/opt/floppy-data/logs/gunicorn.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true

; The default worker's queue set widens on constrained hosts, absorbing the
; discover (and on minimal hosts the interactive) queue, exactly as in the
; container. The wrapper exports the values these read.
[program:celery]
command=celery --app config worker --beat --scheduler django --queues "%(ENV_FLOPPY_CELERY_QUEUES)s" --hostname=celery@%%h --loglevel INFO --without-mingle --without-gossip
directory=/opt/floppy/src
environment=FLOPPY_PROCESS_ROLE="%(ENV_FLOPPY_CELERY_ROLE)s"
priority=15
autorestart=true
stopasgroup=true
stopwaitsecs=60
stdout_logfile=/opt/floppy-data/logs/celery.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true

[program:celery-interactive]
command=celery --app config worker --queues interactive --hostname=celery-interactive@%%h --loglevel INFO --without-mingle --without-gossip
directory=/opt/floppy/src
environment=FLOPPY_PROCESS_ROLE="interactive"
autostart=%(ENV_FLOPPY_START_INTERACTIVE_WORKER)s
priority=15
autorestart=true
stopasgroup=true
stopwaitsecs=60
stdout_logfile=/opt/floppy-data/logs/celery-interactive.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true

[program:celery-discover]
command=celery --app config worker --queues discover --hostname=celery-discover@%%h --loglevel INFO --without-mingle --without-gossip
directory=/opt/floppy/src
environment=FLOPPY_PROCESS_ROLE="background"
autostart=%(ENV_FLOPPY_START_DISCOVER_WORKER)s
priority=15
autorestart=true
stopasgroup=true
stopwaitsecs=60
stdout_logfile=/opt/floppy-data/logs/celery-discover.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true
EOF

cat <<'EOF' >/opt/floppy-data/run/floppy-supervisord
#!/usr/bin/env bash
#
# The single entry point systemd starts. It loads the installation's
# configuration, probes the host once for the resource sizing decision,
# and then runs the supervised process group in the foreground.
#
# The container entrypoint is deliberately not reused here: its ownership
# changes and filesystem layout are container-specific.

set -euo pipefail

set -a
# shellcheck disable=SC1091
. "/opt/floppy-data/floppy.env"
set +a

export PATH="/opt/floppy/.venv/bin:$PATH"
export VIRTUAL_ENV="/opt/floppy/.venv"
cd "/opt/floppy/src"

mkdir -p "/opt/floppy-data/run" "/opt/floppy-data/logs"

# Probe once, here, so the supervised processes cannot disagree about the tier
# if the host's free memory moves between their startups. Values already set in
# the configuration are echoed back untouched.
if resource_env=$(python -c 'from config.runtime_profile import emit_env; emit_env()' 2>/dev/null); then
    eval "$resource_env"
else
    echo "[floppy] WARNING: resource detection failed; using built-in defaults" >&2
fi
export FLOPPY_RESOURCE_TIER="${FLOPPY_RESOURCE_TIER:-standard}"
export FLOPPY_CELERY_QUEUES="${FLOPPY_CELERY_QUEUES:-celery}"
export FLOPPY_CELERY_ROLE="${FLOPPY_CELERY_ROLE:-background}"
export FLOPPY_START_INTERACTIVE_WORKER="${FLOPPY_START_INTERACTIVE_WORKER:-true}"
export FLOPPY_START_DISCOVER_WORKER="${FLOPPY_START_DISCOVER_WORKER:-true}"

exec supervisord -c "/opt/floppy-data/run/supervisord.conf"
EOF
chmod 755 /opt/floppy-data/run/floppy-supervisord

if ! nginx -t -c /opt/floppy-data/run/nginx.conf -p /opt/floppy-data/run >/dev/null 2>&1; then
  msg_error "Generated nginx configuration is invalid (nginx -t failed)"
  exit 1
fi
msg_ok "Wrote Service Configuration"

floppy_manage() {
  (
    set -a
    # shellcheck disable=SC1091
    source /opt/floppy-data/floppy.env
    set +a
    cd /opt/floppy/src || exit 1
    /opt/floppy/.venv/bin/python manage.py "$@"
  )
}

msg_info "Collecting Static Files and Running Migrations (Patience)"
if ! $STD floppy_manage collectstatic --noinput; then
  msg_error "Collecting static files failed"
  exit 1
fi
if ! $STD floppy_manage migrate --noinput; then
  msg_error "Database migrations failed"
  exit 1
fi
msg_ok "Collecting Static Files and Running Migrations"

# Dependency sync and migrations succeeded: record the deployed version.
if [[ -n "$FLOPPY_NEW_VERSION" ]]; then
  printf '%s\n' "$FLOPPY_NEW_VERSION" >"$FLOPPY_VERSION_FILE"
fi

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/floppy.service
[Unit]
Description=Floppy media tracker
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=/opt/floppy/src
ExecStart=/opt/floppy-data/run/floppy-supervisord
Restart=on-failure
RestartSec=10
KillMode=mixed
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now floppy
# Type=simple only tracks supervisord, so enable --now succeeds even
# when the supervised nginx cannot bind port 8000 (e.g. another
# process already holds it) and goes FATAL. Wait (bounded) for
# loopback connections on 8000 before reporting success; only nginx
# is required here — the optional Celery workers may still be
# starting and must not fail a good install.
floppy_nginx_ready=0
for floppy_try in $(seq 1 30); do
  if supervisorctl -c /opt/floppy-data/run/supervisord.conf status nginx 2>/dev/null | grep -q "RUNNING" &&
    curl -fsS --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:8000/health/; then
    floppy_nginx_ready=1
    break
  fi
  sleep 1
done
if [[ "${floppy_nginx_ready}" != "1" ]]; then
  msg_error "nginx is not serving on port 8000 (supervisorctl nginx not RUNNING or http://127.0.0.1:8000/health/ unreachable); check journalctl -u floppy and port conflicts on 8000"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
