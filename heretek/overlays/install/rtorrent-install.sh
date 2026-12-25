#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rakshasa/rtorrent | https://github.com/Novik/ruTorrent

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned ruTorrent release. Debian trixie ships rtorrent 0.9.8-1.1 (built
# with xmlrpc-c, so SCGI on 127.0.0.1:5000 works out of the box; the
# package ships no systemd unit, so the unit below is ours). ruTorrent
# publishes no checksum asset for its source tarball, so the SHA256 of
# the v5.3.29 tag tarball is pinned here and recorded in ~/.rtorrent-pin
# for the /usr/bin/update flow in ct/rtorrent.sh; keep the two in sync
# when bumping. v5.3.29 is the latest upstream release at time of
# writing and supports the rtorrent 0.9.8 baseline.
RUTORRENT_VERSION="v5.3.29"
RUTORRENT_PIN_SHA256="b857f6a1628e18081e91792af662fa543579242d24d4a0f1a79af9ecb1c6b7bd"
RTORRENT_USER="rtorrent"
RTORRENT_HOME="/home/${RTORRENT_USER}"

msg_info "Creating ${RTORRENT_USER} user"
if ! getent group "${RTORRENT_USER}" >/dev/null; then
  $STD groupadd --system "${RTORRENT_USER}"
fi
if ! id "${RTORRENT_USER}" >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "${RTORRENT_HOME}" --shell /usr/sbin/nologin -g "${RTORRENT_USER}" "${RTORRENT_USER}"
fi
msg_ok "Created ${RTORRENT_USER} user"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  apache2 \
  apache2-utils \
  ca-certificates \
  curl \
  gzip \
  libapache2-mod-php \
  php \
  php-curl \
  php-mbstring \
  php-xml \
  php-zip \
  rtorrent
msg_ok "Installed Dependencies"

msg_info "Downloading ruTorrent ${RUTORRENT_VERSION}"
WORKDIR="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, and a bare trap would replace it. Every fallible step below
# cleans WORKDIR up in its own failure branch instead.
if ! curl -fsSL --proto '=https' --proto-redir '=https' -o "${WORKDIR}/ruTorrent-${RUTORRENT_VERSION}.tar.gz" "https://github.com/Novik/ruTorrent/archive/refs/tags/${RUTORRENT_VERSION}.tar.gz"; then
  msg_error "Download of ruTorrent ${RUTORRENT_VERSION} failed - refusing to install"
  rm -rf "${WORKDIR:-}"
  exit 1
fi
msg_ok "Downloaded ruTorrent ${RUTORRENT_VERSION}"

msg_info "Verifying ruTorrent SHA256 checksum"
ACTUAL_SHA256="$(sha256sum "${WORKDIR}/ruTorrent-${RUTORRENT_VERSION}.tar.gz" | awk '{print $1}')"
if [[ -z "${ACTUAL_SHA256}" || "${ACTUAL_SHA256}" != "${RUTORRENT_PIN_SHA256}" ]]; then
  msg_error "SHA256 mismatch for ruTorrent ${RUTORRENT_VERSION} tarball - refusing to install"
  rm -rf "${WORKDIR:-}"
  exit 1
fi
msg_ok "Verified ruTorrent SHA256 checksum"

msg_info "Installing ruTorrent"
mkdir -p "${RTORRENT_HOME}/watch" "${RTORRENT_HOME}/session" /downloads /var/lib/rutorrent
if ! tar -xzf "${WORKDIR}/ruTorrent-${RUTORRENT_VERSION}.tar.gz" -C /var/www; then
  msg_error "Failed to unpack ruTorrent ${RUTORRENT_VERSION} - refusing to install"
  rm -rf "${WORKDIR:-}"
  exit 1
fi
rm -rf "${WORKDIR}"
if [[ -d /var/www/rutorrent ]]; then
  # Re-install over an existing tree: keep the operator's config and
  # share data; the fresh tree from the tarball replaces the rest.
  cp -a /var/www/ruTorrent-${RUTORRENT_VERSION#v}/. /var/www/rutorrent/
  rm -rf "/var/www/ruTorrent-${RUTORRENT_VERSION#v}"
else
  mv "/var/www/ruTorrent-${RUTORRENT_VERSION#v}" /var/www/rutorrent
fi
msg_ok "Installed ruTorrent ${RUTORRENT_VERSION}"

# ruTorrent configuration. The stock conf/config.php ends by loading an
# optional conf/config.local.php, so operator overrides live there and
# survive reinstalls (the /usr/bin/update flow preserves it too). The
# profile/share path is moved OUTSIDE the document root as upstream's
# README recommends, and the SCGI endpoint stays on loopback where the
# Apache basic-auth boundary below protects the whole UI + RPC surface.
msg_info "Configuring ruTorrent"
if [[ ! -e /var/www/rutorrent/conf/config.local.php ]]; then
  cat >/var/www/rutorrent/conf/config.local.php <<'EOF'
<?php
$scgi_host = "127.0.0.1";
$scgi_port = 5000;
$profilePath = "/var/lib/rutorrent";
$topDirectory = "/downloads/";
$localHostedMode = true;
EOF
  chmod 0640 /var/www/rutorrent/conf/config.local.php
fi
mkdir -p /var/lib/rutorrent
if [[ ! -d /var/www/rutorrent/share ]]; then
  mkdir -p /var/www/rutorrent/share
fi
# Deny direct web access to share/, conf/ and tests/ (defense in depth on
# top of the profile path outside the docroot; Apache would otherwise
# honour the shipped .htaccess files, nginx/lighttpd would not).
for deny_dir in share conf tests; do
  if [[ -d "/var/www/rutorrent/${deny_dir}" && ! -e "/var/www/rutorrent/${deny_dir}/.htaccess" ]]; then
    printf 'Require all denied\n' >"/var/www/rutorrent/${deny_dir}/.htaccess"
  fi
done
# ruTorrent runs as www-data (web tree + its profile dir), but the
# rtorrent service itself must own /downloads and its home: with the
# 0755 directories below it could not write downloads, session or logs
# as mere group member. Same scheme as the updater in ct/rtorrent.sh.
chown -R www-data:rtorrent /var/www/rutorrent /var/lib/rutorrent
chown -R rtorrent:rtorrent /downloads "${RTORRENT_HOME}"
chmod 0755 /var/www/rutorrent
printf '%s\n' "${RUTORRENT_VERSION}" >"${HOME}/.rtorrent"
printf '%s\n' "${RUTORRENT_PIN_SHA256}" >"${HOME}/.rtorrent-pin"
msg_ok "Configured ruTorrent"

msg_info "Configuring rTorrent"
if [[ ! -e "${RTORRENT_HOME}/.rtorrent.rc" ]]; then
  cat >"${RTORRENT_HOME}/.rtorrent.rc" <<'EOF'
# rTorrent configuration for the ProxmoxVE LXC (Debian rtorrent 0.9.8).
# Command reference: https://rtorrent-docs.readthedocs.io/en/latest/cmd-ref.html
# Command names are the rTorrent 0.9.8 forms (Debian trixie ships
# 0.9.8-1.1): network.port_random / network.scgi.open_port /
# log.open_file (log name + path); the *.open_random.set /
# *.open_port.set / log.open_file.flush spellings do not exist there
# and rTorrent would reject the rc at startup.
system.daemon.set = true
directory.default.set = /downloads/
session.path.set = /home/rtorrent/session/
network.port_range.set = 50000-50000
network.port_random.set = no
dht.mode.set = auto
dht.port.set = 6881
network.http.ssl_verify_peer.set = 1
network.http.ssl_verify_host.set = 1
# SCGI control socket for ruTorrent. Loopback only: the web UI (and its
# Apache basic-auth boundary) is the only intended path to this RPC API.
network.scgi.open_port = 127.0.0.1:5000
schedule2 = watch_directory,5,5,load.start=/home/rtorrent/watch/*.torrent
log.open_file = "rtorrent", /home/rtorrent/rtorrent.log
EOF
  chown "${RTORRENT_USER}:${RTORRENT_USER}" "${RTORRENT_HOME}/.rtorrent.rc"
  chmod 0644 "${RTORRENT_HOME}/.rtorrent.rc"
fi
msg_ok "Configured rTorrent"

msg_info "Creating rTorrent Service"
cat <<'EOF' >/etc/systemd/system/rtorrent.service
[Unit]
Description=rTorrent BitTorrent client
Documentation=https://github.com/rakshasa/rtorrent/wiki
After=network.target
Wants=network.target

[Service]
Type=simple
User=rtorrent
Group=rtorrent
WorkingDirectory=/home/rtorrent
ExecStart=/usr/bin/rtorrent
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/downloads /home/rtorrent

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created rTorrent Service"

# Reinstalls must not silently rotate credentials: only generate a
# password when no htpasswd file exists yet.
msg_info "Configuring Apache authentication"
RTORRENT_PASSWORD=""
if [[ ! -f /etc/apache2/.htpasswd-rutorrent ]]; then
  RTORRENT_PASSWORD="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9')"
  if [[ -z "${RTORRENT_PASSWORD}" ]]; then
    msg_error "Failed to generate a ruTorrent password - refusing to expose an unauthenticated UI"
    exit 1
  fi
  # Stage BOTH credential artifacts in 0600 mktemp files on their
  # destination filesystems, validate them, and only then publish -
  # creds first, hash second. Publishing the hash first left a valid
  # .htpasswd-rutorrent with no saved password if the later creds
  # write failed, and the existence check above then skipped auth
  # setup on retry (the password was lost). Staged-then-moved also
  # keeps a failure from leaving an incomplete final file that would
  # make a rerun skip setup, and neither secret is ever briefly
  # world-readable under the default umask. Existing credentials are
  # preserved: this whole block runs only when no htpasswd exists.
  creds_tmp="$(mktemp "${HOME}/rtorrent.creds.XXXXXX")"
  chmod 0600 "${creds_tmp}"
  if ! printf 'rtorrent (ruTorrent web UI):\n  username: admin\n  password: %s\n' "${RTORRENT_PASSWORD}" >"${creds_tmp}" ||
    [[ ! -s "${creds_tmp}" ]] ||
    ! grep -q "^  password: ${RTORRENT_PASSWORD}\$" "${creds_tmp}"; then
    msg_error "Failed to stage the ruTorrent credentials file - refusing to expose an unauthenticated UI"
    rm -f "${creds_tmp}"
    exit 1
  fi
  if ! mv "${creds_tmp}" "${HOME}/rtorrent.creds"; then
    msg_error "Failed to publish the ruTorrent credentials file - refusing to expose an unauthenticated UI"
    rm -f "${creds_tmp}"
    exit 1
  fi
  chmod 0600 "${HOME}/rtorrent.creds"
  htpasswd_tmp="$(mktemp /etc/apache2/.htpasswd-rutorrent.XXXXXX)"
  if ! htpasswd -nb admin "${RTORRENT_PASSWORD}" >"${htpasswd_tmp}" ||
    [[ ! -s "${htpasswd_tmp}" ]] ||
    ! grep -q '^admin:' "${htpasswd_tmp}"; then
    msg_error "Failed to create the ruTorrent password file - refusing to expose an unauthenticated UI"
    rm -f "${htpasswd_tmp}"
    exit 1
  fi
  chgrp www-data "${htpasswd_tmp}"
  chmod 0640 "${htpasswd_tmp}"
  if ! mv "${htpasswd_tmp}" /etc/apache2/.htpasswd-rutorrent; then
    msg_error "Failed to publish the ruTorrent password file - refusing to expose an unauthenticated UI"
    rm -f "${htpasswd_tmp}"
    exit 1
  fi
fi
msg_ok "Configured Apache authentication"

msg_info "Creating Apache VirtualHost"
# Note: no SCGIMount / mod_proxy_scgi here. ruTorrent's PHP speaks SCGI
# directly to 127.0.0.1:5000 from the www-data user (same host), so the
# whole UI + RPC surface sits behind this one basic-auth boundary. A
# /RPC2 proxy mount would need its own auth or it would expose the full
# rTorrent RPC API unauthenticated.
cat <<'EOF' >/etc/apache2/sites-available/rutorrent.conf
<VirtualHost *:80>
    ServerName rtorrent
    DocumentRoot /var/www/rutorrent

    <Directory /var/www/rutorrent>
        Options -Indexes
        AllowOverride All
        Require valid-user
        AuthType Basic
        AuthName "rTorrent ruTorrent"
        AuthUserFile /etc/apache2/.htpasswd-rutorrent
    </Directory>

    # Defense in depth: keep share/, conf/ and tests/ unreachable even
    # if a stray .htaccess or tree replacement drops the shipped denies.
    <DirectoryMatch "^/var/www/rutorrent/(share|conf|tests)(/|$)">
        Require all denied
    </DirectoryMatch>

    ErrorLog ${APACHE_LOG_DIR}/rutorrent-error.log
    CustomLog ${APACHE_LOG_DIR}/rutorrent-access.log combined
</VirtualHost>
EOF
$STD a2dissite 000-default.conf >/dev/null 2>&1 || true
$STD a2ensite rutorrent >/dev/null
$STD a2enmod php8.4 >/dev/null 2>&1 || $STD a2enmod php >/dev/null 2>&1 || true
if ! apachectl configtest >/dev/null 2>&1; then
  msg_error "Apache configuration test failed after installing the ruTorrent vhost - refusing to enable it"
  exit 1
fi
msg_ok "Created Apache VirtualHost"

msg_info "Enabling Services"
# apache2 was already started by its package install (before the
# vhost/PHP changes above), so enable --now would leave it serving
# the default site; restart it to load the ruTorrent configuration.
$STD systemctl enable -q --now rtorrent
$STD systemctl enable -q apache2
$STD systemctl restart apache2
msg_ok "Enabled Services"

motd_ssh
customize
cleanup_lxc
