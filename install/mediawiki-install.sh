#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mediawiki.org/wiki/MediaWiki

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned official LTS release tarball from releases.wikimedia.org.
# 1.43 is the upstream long-term-support series (re-verified 2026-12-15
# against https://www.mediawiki.org/wiki/Version_lifecycle and the
# release listing at https://releases.wikimedia.org/mediawiki/1.43/):
# 1.44 is obsolete, 1.45/1.46 are legacy stable, 1.47 is current
# stable. The LTS series receives security patches longest, so the
# installer pins its newest patch and verifies the tarball against
# the SHA-256 computed from the official download; upstream publishes
# a detached signature (.sig) but no checksum sidecar.
MEDIAWIKI_VERSION="1.43.13"
MEDIAWIKI_SHA256="510eb7eff58edb5f785818d2cff994bd8e0ea6a1df8c04e5848d6c1012323e38"
MEDIAWIKI_SERIES="${MEDIAWIKI_VERSION%.*}"
MEDIAWIKI_DIR="/opt/mediawiki"
export PHP_VERSION="8.4"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  nginx
msg_ok "Installed Dependencies"

# MediaWiki 1.43 requires PHP >= 8.1; setup_php's base module set
# (curl, dom, gd, intl, mbstring, xml, zip, mysql) covers every
# ext-* requirement in the release's composer.json (fileinfo, iconv,
# ctype and calendar are php-common built-ins).
PHP_FPM="YES" setup_php
setup_mariadb
MARIADB_DB_NAME="mediawiki" MARIADB_DB_USER="mediawiki" \
  MARIADB_DB_CREDS_FILE="$HOME/mediawiki_db.creds" setup_mariadb_db

msg_info "Installing MediaWiki ${MEDIAWIKI_VERSION}"
MEDIAWIKI_TARBALL="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  "https://releases.wikimedia.org/mediawiki/${MEDIAWIKI_SERIES}/mediawiki-${MEDIAWIKI_VERSION}.tar.gz" \
  -o "$MEDIAWIKI_TARBALL"
echo "${MEDIAWIKI_SHA256}  ${MEDIAWIKI_TARBALL}" | sha256sum -c - >/dev/null || {
  msg_error "Checksum verification failed for MediaWiki ${MEDIAWIKI_VERSION} download"
  rm -f "$MEDIAWIKI_TARBALL"
  exit 1
}
mkdir -p "$MEDIAWIKI_DIR"
tar --no-same-owner -xzf "$MEDIAWIKI_TARBALL" -C "$MEDIAWIKI_DIR" --strip-components=1
rm -f "$MEDIAWIKI_TARBALL"
msg_ok "Installed MediaWiki ${MEDIAWIKI_VERSION}"

msg_info "Configuring MediaWiki"
# Unattended upstream install (maintenance/install.php): passwords go
# through --dbpassfile/--passfile (mode 0600 temp files, removed
# below) so no secret lands on the command line. The installer runs
# as the OS root user so the default install DB user (root) connects
# over the MariaDB unix socket; operational DB access uses the
# mediawiki user whose generated password is alphanumeric by
# construction (setup_mariadb_db).
LOCAL_IP="${LOCAL_IP:-$(hostname -I | awk '{print $1}')}"
MEDIAWIKI_ADMIN_PASSWORD="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 20)"
[[ -n "$MEDIAWIKI_ADMIN_PASSWORD" ]] || {
  msg_error "Failed to generate the MediaWiki admin password"
  exit 1
}
mediawiki_secret_dir="$(mktemp -d)"
chmod 0700 "$mediawiki_secret_dir"
printf '%s' "$MARIADB_DB_PASS" >"${mediawiki_secret_dir}/dbpass"
printf '%s' "$MEDIAWIKI_ADMIN_PASSWORD" >"${mediawiki_secret_dir}/adminpass"
chmod 0600 "${mediawiki_secret_dir}/dbpass" "${mediawiki_secret_dir}/adminpass"
$STD php "${MEDIAWIKI_DIR}/maintenance/run.php" install.php \
  --confpath "$MEDIAWIKI_DIR" \
  --dbtype mysql \
  --dbserver localhost \
  --dbname "$MARIADB_DB_NAME" \
  --dbuser "$MARIADB_DB_USER" \
  --dbpassfile "${mediawiki_secret_dir}/dbpass" \
  --installdbuser root \
  --server "http://${LOCAL_IP}" \
  --scriptpath "" \
  --lang en \
  --passfile "${mediawiki_secret_dir}/adminpass" \
  "Wiki" "Admin" || {
    rm -rf "$mediawiki_secret_dir"
    msg_error "MediaWiki unattended installation failed (see output above)"
    exit 1
  }
