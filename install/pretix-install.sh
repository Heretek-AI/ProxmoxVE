#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pretix/pretix

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

PRETIX_HOME="/var/pretix"
VENV="${PRETIX_HOME}/venv"

# pretix is deployed exactly as upstream's small-scale manual guide
# documents it (https://docs.pretix.eu/self-hosting/installation/manual_smallscale/):
# a dedicated pretix user, PyPI install (`pip install pretix gunicorn`)
# into /var/pretix/venv, PostgreSQL + redis on the same host, gunicorn
# behind nginx, a celery worker, and a cron.d entry running runperiodic.
# The Docker path (pretix/standalone) is not used: the manual venv layout
# is upstream's canonical small-scale deployment and needs no nested
# Docker inside the LXC. Verified against upstream source: `pretix rebuild`
# only runs compilemessages/compilejsi18n/collectstatic/compress (no Node
# needed for the PyPI wheel), and the initial migration seeds an
# admin@localhost superuser whose known default password the installer
# replaces with a generated one (see below).

# --- Updater ----------------------------------------------------------------
# pretix-update [latest | X.Y.Z | vX.Y.Z]: resolves the target version from
# PyPI, downloads the new wheels (and the previous release's wheel for
# rollback) BEFORE stopping any service, takes a pg_dump backup, then
# stops pretix-web/pretix-worker only for the pip swap + migrate/rebuild/
# updateassets, restarts previously active services, and writes the
# version marker only after a bounded /healthcheck/ probe passes. On
# failure the EXIT trap reinstalls the previous wheel and restarts.
msg_info "Creating pretix Updater"
cat <<'PUPDATE' >/usr/local/bin/pretix-update
#!/usr/bin/env bash
# Usage: pretix-update [latest | X.Y.Z | vX.Y.Z]
set -euo pipefail

PRETIX_HOME="${PRETIX_HOME:-/var/pretix}"
VENV="${PRETIX_HOME}/venv"
CONFIG_FILE="/etc/pretix/pretix.cfg"

# Serialize concurrent updater invocations before any staging writes; the
# lock file is deliberately never unlinked (process exit releases fd 9).
exec 9>"${PRETIX_LOCK_FILE:-/var/lock/pretix-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another pretix-update is already running" >&2
  exit 1
fi

[[ -f "${CONFIG_FILE}" && -x "${VENV}/bin/gunicorn" ]] || {
  echo "ERROR: no pretix installation found (expected ${CONFIG_FILE} and ${VENV}/bin/gunicorn)" >&2
  exit 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://pypi.org/pypi/pretix/json | jq -r '.info.version')"
else
  version="${requested#v}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid pretix version: ${version:-<empty>} (expect latest or X.Y.Z)" >&2
  exit 1
}

installed="$("${VENV}/bin/python" -c 'import importlib.metadata; print(importlib.metadata.version("pretix"))' 2>/dev/null || echo "none")"
if [[ "${installed}" == "${version}" ]]; then
  echo "pretix ${version} already installed; nothing to do."
  exit 0
fi

tmpdir="$(mktemp -d)"
chmod 0755 "${tmpdir}"
chown pretix:pretix "${tmpdir}"
cleanup_tmp() {
  rm -rf "${tmpdir}"
}
trap cleanup_tmp EXIT

