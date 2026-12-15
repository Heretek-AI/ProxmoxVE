#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/error311/FileRise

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

# Upstream's native manual path (README "Manual install" + wiki
# "Installation & setup"), i.e. the stack inside the recommended Docker
# image without Docker: Apache serving the release ZIP's public/ folder
# with PHP as an Apache module, data in /var/www/{uploads,users,metadata}
# (the absolute defaults in config/config.php), no database. Debian 13
# ships PHP 8.4, above upstream's PHP 8.3+ requirement. Required
# extensions are json/curl/zip/openssl plus the Docker image's mbstring,
# gd and xml; on Debian, libapache2-mod-php provides php-json (and pulls
# opcache + libsodium), sodium/json need no separate package (verified
# against the trixie package index).
msg_info "Installing Dependencies"
$STD apt-get install -y \
  apache2 \
  libapache2-mod-php \
  php-curl \
  php-gd \
  php-mbstring \
  php-xml \
  php-zip \
  ca-certificates \
  curl \
  jq \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating FileRise Updater"
cat <<'EOF' >/usr/local/bin/filerise-update
#!/usr/bin/env bash
# Downloads the official FileRise release ZIP and its published
# .sha256 asset, verifies the digest, and installs it under
# /var/www/filerise. Mirrors upstream's scripts/update-filerise.sh
# semantics (preserve config/config.php, never touch the data dirs)
# adapted to this layout: data lives outside the app dir in
# /var/www/uploads|users|metadata, so the swap only replaces code.
# Usage: filerise-update [latest | vX.Y.Z]
set -euo pipefail

# Serialize updater invocations: two overlapping runs must not both read
# the installation state, stop Apache and swap the tree, leaving only one
# of the requested releases active while both report success. The lock is
# held (fd 9) until the process exits, including through cleanup.
command -v flock >/dev/null 2>&1 || {
  echo "ERROR: flock is required but not installed" >&2
  exit 1
}
mkdir -p /var/www
exec 9>/var/www/.filerise-update.lock
if ! flock -n 9; then
  echo "ERROR: another filerise-update is already running (lock /var/www/.filerise-update.lock)" >&2
  exit 1
fi

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/error311/FileRise/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/error311/FileRise/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid FileRise release tag: ${tag}" >&2
  exit 1
}

asset="FileRise-${tag}.zip"
base_url="https://github.com/error311/FileRise/releases/download/${tag}"
install_root="/var/www/filerise"
old_dir="/var/www/.filerise-old"

tmpdir="$(mktemp -d)"
staging=""
service_stopped=0
swapped=0
cleanup() {
  local rc=$?
  trap - EXIT
  rm -rf "${tmpdir}" 2>/dev/null || true
  [[ -n "${staging}" ]] && rm -rf "${staging}" 2>/dev/null || true
  # Roll back every failure after the working tree was swapped, not only
  # a failed Apache start: restore the previous code tree (whose config
  # and VERSION travel with it) before restarting whatever is live.
  if [[ "${rc}" -ne 0 && "${swapped}" -eq 1 && -d "${old_dir}" ]]; then
    echo "ERROR: update failed after the swap; restoring previous FileRise installation" >&2
    rm -rf "${install_root}.failed" 2>/dev/null || true
    if [[ -d "${install_root}" ]]; then
      mv "${install_root}" "${install_root}.failed" 2>/dev/null || true
    fi
    mv "${old_dir}" "${install_root}" 2>/dev/null || true
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start apache2 2>/dev/null || true
  fi
  exit "${rc}"
}
trap cleanup EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/${asset}.sha256" -o "${tmpdir}/${asset}.sha256"
# Verify against the digest published with the release itself; refuse to
# install unverified (the .sha256 file's first field is the zip digest).
expected="$(awk 'NR==1 { print $1 }' "${tmpdir}/${asset}.sha256")"
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no valid SHA-256 digest in ${asset}.sha256; refusing to install unverified" >&2
  exit 1
}
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

