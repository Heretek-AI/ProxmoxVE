#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rr-/szurubooru

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no release assets or checksums (Docker images only), so
# the install is pinned to an exact master commit. Updating later re-resolves
# the same pinned commit; bump SZURUBOORU_COMMIT in both scripts to move
# existing containers. The newest git tag (2.5, 2021-06-05) predates years of
# fixes and is deliberately not used.
SZURUBOORU_COMMIT="2c4686b81c0787aa5bb6666e4fd3886a89af8705"
SZURUBOORU_VERSION="2c4686b8"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  git \
  libavif-dev \
  libheif-dev \
  nginx \
  openssl
msg_ok "Installed Dependencies"

# szurubooru's server imports the stdlib `cgi` module (removed in Python
# 3.13), so it must run on Python 3.12. Postgres 17 is the current upstream
# database (upstream's Docker stack uses postgres:11-alpine, which no server
# still ships; 17 is verified against the pinned commit's Alembic migrations).
PYTHON_VERSION="3.12" setup_uv
PG_VERSION="17" setup_postgresql
PG_DB_NAME="szurubooru" PG_DB_USER="szurubooru" setup_postgresql_db

mkdir -p /opt /var/lib/szurubooru/data /var/lib/szurubooru/client
id szurubooru &>/dev/null || useradd -r -M -d /var/lib/szurubooru -s /usr/sbin/nologin szurubooru
# The service account owns only its data/home directories: uploads, thumbnails
# and avatars go to data/, and HOME=/var/lib/szurubooru (tools cache under
# .cache/). Code under /opt stays root-owned.
mkdir -p /var/lib/szurubooru/.cache
chown szurubooru:szurubooru /var/lib/szurubooru /var/lib/szurubooru/data /var/lib/szurubooru/.cache
chmod 0755 /var/lib/szurubooru
# Root owns the code tree and the uv-managed Python. The service account must
# never be able to replace code the root-run updater executes/trusts, so only
# the data directory is service-writable. uv installs CPython under the
# invoking user (~/.local/share/uv/python), so pin a shared, world-readable
# location the service user can execute.
export UV_PYTHON_INSTALL_DIR="/opt/uv-python"
mkdir -p "$UV_PYTHON_INSTALL_DIR"
chmod 0755 "$UV_PYTHON_INSTALL_DIR"
$STD uv python install 3.12
chown -R root:root /opt/uv-python
chmod -R a+rX /opt/uv-python