# Fetch before stop: download the target wheels (and the currently
# installed release's wheel for rollback) while the running release is
# still serving untouched.
sudo -u pretix "${VENV}/bin/python" -m pip download --dest "${tmpdir}" "pretix==${version}" gunicorn
have_prev=0
if [[ "${installed}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  sudo -u pretix "${VENV}/bin/python" -m pip download --dest "${tmpdir}" "pretix==${installed}"
  have_prev=1
fi

# Upstream requires a backup before every upgrade. The dump is retained
# for manual recovery (never auto-restored over a migrated database).
backup_file="${PRETIX_HOME}/db-pre-update-${installed}-$(date +%Y%m%d%H%M%S).sql"
sudo -u postgres pg_dump -d pretix | sudo -u pretix tee "${backup_file}" >/dev/null
chmod 0600 "${backup_file}"
chown pretix:pretix "${backup_file}"
echo "Database backup: ${backup_file}"

was_web=0
was_worker=0
if systemctl is-active --quiet pretix-web; then
  was_web=1
fi
if systemctl is-active --quiet pretix-worker; then
  was_worker=1
fi

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back pretix to ${installed}" >&2
  if [[ "${have_prev}" == "1" ]]; then
    sudo -u pretix "${VENV}/bin/python" -m pip install --no-index --find-links "${tmpdir}" "pretix==${installed}" >/dev/null 2>&1 || true
  fi
  if [[ "${was_web}" == "1" ]]; then
    systemctl start pretix-web 2>/dev/null || true
  fi
  if [[ "${was_worker}" == "1" ]]; then
    systemctl start pretix-worker 2>/dev/null || true
  fi
  echo "Pre-update database backup retained at ${backup_file} for manual recovery." >&2
}

# Recovery is armed only after the fetch + backup succeeded, so a network
# failure above leaves the running release serving untouched.
on_exit() {
  local rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    rollback "update failed (exit ${rc})"
  fi
  cleanup_tmp
}
trap on_exit EXIT

# Infrastructure dependencies must be up for migrate/rebuild even if an
# admin had stopped the app services themselves.
if ! systemctl is-active --quiet postgresql; then
  systemctl start postgresql
fi
if ! systemctl is-active --quiet redis-server; then
  systemctl start redis-server
fi

systemctl stop pretix-web pretix-worker
sudo -u pretix "${VENV}/bin/python" -m pip install --no-index --find-links "${tmpdir}" \
  --upgrade --upgrade-strategy eager "pretix==${version}" gunicorn
sudo -u pretix bash -c 'cd /var/pretix && /var/pretix/venv/bin/python -m pretix migrate'
sudo -u pretix bash -c 'cd /var/pretix && /var/pretix/venv/bin/python -m pretix rebuild'
sudo -u pretix bash -c 'cd /var/pretix && /var/pretix/venv/bin/python -m pretix updateassets'

# Preserve an intentionally stopped service: restart only what was
# active before the update (cf. ct/albyhub.sh was_active pattern).
if [[ "${was_web}" == "1" ]]; then
  systemctl start pretix-web
fi
if [[ "${was_worker}" == "1" ]]; then
  systemctl start pretix-worker
fi

if [[ "${was_web}" == "1" ]]; then
  # Bounded probe of upstream's own /healthcheck/ endpoint (tests the
  # database, cache and redis connections) through nginx on loopback.
  healthy=0
  health_tries="${PRETIX_HEALTH_TRIES:-60}"
  case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
  for _ in $(seq 1 "${health_tries}"); do
    if curl -fsS --max-time 5 http://127.0.0.1:8000/healthcheck/ >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 2
  done
  if [[ "${healthy}" != "1" ]]; then
    echo "ERROR: pretix ${version} did not become healthy on port 8000 (/healthcheck/)" >&2
    exit 1
  fi
fi

trap - EXIT
cleanup_tmp
# Version marker only after the verified start above (core reads
# ~/.pretix in check_for_release; /var/pretix/VERSION is the local copy).
printf '%s\n' "${version}" >"${PRETIX_HOME}/VERSION"
chown pretix:pretix "${PRETIX_HOME}/VERSION"
echo "${version}" >"${HOME:-/root}/.pretix"
echo "Installed pretix ${version}"
PUPDATE
chmod +x /usr/local/bin/pretix-update
msg_ok "Created pretix Updater"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  cron \
  curl \
  gettext \
  git \
  jq \
  libffi-dev \
  libjpeg-dev \
  libopenjp2-7-dev \
  libpq-dev \
  libssl-dev \
  libxml2-dev \
  libxslt1-dev \
  nginx \
  openssl \
  python3 \
  python3-dev \
  python3-pip \
  python3-venv \
  redis-server \
  sudo \
  zlib1g-dev
msg_ok "Installed Dependencies"

# PostgreSQL via the core helpers (docs require PostgreSQL 14+; pretix
# refuses SQLite in production). The database password is generated here
# (hex only, INI-safe) and lands in the mode-0600 pretix.cfg below.
setup_postgresql
PG_DB_PASS_VALUE="$(openssl rand -hex 24)"
[[ "${PG_DB_PASS_VALUE}" =~ ^[0-9a-f]{48}$ ]] || {
  msg_error "Failed to generate the pretix database password"
  exit 1
}
export PG_DB_NAME="pretix"
export PG_DB_USER="pretix"
export PG_DB_PASS="${PG_DB_PASS_VALUE}"
setup_postgresql_db
msg_ok "Configured PostgreSQL Database"

msg_info "Creating pretix User"
if ! id pretix >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/pretix --shell /usr/sbin/nologin pretix
fi
mkdir -p "${PRETIX_HOME}/data/media" /etc/pretix
chown -R pretix:pretix "${PRETIX_HOME}" /etc/pretix
chmod 0755 "${PRETIX_HOME}"
msg_ok "Created pretix User"

msg_info "Creating pretix Config"
# Seeded only when missing, so generated secrets survive reinstalls.
# The file holds the database password and the Django secret, so it
# stays pretix-owned and mode 0600 (docs: chown pretix, chmod 0600).
# passwords_argon2=off: upstream's initial migration warns argon2id
# password hashing needs 8+ CPU cores; the LXC default has 2.
if [[ ! -e /etc/pretix/pretix.cfg ]]; then
  DJANGO_SECRET_VALUE="$(openssl rand -hex 32)"
  [[ "${DJANGO_SECRET_VALUE}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the pretix Django secret"
    exit 1
  }
  (
    umask 077
    cat >/etc/pretix/pretix.cfg <<EOF
[pretix]
instance_name=pretix
url=http://${LOCAL_IP}:8000
currency=EUR
datadir=/var/pretix/data
trust_x_forwarded_for=on
trust_x_forwarded_proto=on

[database]
backend=postgresql
name=pretix
user=pretix
password=${PG_DB_PASS_VALUE}
host=127.0.0.1
port=5432

[mail]
from=pretix@localhost
host=127.0.0.1

[redis]
location=redis://127.0.0.1:6379/0
sessions=true

[celery]
backend=redis://127.0.0.1:6379/1
broker=redis://127.0.0.1:6379/2

[django]
secret=${DJANGO_SECRET_VALUE}
passwords_argon2=off
EOF
  )
  chown pretix:pretix /etc/pretix/pretix.cfg
fi
chmod 0600 /etc/pretix/pretix.cfg
msg_ok "Created pretix Config"

# --- Version input (prompt only when unset, cf. CONTRIBUTING.md) ----------
# var_pretix_version is exported by ct/pretix.sh so it survives lxc-attach;
# exported values are honoured unattended.
PRETIX_VERSION_REQUESTED="${var_pretix_version:-latest}"
if [[ "${PRETIX_VERSION_REQUESTED}" == "latest" ]]; then
  PRETIX_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://pypi.org/pypi/pretix/json | jq -r '.info.version')"
else
  PRETIX_VERSION="${PRETIX_VERSION_REQUESTED#v}"
fi
[[ "${PRETIX_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Invalid or unresolvable pretix version: ${PRETIX_VERSION:-<empty>} (expect latest or X.Y.Z)"
  exit 1
}

msg_info "Installing pretix ${PRETIX_VERSION}"
$STD sudo -u pretix python3 -m venv "${VENV}"
$STD sudo -u pretix "${VENV}/bin/python" -m pip install --upgrade pip setuptools wheel
$STD sudo -u pretix "${VENV}/bin/python" -m pip install "pretix==${PRETIX_VERSION}" gunicorn
msg_ok "Installed pretix ${PRETIX_VERSION}"

msg_info "Migrating and Rebuilding pretix"
$STD sudo -u pretix bash -c 'cd /var/pretix && /var/pretix/venv/bin/python -m pretix migrate'
$STD sudo -u pretix bash -c 'cd /var/pretix && /var/pretix/venv/bin/python -m pretix rebuild'
msg_ok "Migrated and Rebuilt pretix"

msg_info "Creating pretix Admin Credentials"
# Upstream's initial migration seeds admin@localhost with the well-known
# password "admin" (docs tell operators to change it immediately). Replace
# it at install time with a generated password stored only in
# /root/pretix.creds (mode 0600), so no known default credential ever
# remains valid on a fresh install.
if [[ ! -e /root/pretix.creds ]]; then
  ADMIN_PASS_VALUE="$(openssl rand -hex 16)"
  [[ "${ADMIN_PASS_VALUE}" =~ ^[0-9a-f]{32}$ ]] || {
    msg_error "Failed to generate the pretix admin password"
    exit 1
  }
  (
    umask 077
    cat >/root/pretix.creds <<EOF
pretix admin credentials
Email: admin@localhost
Password: ${ADMIN_PASS_VALUE}
EOF
  )
  chmod 0600 /root/pretix.creds
  sudo -u pretix bash -c 'cd /var/pretix && /var/pretix/venv/bin/python -m pretix shell' <<EOF
from pretix.base.models import User
user = User.objects.get(email="admin@localhost")
user.set_password("${ADMIN_PASS_VALUE}")
user.is_staff = True
user.is_superuser = True
user.is_verified = True
user.save()
print("pretix admin password set for admin@localhost")
EOF
fi
msg_ok "Created pretix Admin Credentials"

msg_info "Creating Services"
# STATIC_ROOT inside the wheel (pretix/static.dist per upstream settings);
# discover it instead of hardcoding a python3.X path (docs warn the path
# embeds the Python version).
STATIC_DIST="$(sudo -u pretix "${VENV}/bin/python" -c 'import os, pretix; print(os.path.join(os.path.dirname(pretix.__file__), "static.dist"))')"
[[ -d "${STATIC_DIST}" ]] || {
  msg_error "pretix static directory not found at: ${STATIC_DIST:-<empty>}"
  exit 1
}

cat <<'EOF' >/etc/systemd/system/pretix-web.service
[Unit]
Description=pretix web service (gunicorn)
Documentation=https://docs.pretix.eu/self-hosting/installation/manual_smallscale/
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target
Requires=postgresql.service redis-server.service

[Service]
User=pretix
Group=pretix
Environment="VIRTUAL_ENV=/var/pretix/venv"
Environment="PATH=/var/pretix/venv/bin:/usr/local/bin:/usr/bin:/bin"
ExecStart=/var/pretix/venv/bin/gunicorn pretix.wsgi --name pretix --workers 3 --max-requests 1200 --max-requests-jitter 50 --log-level=info --bind=127.0.0.1:8345
WorkingDirectory=/var/pretix
Restart=on-failure
RestartSec=5
SyslogIdentifier=pretix-web
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/pretix

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/pretix-worker.service
[Unit]
Description=pretix background worker (celery)
Documentation=https://docs.pretix.eu/self-hosting/installation/manual_smallscale/
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target
Requires=postgresql.service redis-server.service

[Service]
User=pretix
Group=pretix
Environment="VIRTUAL_ENV=/var/pretix/venv"
Environment="PATH=/var/pretix/venv/bin:/usr/local/bin:/usr/bin:/bin"
ExecStart=/var/pretix/venv/bin/celery -A pretix.celery_app worker -l info
WorkingDirectory=/var/pretix
Restart=on-failure
RestartSec=5
SyslogIdentifier=pretix-worker
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/pretix

[Install]
WantedBy=multi-user.target
EOF

# Docs: a cronjob running `runperiodic` as the pretix user (cron.d format
# carries the user column).
cat <<'EOF' >/etc/cron.d/pretix
15,45 * * * * pretix export PATH=/var/pretix/venv/bin:$PATH && cd /var/pretix && /var/pretix/venv/bin/python -m pretix runperiodic
EOF
chmod 0644 /etc/cron.d/pretix

# nginx in front of gunicorn per the docs example, adapted to this
# container: plain HTTP on 8000 (put an HTTPS reverse proxy with a real
# certificate in front beyond a trusted LAN; pretix must not be exposed
# without TLS). /media/invoices and /media/cachedfiles stay denied and
# /static is served from the discovered static.dist directory.
cat <<EOF >/etc/nginx/sites-available/pretix
server {
    listen 8000;
    server_name _;

    client_max_body_size 100m;

    location / {
        proxy_pass http://127.0.0.1:8345;
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location /media/ {
        alias /var/pretix/data/media/;
        expires 7d;
        access_log off;
    }

    location ^~ /media/cachedfiles {
        deny all;
        return 404;
    }
    location ^~ /media/invoices {
        deny all;
        return 404;
    }

    location = /static/staticfiles.json {
        deny all;
        return 404;
    }
    location = /static/CACHE/manifest.json {
        deny all;
        return 404;
    }
    location /static/ {
        alias ${STATIC_DIST}/;
        access_log off;
        expires 365d;
        add_header Cache-Control "public";
    }
}
EOF
rm -f /etc/nginx/sites-enabled/default
nginx_enable_site pretix
msg_ok "Created Services"

msg_info "Starting Services"
$STD systemctl daemon-reload
$STD systemctl enable -q --now redis-server postgresql cron pretix-web pretix-worker nginx
# Bounded probe of upstream's own /healthcheck/ endpoint (tests database,
# cache and redis) through nginx on loopback. Fail loudly instead of
# reporting a broken container as success; the version marker below is
# written only after this probe passes.
health_ready=0
for _ in $(seq 1 60); do
  if curl -fsS --max-time 5 http://127.0.0.1:8000/healthcheck/ >/dev/null 2>&1; then
    health_ready=1
    break
  fi
  sleep 2
done
if [[ "${health_ready}" != "1" ]]; then
  msg_error "pretix did not answer on /healthcheck/ via nginx port 8000 (check: journalctl -u pretix-web -u pretix-worker -n 50)"
  exit 1
fi
printf '%s\n' "${PRETIX_VERSION}" >"${PRETIX_HOME}/VERSION"
chown pretix:pretix "${PRETIX_HOME}/VERSION"
echo "${PRETIX_VERSION}" >"${HOME:-/root}/.pretix"
if type cache_installed_version >/dev/null 2>&1; then
  cache_installed_version "pretix" "${PRETIX_VERSION}"
fi
msg_ok "Started pretix ${PRETIX_VERSION}"

motd_ssh
customize
cleanup_lxc
