#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://friendi.ca/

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

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  nginx
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.4-FPM"
# Friendica 2026.05 requires PHP 8.2-8.5 (composer.json "php"); its base
# module set (curl, dom, gd, gmp, intl, mbstring, xml, zip, mysql, ...)
# covers the installer's mandatory function checks. ext-sodium is a
# composer platform requirement and ships as php8.4-sodium on Debian 13.
export PHP_VERSION="8.4"
PHP_FPM="YES" PHP_MODULE="sodium" setup_php
msg_ok "Installed PHP"

msg_info "Enabling register_argc_argv for the CLI"
# Friendica's installer requires register_argc_argv=On for the worker;
# make it explicit for the CLI SAPI instead of trusting distro defaults.
mkdir -p /etc/php/8.4/cli/conf.d
printf 'register_argc_argv = On\n' >/etc/php/8.4/cli/conf.d/99-friendica.ini
msg_ok "Enabled register_argc_argv"

setup_mariadb
MARIADB_DB_NAME="friendica" MARIADB_DB_USER="friendica" setup_mariadb_db

msg_info "Creating Friendica Updater"
cat <<'EOF' >/usr/local/bin/friendica-update
#!/usr/bin/env bash
# Downloads the official Friendica release tarballs (core "full" archive
# with bundled vendor/, plus the addons archive) from files.friendi.ca,
# verifies their SHA-256 sums against the published .sum256 sidecars,
# and installs them under /opt/friendica (nginx + PHP-FPM webroot).
# GitHub releases for friendica/friendica carry no downloadable assets;
# files.friendi.ca is the canonical distribution point (see
# https://friendi.ca/resources/download-files/).
#
# An existing config/local.config.php and storage/ directory (if
# present) survive the swap untouched. After a swap that preserves a
# config, `bin/console.php postupdate` runs against MariaDB so the
# schema follows the new release; on a fresh install the config does
# not exist yet and postupdate is skipped (autoinstall creates it).
# Usage: friendica-update [latest | YYYY.MM | YYYY.MM-N]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Release tags look like 2026.05-1; the download redirect
  # (releases/latest -> .../tag/<tag>) is the reliable resolver when
  # the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/friendica/friendica/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^[0-9]{4}\.[0-9]{2}(-[0-9]+)?$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/friendica/friendica/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="${requested#v}"
fi
[[ "${tag}" =~ ^[0-9]{4}\.[0-9]{2}(-[0-9]+)?$ ]] || {
  echo "ERROR: invalid Friendica release: ${requested} (expected latest, YYYY.MM or YYYY.MM-N)" >&2
  exit 1
}
# files.friendi.ca names archives by release version without the git
# tag's hotfix suffix: tag 2026.05-1 -> friendica-full-2026.05.tar.gz.
file_version="$(printf '%s' "${tag}" | sed -E 's/-[0-9]+$//')"
[[ "${file_version}" =~ ^[0-9]{4}\.[0-9]{2}$ ]] || {
  echo "ERROR: cannot derive Friendica archive version from tag ${tag}" >&2
  exit 1
}

app_dir="/opt/friendica"
current=""
if [[ -f "${HOME}/.friendica" ]]; then
  current="$(tr -d '[:space:]' <"${HOME}/.friendica" || true)"
fi
current_version="$(printf '%s' "${current}" | sed -E 's/^v//; s/-[0-9]+$//')"
if [[ -n "${current_version}" && "${current_version}" == "${file_version}" &&
  -f "${app_dir}/index.php" ]]; then
  echo "Friendica ${file_version} is already installed; nothing to do"
  exit 0
fi

base_url="https://files.friendi.ca"
core_asset="friendica-full-${file_version}.tar.gz"
addons_asset="friendica-addons-${file_version}.tar.gz"

# Resolve the expected SHA-256 for an asset from its published .sum256
# sidecar. For releases whose canonical sums are recorded below, fall
# back to the recorded digest if the sidecar cannot be fetched; for any
# other release a missing sidecar fails closed instead of installing
# unverified.
expected_for() {
  local asset="$1" expected=""
  expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "${base_url}/${asset}.sum256" 2>/dev/null | awk 'NR == 1 { print $1 }' || true)"
  if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ ]]; then
    case "${asset}" in
      friendica-full-2026.05.tar.gz)
        expected="174704214e5af3be818d83cd8c7a04541fbbf06796649b42293f2f89665ddb36" ;;
      friendica-addons-2026.05.tar.gz)
        expected="67a30ace70a19e707b9e73dd76558f9b6a504f42eb4acff5c947c55f9b685e8f" ;;
    esac
  fi
  printf '%s' "${expected}"
}