msg_info "Cloning szurubooru ${SZURUBOORU_VERSION}"
$STD git clone --depth 1 https://github.com/rr-/szurubooru.git /opt/szurubooru
cd /opt/szurubooru || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${SZURUBOORU_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned szurubooru commit ${SZURUBOORU_COMMIT}!"
  exit 1
fi
msg_ok "Cloning szurubooru ${SZURUBOORU_VERSION}"

msg_info "Installing szurubooru Server (Python 3.12)"
cd /opt/szurubooru/server || exit
$STD uv venv --clear --python 3.12 .venv
$STD .venv/bin/python -m ensurepip --upgrade
$STD .venv/bin/python -m pip install --upgrade pip
$STD .venv/bin/python -m pip install -r requirements.txt waitress 'psycopg[binary]'
msg_ok "Installing szurubooru Server (Python 3.12)"

NODE_VERSION="22" setup_nodejs

msg_info "Building szurubooru Client"
cd /opt/szurubooru/client || exit
$STD npm install --ignore-scripts --no-audit --no-fund
# Upstream's Docker client build runs: BASE_URL="__BASEURL__" node build.js
# --gzip. The baked "__BASEURL__" placeholder is replaced with "/" afterwards
# by the client start script (sed on index.htm + manifest.json); this native
# install folds that two-step into the build, so only "/" is baked in.
$STD env BASE_URL="/" BUILD_INFO="latest" node build.js --gzip
mkdir -p /var/lib/szurubooru/client
cp -r public/. /var/lib/szurubooru/client/
msg_ok "Building szurubooru Client"

msg_info "Configuring szurubooru"
APP_SECRET="$(openssl rand -hex 32)"
get_lxc_ip
URL_HOST="${LOCAL_IP}"
if [[ "${LOCAL_IP}" == *:* ]]; then
  URL_HOST="[${LOCAL_IP}]"
fi
# Native (non-Docker) config: config.py only injects debug/show_sql/data_url/
# data_dir/database from the environment when it detects a container; outside
# Docker every one of those keys must be present in config.yaml or startup
# fails with a KeyError. The container's own environment here already has no
# POSTGRES_* driver vars set, and Docker-detection via /container would inject
# the Docker /data tree instead of the on-disk layout below, so the explicit
# YAML values are the single source of truth.
cat <<EOF >/opt/szurubooru/server/config.yaml
debug: false
show_sql: false
secret: ${APP_SECRET}
data_url: /data/
data_dir: /var/lib/szurubooru/data
domain: http://${URL_HOST}:8080
database: postgresql://${PG_DB_USER}:${PG_DB_PASS}@127.0.0.1:5432/${PG_DB_NAME}
EOF
# Root-owned but group-readable by the service account: the daemon reads the
# secret and database URL at startup but must never rewrite them.
chown root:szurubooru /opt/szurubooru/server/config.yaml
chmod 0640 /opt/szurubooru/server/config.yaml
cat <<EOF >/etc/szurubooru.env
POSTGRES_HOST=127.0.0.1
POSTGRES_PORT=5432
POSTGRES_USER=${PG_DB_USER}
POSTGRES_PASSWORD=${PG_DB_PASS}
POSTGRES_DB=${PG_DB_NAME}
EOF
chmod 0600 /etc/szurubooru.env
msg_ok "Configured szurubooru"

msg_info "Running Database Migrations"
cd /opt/szurubooru/server || exit
$STD .venv/bin/alembic upgrade head
printf '%s\n' "${SZURUBOORU_COMMIT}" >/opt/szurubooru/.installed-commit
msg_ok "Running Database Migrations"

msg_info "Creating szurubooru Services"
cat <<'EOF' >/etc/systemd/system/szurubooru.service
[Unit]
Description=szurubooru API Server
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=szurubooru
Group=szurubooru
Environment=HOME=/var/lib/szurubooru
WorkingDirectory=/opt/szurubooru/server
EnvironmentFile=/etc/szurubooru.env
ExecStartPre=/opt/szurubooru/server/.venv/bin/alembic upgrade head
ExecStart=/opt/szurubooru/server/.venv/bin/waitress-serve --listen=127.0.0.1:6666 --threads=4 szurubooru.facade:app
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/lib/szurubooru/data /var/lib/szurubooru/.cache

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/nginx/sites-available/szurubooru.conf
server {
    listen 8080 default_server;
    listen [::]:8080 default_server;
    server_name _;

    client_max_body_size 1024m;

    location ~ ^/api$ {
        return 302 /api/;
    }

    location ~ ^/api/(.*)$ {
        tcp_nodelay on;

        add_header 'Access-Control-Allow-Origin' '*';
        if ($request_method = 'OPTIONS') {
            add_header 'Access-Control-Allow-Methods' 'GET, POST, PUT, DELETE, OPTIONS';
            add_header 'Access-Control-Allow-Headers' 'Authorization, Content-Type';
            return 200;
        }

        gzip on;
        gzip_comp_level 3;
        gzip_min_length 20;
        gzip_proxied expired no-cache no-store private auth;
        gzip_types text/plain application/json;

        if ($request_uri ~* "/api/(.*)") {
            proxy_pass http://127.0.0.1:6666/$1;
        }

        error_page 500 502 503 504 @badproxy;
    }

    location /data/ {
        rewrite ^/data/(.*) /$1 break;
        root /var/lib/szurubooru/data;

        sendfile on;
        tcp_nopush on;
        tcp_nodelay on;

        error_page 403 @unauthorized;
        error_page 404 @notfound;
    }

    location / {
        root /var/lib/szurubooru/client;
        try_files $uri /index.htm;

        sendfile on;
        tcp_nopush on;
        tcp_nodelay on;

        gzip_static on;
        gzip_proxied expired no-cache no-store private auth;
    }

    location @unauthorized {
        return 403 "Unauthorized";
        default_type text/plain;
    }

    location @notfound {
        return 404 "Not Found";
        default_type text/plain;
    }

    location @badproxy {
        return 502 "Failed to connect to szurubooru REST API";
        default_type text/plain;
    }
}
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now szurubooru.service
nginx_enable_site szurubooru.conf
msg_ok "Created szurubooru Services"

motd_ssh
customize
cleanup_lxc