mkdir -p "${tmpdir}/extract"
unzip -q "${tmpdir}/${asset}" -d "${tmpdir}/extract"
stage_dir="${tmpdir}/extract"
if [[ ! -f "${stage_dir}/public/.htaccess" ]]; then
  # Defensive: tolerate a future ZIP that wraps files in a top folder.
  for candidate in "${tmpdir}"/extract/*/; do
    if [[ -f "${candidate}public/.htaccess" ]]; then
      stage_dir="${candidate}"
      break
    fi
  done
fi
[[ -f "${stage_dir}/public/.htaccess" && -f "${stage_dir}/config/config.php" && -f "${stage_dir}/public/index.html" ]] || {
  echo "ERROR: unexpected ${asset} layout (missing public/ or config/config.php)" >&2
  exit 1
}

# Preserve an operator-customized config exactly as upstream's updater does.
preserved_config="${tmpdir}/config.php.preserved"
have_config=0
if [[ -f "${install_root}/config/config.php" ]]; then
  cp -a "${install_root}/config/config.php" "${preserved_config}"
  have_config=1
fi

# Stage the new tree completely (code read-only for www-data, as in the
# Docker image) while the running service is untouched. Restore the
# preserved config INTO staging here, before the service is stopped, so
# the swapped tree is complete the moment it goes live and no
# post-swap step can strand the new code without its config.
staging="$(mktemp -d /var/www/.filerise-new.XXXXXX)"
cp -a "${stage_dir}/." "${staging}/"
find "${staging}" -type d -exec chmod 0755 {} +
find "${staging}" -type f -exec chmod 0644 {} +
chown -R root:root "${staging}"
if [[ "${have_config}" -eq 1 ]]; then
  mkdir -p "${staging}/config"
  install -m 0644 "${preserved_config}" "${staging}/config/config.php"
fi

# Swap only now; on failure after the stop, restore the previous code.
if systemctl is-active --quiet apache2 2>/dev/null; then
  service_stopped=1
  systemctl stop apache2
fi
rm -rf "${old_dir}"
if [[ -d "${install_root}" ]]; then
  mv "${install_root}" "${old_dir}"
fi
mv "${staging}" "${install_root}"
staging=""
swapped=1
if [[ "${have_config}" -eq 1 ]]; then
  install -m 0644 "${preserved_config}" "${install_root}/config/config.php"
fi
echo "${tag}" >"${install_root}/VERSION"
chmod 0644 "${install_root}/VERSION"

if [[ "${service_stopped}" -eq 1 ]]; then
  if ! systemctl start apache2 || ! systemctl is-active --quiet apache2; then
    echo "ERROR: Apache2 failed to start with ${tag}; restoring previous installation" >&2
    rm -rf "${install_root}.failed"
    mv "${install_root}" "${install_root}.failed"
    if [[ -d "${old_dir}" ]]; then
      mv "${old_dir}" "${install_root}"
      systemctl start apache2 2>/dev/null || true
    fi
    exit 1
  fi
  service_stopped=0
fi
swapped=0
rm -rf "${old_dir}"
echo "Installed FileRise ${tag}"
EOF
chmod +x /usr/local/bin/filerise-update
msg_ok "Created FileRise Updater"

msg_info "Creating Data Directories"
# Absolute defaults from config/config.php, outside the DocumentRoot.
# Only the FileRise service identity writes here (upstream requirement).
mkdir -p /var/www/uploads /var/www/users /var/www/metadata/log /var/www/sessions
chown -R www-data:www-data /var/www/uploads /var/www/users /var/www/metadata /var/www/sessions
chmod -R 0775 /var/www/uploads /var/www/users /var/www/metadata
chmod 0700 /var/www/sessions
msg_ok "Created Data Directories"

msg_info "Installing FileRise"
$STD /usr/local/bin/filerise-update "${var_filerise_version:-latest}"
msg_ok "Installed FileRise"

msg_info "Configuring PHP"
php_version="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')"
cat >/etc/php/"${php_version}"/apache2/conf.d/99-filerise.ini <<'EOF'
; FileRise tuning, adapted from upstream's custom-php.ini and its Docker
; upload limits (TOTAL_UPLOAD_SIZE defaults to 5G in config/config.php).
memory_limit = 512M
max_execution_time = 300
max_input_time = 300
realpath_cache_size = 4096k
realpath_cache_ttl = 600
upload_max_filesize = 5G
post_max_size = 5G
upload_tmp_dir = /tmp
opcache.enable = 1
opcache.enable_cli = 0
opcache.memory_consumption = 128
opcache.max_accelerated_files = 4000
opcache.revalidate_freq = 60
session.gc_maxlifetime = 1440
session.gc_probability = 1
session.gc_divisor = 100
session.save_path = "/var/www/sessions"
session.upload_progress.enabled = Off
display_errors = Off
log_errors = On
EOF
msg_ok "Configured PHP"

msg_info "Creating Apache2 Service Configuration"
cat <<'EOF' >/etc/apache2/sites-available/filerise.conf
<VirtualHost *:80>
    ServerName filerise
    ServerAdmin webmaster@localhost
    DocumentRoot /var/www/filerise/public
    TraceEnable off
    # Apache's default LimitRequestBody is 1 GiB, which would reject
    # uploads the PHP settings advertise (5G) with a 413 before PHP runs.
    # Allow at least the advertised post_max_size (0 = unlimited follows
    # PHP's own cap; 5G is the documented limit here).
    LimitRequestBody 5368709120

    <Directory /var/www/filerise/public>
        Options -Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    # Data must go through the API, never be served directly (upstream
    # requirement; the data dirs are outside the DocumentRoot anyway).
    <LocationMatch "^/(uploads|users|metadata)(/|$)">
        Require all denied
    </LocationMatch>

    ErrorLog /var/log/apache2/filerise_error.log
    CustomLog /var/log/apache2/filerise_access.log combined
</VirtualHost>
EOF
$STD a2ensite filerise.conf
$STD a2dissite 000-default.conf
$STD a2enmod "php${php_version}" rewrite headers expires deflate mime setenvif
if ! apache2ctl configtest >/dev/null 2>&1; then
  msg_error "Apache2 configuration test failed; check: apache2ctl configtest"
  exit 1
fi
msg_ok "Created Apache2 Service Configuration"

msg_info "Enabling Apache2 Service"
if systemctl is-active --quiet apache2; then
  $STD systemctl restart apache2
else
  $STD systemctl start apache2
fi
$STD systemctl enable apache2
if ! systemctl is-active --quiet apache2; then
  msg_error "Apache2 failed to start; check: journalctl -u apache2 -n 50 --no-pager"
  exit 1
fi
msg_ok "Enabled Apache2 Service"

motd_ssh
customize
cleanup_lxc