core_expected="$(expected_for "${core_asset}")"
addons_expected="$(expected_for "${addons_asset}")"
[[ "${core_expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 sum published for ${core_asset}; refusing to install unverified" >&2
  exit 1
}
[[ "${addons_expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 sum published for ${addons_asset}; refusing to install unverified" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

for pair in "${core_asset}:${core_expected}" "${addons_asset}:${addons_expected}"; do
  asset="${pair%%:*}"
  expected="${pair##*:}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
    "${base_url}/${asset}" -o "${tmpdir}/${asset}"
  echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
    echo "ERROR: SHA-256 verification failed for ${asset}" >&2
    exit 1
  }
done

# Reject absolute or parent-traversing archive entries before anything
# is extracted to a staging tree the live swap will trust.
check_tarball() {
  local archive="$1"
  tar -tzf "${archive}" >"${tmpdir}/names.txt" || {
    echo "ERROR: cannot list ${archive} contents; refusing to deploy" >&2
    exit 1
  }
  if grep -Eq '^/|(^|/)\.\.(/|$)' "${tmpdir}/names.txt"; then
    echo "ERROR: ${archive} contains an absolute or parent-traversing path; refusing to deploy" >&2
    exit 1
  fi
}
check_tarball "${tmpdir}/${core_asset}"
check_tarball "${tmpdir}/${addons_asset}"

mkdir -p "${tmpdir}/extract"
tar -xzf "${tmpdir}/${core_asset}" -C "${tmpdir}/extract"
stage="${tmpdir}/extract/friendica-full-${file_version}"
[[ -f "${stage}/index.php" && -f "${stage}/bin/console.php" && -f "${stage}/VERSION" ]] || {
  echo "ERROR: extracted ${core_asset} is missing index.php/bin/console.php/VERSION; refusing to deploy" >&2
  exit 1
}

# The core "full" archive ships an empty addon/ directory; overlay the
# matching addons release onto it (upstream install instructions).
mkdir -p "${tmpdir}/addons"
tar -xzf "${tmpdir}/${addons_asset}" -C "${tmpdir}/addons"
[[ -d "${tmpdir}/addons/addon" ]] || {
  echo "ERROR: extracted ${addons_asset} has no addon/ directory; refusing to deploy" >&2
  exit 1
}
cp -a "${tmpdir}/addons/addon/." "${stage}/addon/"

# Download, verification and extraction are complete and the running
# services are untouched until here. Serialize concurrent updaters:
# .new/.old are shared paths, and without a lock a second run could
# delete the staging tree while the first is mid-swap. Hold an
# exclusive flock from before staging through swap cleanup; the lock
# is released automatically when this process exits.
parent="$(dirname "${app_dir}")"
exec 9>"/run/friendica-update.lock"
flock 9

service_stopped=0
timer_stopped=0
swap_completed=0
cleanup_update() {
  if [[ "${swap_completed}" -ne 1 && -d "${parent}/.friendica.old" &&
    ! -d "${app_dir}" ]]; then
    mv "${parent}/.friendica.old" "${app_dir}" 2>/dev/null || true
  fi
  if [[ "${timer_stopped}" -eq 1 ]]; then
    systemctl start friendica-worker.timer 2>/dev/null || true
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start nginx 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_update EXIT

mkdir -p "${parent}"

# Recover an install left aside by a run that died without running its
# EXIT trap (e.g. SIGKILL): restore .friendica.old before anything
# below can delete it, so the preserved operator config survives.
if [[ ! -d "${app_dir}" && -d "${parent}/.friendica.old" ]]; then
  mv "${parent}/.friendica.old" "${app_dir}"
fi

# Preserve operator state across the swap, read from the live tree only
# now that the lock serializes updaters: the release tarballs carry
# only the sample config, and the filesystem storage backend (when
# configured) keeps uploaded files under storage/.
if [[ -f "${app_dir}/config/local.config.php" ]]; then
  cp -a "${app_dir}/config/local.config.php" "${stage}/config/local.config.php"
fi
if [[ -d "${app_dir}/storage" ]]; then
  cp -a "${app_dir}/storage" "${stage}/storage"
fi

rm -rf "${parent}/.friendica.new"
mkdir -p "${parent}/.friendica.new"
cp -a "${stage}/." "${parent}/.friendica.new/"
chown -R www-data:www-data "${parent}/.friendica.new"
if [[ -f "${parent}/.friendica.new/config/local.config.php" ]]; then
  chmod 0640 "${parent}/.friendica.new/config/local.config.php"
fi

if systemctl is-active --quiet friendica-worker.timer 2>/dev/null; then
  timer_stopped=1
  systemctl stop friendica-worker.timer
fi
if systemctl is-active --quiet nginx 2>/dev/null; then
  service_stopped=1
  systemctl stop nginx
fi
rm -rf "${parent}/.friendica.old"
if [[ -d "${app_dir}" ]]; then
  mv "${app_dir}" "${parent}/.friendica.old"
fi
mv "${parent}/.friendica.new" "${app_dir}"
swap_completed=1
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start nginx
  service_stopped=0
fi
if [[ "${timer_stopped}" -eq 1 ]]; then
  systemctl start friendica-worker.timer
  timer_stopped=0
fi
rm -rf "${parent}/.friendica.old"

# Database post-updates follow the code swap. Only meaningful when a
# config was preserved (i.e. this is an update, not first install);
# failure leaves the version file unwritten so a rerun retries instead
# of reporting the release as current.
if [[ -f "${app_dir}/config/local.config.php" ]]; then
  runuser -u www-data -- php "${app_dir}/bin/console.php" postupdate || {
    echo "ERROR: Friendica postupdate failed; rerun friendica-update to retry" >&2
    exit 1
  }
fi

# Record the deployed release so an identical rerun is a no-op. Written
# only after the swap (and postupdate, when applicable) succeeded, so a
# failed run retries on the next invocation; this also covers fresh
# installs, which run this same updater.
printf '%s\n' "${file_version}" >"${HOME}/.friendica"
echo "Installed Friendica ${file_version}"
EOF
chmod +x /usr/local/bin/friendica-update
msg_ok "Created Friendica Updater"

msg_info "Installing Friendica"
$STD /usr/local/bin/friendica-update "${var_friendica_version:-2026.05}"
msg_ok "Installed Friendica"

msg_info "Configuring Friendica (Autoinstall)"
friendica_url="${var_friendica_url:-http://${LOCAL_IP}}"
friendica_url="${friendica_url%/}"
if [[ ! "${friendica_url}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] ||
  [[ "${friendica_url}" == *".." ]]; then
  msg_error "Invalid var_friendica_url: ${friendica_url} (expected an http(s):// URL)"
  exit 1
fi
friendica_admin_email="${var_friendica_admin_email:-admin@localhost}"
export MYSQL_HOST="localhost"
export MYSQL_DATABASE="${MARIADB_DB_NAME}"
export MYSQL_USER="${MARIADB_DB_USER}"
export MYSQL_PASSWORD="${MARIADB_DB_PASS}"
export FRIENDICA_URL="${friendica_url}"
export FRIENDICA_ADMIN_MAIL="${friendica_admin_email}"
$STD runuser -u www-data -- php /opt/friendica/bin/console.php autoinstall --savedb
if [[ ! -f /opt/friendica/config/local.config.php ]]; then
  msg_error "Friendica autoinstall did not create /opt/friendica/config/local.config.php; see: journalctl -n 50"
  exit 1
fi
chmod 0640 /opt/friendica/config/local.config.php
msg_ok "Configured Friendica"

msg_info "Configuring Nginx"
# Adapted from upstream's mods/sample-nginx.config
# (friendica/friendica): front-controller routing via pagename,
# /.well-known/ rewritten to the front controller (WebFinger),
# dotfiles and CLI scripts denied, PHP handed to FPM. TLS termination
# and the public hostname are left to the operator's reverse proxy;
# set var_friendica_url to the public URL at install time (or edit
# system.url afterwards) so federation callbacks use the right name.
PHP_FPM_SOCK="$(get_php_fpm_socket)"
cat <<'EOF' >/etc/nginx/sites-available/friendica
server {
    listen 80;
    listen [::]:80;
    server_name _;

    root /opt/friendica;
    index index.php;
    charset utf-8;

    # allow uploads up to 20MB in size (upstream sample-nginx.config)
    client_max_body_size 20m;
    client_body_buffer_size 128k;

    # rewrite to front controller as default rule
    location / {
        try_files $uri /index.php?pagename=$uri&$args;
    }

    # make sure webfinger and other well known services aren't blocked
    # by denying dot files and rewrite request to the front controller
    location ^~ /.well-known/ {
        allow all;
        rewrite ^ /index.php?pagename=$uri;
    }

    include mime.types;

    # pass the PHP scripts to the PHP-FPM unix socket
    location ~* \.php$ {
        try_files $uri =404;
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:__PHP_FPM_SOCK__;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_buffers 16 16k;
        fastcgi_buffer_size 32k;
    }

    # block these file types
    location ~* \.(tpl|md|tgz|log|out)$ {
        deny all;
    }

    # deny access to all dot files
    location ~ /\. {
        deny all;
    }

    # deny access to the CLI scripts
    location ^~ /bin {
        deny all;
    }
}
EOF
sed -i "s|__PHP_FPM_SOCK__|${PHP_FPM_SOCK}|" /etc/nginx/sites-available/friendica
nginx_enable_site friendica
msg_ok "Configured Nginx"

msg_info "Creating Worker Timer"
cat <<'EOF' >/etc/systemd/system/friendica-worker.service
[Unit]
Description=Friendica Worker
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=www-data
ExecStart=/usr/bin/php /opt/friendica/bin/console.php worker

[Install]
WantedBy=multi-user.target
EOF
cat <<'EOF' >/etc/systemd/system/friendica-worker.timer
[Unit]
Description=Run Friendica Worker every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now friendica-worker.timer
msg_ok "Created Worker Timer"

msg_info "Waiting for Friendica"
attempts=0
until curl -s -o /dev/null http://127.0.0.1/; do
  attempts=$((attempts + 1))
  if [[ "${attempts}" -ge 30 ]]; then
    msg_error "Friendica did not become ready; see: journalctl -u nginx -u php8.4-fpm -n 50"
    exit 1
  fi
  sleep 2
done
msg_ok "Friendica is serving"

motd_ssh
customize
cleanup_lxc