rm -rf "$mediawiki_secret_dir"
if [[ ! -f "${MEDIAWIKI_DIR}/LocalSettings.php" ]]; then
  msg_error "MediaWiki installer did not write LocalSettings.php"
  exit 1
fi

# Operator settings appended to the installer-generated file: uploads
# enabled (images/ stays www-data-writable below). The installer has
# already written $wgServer from the install-time IP and
# $wgScriptPath = "" for the web-root layout; adjust $wgServer in
# LocalSettings.php if the wiki is reached by a different hostname.
cat >>"${MEDIAWIKI_DIR}/LocalSettings.php" <<'EOF'

## Added by the Heretek installer
$wgEnableUploads = true;
EOF

mkdir -p "${MEDIAWIKI_DIR}/images" "${MEDIAWIKI_DIR}/cache"
chown -R www-data:www-data "$MEDIAWIKI_DIR"
chown root:www-data "${MEDIAWIKI_DIR}/LocalSettings.php"
chmod 0640 "${MEDIAWIKI_DIR}/LocalSettings.php"
msg_ok "Configured MediaWiki"

# Root-owned home for the updater's pending marker (ct/mediawiki.sh);
# never inside the www-data-writable tree.
mkdir -p /etc/mediawiki
chmod 0755 /etc/mediawiki

msg_info "Configuring Nginx"
PHP_SOCK=$(get_php_fpm_socket)
cat <<EOF >/etc/nginx/sites-available/mediawiki
server {
    listen 80 default_server;
    server_name _;
    root ${MEDIAWIKI_DIR};
    index index.php;
    client_max_body_size 128m;

    # MediaWiki internals are included server-side only; deny them at
    # the web layer before any PHP location can execute a direct hit.
    location ~ ^/(includes|maintenance|mw-config|cache|tests|docs)/ {
        return 404;
    }
    location = /LocalSettings.php {
        return 404;
    }
    location ~ /\.(?!well-known).* {
        return 404;
    }

    # REST entry point takes its route as PATH_INFO (/rest.php/v1/...).
    location ~ ^/rest\.php(/.*)?\$ {
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_split_path_info ^(/rest\.php)(/.*)\$;
        fastcgi_index rest.php;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$fastcgi_path_info;
        include fastcgi_params;
    }

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        try_files \$uri =404;
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$fastcgi_path_info;
        include fastcgi_params;
    }
}
EOF
nginx_enable_site mediawiki
$STD systemctl enable --now "php${PHP_VERSION}-fpm"
msg_ok "Configured Nginx"

msg_info "Setting Up Job Queue Cron"
cat <<'EOF' >/etc/cron.d/mediawiki
# MediaWiki job queue: run pending jobs every minute (upstream-recommended)
* * * * * www-data /usr/bin/php /opt/mediawiki/maintenance/run.php runJobs.php --maxjobs=10 >/dev/null 2>&1
EOF
chmod 0644 /etc/cron.d/mediawiki
msg_ok "Set Up Job Queue Cron"

msg_info "Saving Credentials"
install -m 600 /dev/null /root/mediawiki.creds
cat <<EOF >/root/mediawiki.creds
MediaWiki Credentials
URL: http://${LOCAL_IP}/
Admin username: Admin
Admin password: ${MEDIAWIKI_ADMIN_PASSWORD}
Database: ${MARIADB_DB_NAME} (user ${MARIADB_DB_USER}; generated password in /root/mediawiki_db.creds and in LocalSettings.php)
Change the admin password immediately after your first login (Special:ChangePassword).
EOF
chmod 600 /root/mediawiki.creds
unset MEDIAWIKI_ADMIN_PASSWORD MARIADB_DB_PASS
msg_ok "Saved Credentials"

# nginx_enable_site reloads nginx, but a first start can still race
# PHP-FPM socket creation. Wait (bounded by an overall deadline, each
# probe by its own timeouts) until the wiki main page answers before
# claiming success. The probe is scheme-less: curl defaults to HTTP
# for a bare host, and MediaWiki serves plain HTTP on port 80 here.
msg_info "Waiting for MediaWiki HTTP server"
mediawiki_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsSL --connect-timeout 2 --max-time 5 127.0.0.1/ 2>/dev/null | grep -q "MediaWiki"; then
    mediawiki_ready=1
    break
  fi
  sleep 3
done
if [[ "$mediawiki_ready" != "1" ]]; then
  msg_error "MediaWiki did not become ready on port 80 (check: journalctl -u nginx -u php${PHP_VERSION}-fpm -n 50)"
  exit 1
fi
msg_ok "MediaWiki is ready"

motd_ssh
customize
cleanup_lxc
