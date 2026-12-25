#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mjau-mjau/files.photo.gallery

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Files Gallery (mjau-mjau/files.photo.gallery) is a single-file PHP app
# with no database: index.php plus its css/js/lang assets and an _files
# storage dir (config, cache, assets) created next to it. Upstream has no
# GitHub releases or tags, so installs pin the master commit tarball from
# codeload.github.com and verify its SHA256 before extracting anything.
# JS/CSS assets are self-hosted from the tarball's _files/assets (upstream
# docs/self-hosted-assets) instead of loading from the jsDelivr CDN, and
# the browsed content root is a dedicated /opt/files-gallery/files dir via
# the _filesconfig.php local-config override (highest precedence, survives
# upgrades; upstream never rewrites that file).
FG_DIR="/opt/files-gallery"
FG_VERSION="0.15.3"
FG_COMMIT="82fb6c5878f34e9ef357abf8ea27f8339078aa21"
FG_TARBALL_SHA256="f231c33d9a2623ec9d789a1319b4fe59f70ab638fa4e2dfa4cc33d7a80fda435"
FG_TARBALL_URL="https://codeload.github.com/mjau-mjau/files.photo.gallery/tar.gz/${FG_COMMIT}"

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_files_gallery_version is exported by ct/files-gallery.sh so it survives
# lxc-attach. At install time only the pinned release is deployed; any other
# explicit version is refused before anything is installed (the in-container
# updater can move to a newer version later, never downgrade).
FG_REQUESTED="${var_files_gallery_version:-}"
if [[ -n "${FG_REQUESTED}" && "${FG_REQUESTED}" != "latest" ]]; then
  FG_REQUESTED="${FG_REQUESTED#v}"
fi
if [[ -n "${FG_REQUESTED}" && "${FG_REQUESTED}" != "latest" && "${FG_REQUESTED}" != "${FG_VERSION}" ]]; then
  msg_error "Unsupported Files Gallery install version: ${var_files_gallery_version:-} (this installer pins ${FG_VERSION}; leave empty or use 'latest')"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  ffmpeg \
  ghostscript \
  imagemagick \
  jq \
  nginx \
  openssl
msg_ok "Installed Dependencies"

# PHP 8.4-FPM with the modules upstream's requirements page lists for its
# features: gd (image resize), exif + mbstring (metadata), zip (ZipArchive),
# imagick (image conversion/PDF thumbnails), fileinfo/session (built into
# php-common). ffmpeg/imagemagick/ghostscript CLIs are installed above for
# video thumbnails and PDF previews; without exec() the app still runs.
export PHP_VERSION="8.4"
PHP_FPM="YES" PHP_UPLOAD_MAX_FILESIZE="128M" PHP_POST_MAX_SIZE="128M" setup_php

# --- Updater ----------------------------------------------------------------
# files-gallery-update [latest | [v]X.Y.Z]: upstream ships no GitHub
# releases, so the candidate version comes from the jsDelivr data API (the
# same endpoint upstream's own check_updates action uses) with an
# npm-registry fallback. The matching npm tarball is verified against the
# registry's sha512 integrity before anything is deployed, downgrades are
# refused, the live install (index.php, _files/assets, both config files)
# is snapshotted to /opt/files-gallery/backups/pre-update-* first, nginx is
# stopped for the swap, and the snapshot is restored if the app does not
# answer on loopback with the new version's asset path afterwards.
msg_info "Creating Files Gallery Updater"
cat <<'FUPDATE' >/usr/local/bin/files-gallery-update
#!/usr/bin/env bash
# Usage: files-gallery-update [latest | [v]X.Y.Z]
set -euo pipefail

FG_DIR="${FG_DIR:-/opt/files-gallery}"
REGISTRY="https://registry.npmjs.org/files.photo.gallery"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600)
HEALTH_TRIES="${FILES_GALLERY_HEALTH_TRIES:-30}"

# Serialize concurrent updater invocations before any file is touched. The
# lock file is deliberately never unlinked (unlinking would let a concurrent
# run open a fresh inode and win flock on a different file); process exit
# closes fd 9 and releases the lock.
exec 9>"${FILES_GALLERY_LOCK_FILE:-/var/lock/files-gallery-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another files-gallery-update is already running" >&2
  exit 1
fi

die() {
  echo "ERROR: $*" >&2
  exit 1
}

installed_version() {
  local v=""
  v="$(grep -m1 -oE "static \\\$version = '[0-9]+\.[0-9]+\.[0-9]+'" "${FG_DIR}/index.php" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')" || v=""
  printf '%s' "${v}"
}

# version_gt A B: exit 0 iff dotted-numeric A is strictly greater than B.
version_gt() {
  local a b i x y
  IFS='.' read -r -a a <<<"$1"
  IFS='.' read -r -a b <<<"$2"
  for i in 0 1 2; do
    x="${a[$i]:-0}"; y="${b[$i]:-0}"
    if ((10#${x} > 10#${y})); then return 0; fi
    if ((10#${x} < 10#${y})); then return 1; fi
  done
  return 1
}

resolve_version() {
  local requested="${1:-latest}" resolved=""
  if [[ "${requested}" == "latest" ]]; then
    resolved="$(curl -fsSL "${CURL_OPTS[@]}" --max-time 60 \
      "https://data.jsdelivr.com/v1/package/npm/files.photo.gallery" \
      | jq -r '.versions[0] // empty')" || resolved=""
    if [[ ! "${resolved}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      resolved="$(curl -fsSL "${CURL_OPTS[@]}" --max-time 60 \
        "${REGISTRY}/latest" | jq -r '.version // empty')" || resolved=""
    fi
  else
    resolved="v${requested#v}"
    resolved="${resolved#v}"
  fi
  [[ "${resolved}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s' "${resolved}"
}

[[ -f "${FG_DIR}/index.php" ]] || die "no Files Gallery installation found at ${FG_DIR}"
OLD_VERSION="$(installed_version)"
[[ "${OLD_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot read installed Files Gallery version from ${FG_DIR}/index.php"

NEW_VERSION="$(resolve_version "${1:-latest}")" || die "cannot resolve Files Gallery version: ${1:-latest}"
if [[ "${NEW_VERSION}" == "${OLD_VERSION}" ]]; then
  echo "Files Gallery ${OLD_VERSION} is already current"
  exit 0
fi
if ! version_gt "${NEW_VERSION}" "${OLD_VERSION}"; then
  die "refusing downgrade from ${OLD_VERSION} to ${NEW_VERSION}"
fi

WORK="$(mktemp -d)" || die "mktemp failed"
trap 'rm -rf "${WORK}"' EXIT

INTEGRITY="$(curl -fsSL "${CURL_OPTS[@]}" --max-time 60 \
  "${REGISTRY}/${NEW_VERSION}" | jq -r '.dist.integrity // empty')" || die "cannot fetch registry metadata for ${NEW_VERSION}"
[[ "${INTEGRITY}" =~ ^sha512-[A-Za-z0-9+/=]+$ ]] || die "unexpected registry integrity value for ${NEW_VERSION}"

TARBALL="${WORK}/files-gallery-${NEW_VERSION}.tgz"
curl -fsSL "${CURL_OPTS[@]}" -o "${TARBALL}" \
  "${REGISTRY}/-/files.photo.gallery-${NEW_VERSION}.tgz" || die "download failed for ${NEW_VERSION}"
COMPUTED="sha512-$(openssl dgst -sha512 -binary "${TARBALL}" | base64 -w0)"
[[ "${COMPUTED}" == "${INTEGRITY}" ]] || die "integrity mismatch for ${NEW_VERSION} (download refused)"

mkdir -p "${WORK}/stage"
tar --no-same-owner -xzf "${TARBALL}" -C "${WORK}/stage" || die "extract failed for ${NEW_VERSION}"
PKG="${WORK}/stage/package"
[[ -f "${PKG}/index.php" ]] || die "tarball for ${NEW_VERSION} has no index.php"
STAGED_VERSION="$(grep -m1 -oE "static \\\$version = '[0-9]+\.[0-9]+\.[0-9]+'" "${PKG}/index.php" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')" || STAGED_VERSION=""
[[ "${STAGED_VERSION}" == "${NEW_VERSION}" ]] || die "staged index.php reports version '${STAGED_VERSION}', expected ${NEW_VERSION}"
[[ -f "${PKG}/_files/assets/files.photo.gallery@${NEW_VERSION}/css/files.css" ]] || die "tarball for ${NEW_VERSION} is missing its versioned assets"

SNAP="${FG_DIR}/backups/pre-update-${OLD_VERSION}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${SNAP}"
cp -a "${FG_DIR}/index.php" "${SNAP}/index.php"
for f in _filesconfig.php _files/config/config.php; do
  if [[ -f "${FG_DIR}/${f}" ]]; then
    mkdir -p "${SNAP}/$(dirname "${f}")"
    cp -a "${FG_DIR}/${f}" "${SNAP}/${f}"
  fi
done
cp -a "${FG_DIR}/_files/assets" "${SNAP}/assets"

restore_snapshot() {
  cp -a "${SNAP}/index.php" "${FG_DIR}/index.php"
  for f in _filesconfig.php _files/config/config.php; do
    if [[ -f "${SNAP}/${f}" ]]; then
      cp -a "${SNAP}/${f}" "${FG_DIR}/${f}"
    fi
  done
  rm -rf "${FG_DIR}/_files/assets"
  cp -a "${SNAP}/assets" "${FG_DIR}/_files/assets"
  chown -R root:www-data "${FG_DIR}/index.php" "${FG_DIR}/css" "${FG_DIR}/js" "${FG_DIR}/lang" 2>/dev/null || true
  chown -R www-data:www-data "${FG_DIR}/_files" 2>/dev/null || true
}

systemctl stop nginx || die "failed to stop nginx for the update swap"

install -m 0644 "${PKG}/index.php" "${FG_DIR}/index.php.tmp.$$"
mv -f "${FG_DIR}/index.php.tmp.$$" "${FG_DIR}/index.php"
cp -a "${PKG}/css" "${PKG}/js" "${PKG}/lang" "${FG_DIR}/"
if [[ -d "${PKG}/misc" ]]; then
  cp -a "${PKG}/misc" "${FG_DIR}/"
fi
rm -rf "${FG_DIR}/_files/assets.old.$$"
mv "${FG_DIR}/_files/assets" "${FG_DIR}/_files/assets.old.$$"
cp -a "${PKG}/_files/assets" "${FG_DIR}/_files/assets"
rm -rf "${FG_DIR}/_files/assets.old.$$"
chown -R root:www-data "${FG_DIR}/index.php" "${FG_DIR}/css" "${FG_DIR}/js" "${FG_DIR}/lang" "${FG_DIR}/misc" 2>/dev/null || true
chown -R www-data:www-data "${FG_DIR}/_files"

systemctl start nginx || { restore_snapshot; systemctl start nginx || true; die "failed to start nginx after update; snapshot restored from ${SNAP}"; }

healthy=0
for ((i = 1; i <= HEALTH_TRIES; i++)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1/" 2>/dev/null | grep -q "files.photo.gallery@${NEW_VERSION}"; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  restore_snapshot
  systemctl restart nginx || true
  die "Files Gallery ${NEW_VERSION} did not become healthy; snapshot ${OLD_VERSION} restored from ${SNAP}"
fi

echo "Updated Files Gallery ${OLD_VERSION} -> ${NEW_VERSION} (snapshot: ${SNAP})"
FUPDATE
chmod 0755 /usr/local/bin/files-gallery-update
msg_ok "Created Files Gallery Updater"

msg_info "Downloading Files Gallery ${FG_VERSION}"
FG_WORK="$(mktemp -d)"
trap 'rm -rf "${FG_WORK}"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  -o "${FG_WORK}/files-gallery.tar.gz" "${FG_TARBALL_URL}"
printf '%s  %s\n' "${FG_TARBALL_SHA256}" "${FG_WORK}/files-gallery.tar.gz" | sha256sum -c - >/dev/null
msg_ok "Downloaded Files Gallery ${FG_VERSION} (SHA256 verified)"

mkdir -p "${FG_WORK}/stage"
tar --no-same-owner -xzf "${FG_WORK}/files-gallery.tar.gz" -C "${FG_WORK}/stage" --strip-components=1
grep -q "public static \$version = '${FG_VERSION}'" "${FG_WORK}/stage/index.php" ||
  {
    msg_error "Downloaded index.php does not report version ${FG_VERSION}"; exit 1
  }
[[ -f "${FG_WORK}/stage/_files/assets/files.photo.gallery@${FG_VERSION}/css/files.css" ]] ||
  {
    msg_error "Downloaded tarball is missing its versioned assets"; exit 1
  }

msg_info "Installing Files Gallery"
mkdir -p "${FG_DIR}/files" "${FG_DIR}/_files/config" "${FG_DIR}/_files/cache/images" \
  "${FG_DIR}/_files/cache/folders" "${FG_DIR}/_files/cache/menu"
cp -a "${FG_WORK}/stage/index.php" "${FG_WORK}/stage/css" "${FG_WORK}/stage/js" \
  "${FG_WORK}/stage/lang" "${FG_WORK}/stage/misc" "${FG_DIR}/"
cp -a "${FG_WORK}/stage/_files/assets" "${FG_DIR}/_files/assets"
cp -a "${FG_WORK}/stage/_files/plugins" "${FG_DIR}/_files/plugins"
msg_ok "Installed Files Gallery"

# Local config override (upstream: _filesconfig.php in the app dir, highest
# precedence, never rewritten by the app or the updater). It locks two
# structural settings: the browsed content root is the dedicated files/
# dir next to the app, and JS/CSS assets are served self-hosted from
# _files/assets instead of the jsDelivr CDN. Everything else (login,
# upload/delete switches, licence key) stays in the app-managed
# _files/config/config.php that Files Gallery generates on first run.
cat >"${FG_DIR}/_filesconfig.php" <<'EOF'
<?php

// Files Gallery local config / https://www.files.gallery/docs/config/
// Written by the Heretek installer. These two structural options are
// locked here (highest precedence) so upgrades cannot silently move the
// content root or fall back to CDN assets. To browse a different folder,
// change 'root' below; all other settings live in
// _files/config/config.php (generated by Files Gallery on first run).
return [
  'root' => '/opt/files-gallery/files',
  'assets' => '_files/assets',
];
EOF

# Code is root-owned (php-fpm only reads it); the storage dir (config,
# cache) and the browsed files/ dir are the only www-data-writable trees.
chown -R root:www-data "${FG_DIR}"
chown -R www-data:www-data "${FG_DIR}/_files" "${FG_DIR}/files"
chmod 0644 "${FG_DIR}/_filesconfig.php"

msg_info "Configuring nginx"
PHP_SOCK="$(get_php_fpm_socket)"
# Only /index.php executes as PHP (upstream security guidance): every other
# .php request -- including anything uploaded into the browsed files/ dir --
# is refused, and the _files storage subdirs are never served directly.
cat <<'EOF' >/etc/nginx/sites-available/files-gallery
server {
    listen 80;
    server_name _;
    root /opt/files-gallery;
    index index.php;
    client_max_body_size 128m;

    location / {
        try_files $uri =404;
    }

    location = /index.php {
        fastcgi_pass unix:__PHP_SOCK__;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        include fastcgi_params;
        fastcgi_read_timeout 300;
    }

    # Refuse execution of any PHP file except the exact /index.php above.
    location ~ \.php$ {
        return 404;
    }

    # App storage is served only through index.php, never directly.
    location ^~ /_files/config/ { deny all; }
    location ^~ /_files/cache/ { deny all; }
    location ^~ /_files/users/ { deny all; }
    location ^~ /_files/plugins/ { deny all; }

    location ^~ /_files/assets/ {
        expires 30d;
        try_files $uri =404;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }
}
EOF
sed -i "s|__PHP_SOCK__|${PHP_SOCK}|" /etc/nginx/sites-available/files-gallery
nginx_enable_site files-gallery
msg_ok "Configured nginx"

# Bounded readiness probe: the app must answer on loopback with the
# versioned asset path of the pinned release (proves PHP-FPM ran index.php
# and generated _files/config/config.php) before success is claimed.
msg_info "Waiting for Files Gallery HTTP server"
api_ready=0
deadline=$(($(date +%s) + 120))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1/ 2>/dev/null | grep -q "files.photo.gallery@${FG_VERSION}"; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Files Gallery did not become ready on port 80 (check: journalctl -u nginx -u php8.4-fpm -n 50)"
  exit 1
fi
msg_ok "Files Gallery is ready"

# The generated config may later hold a login password and licence key:
# keep it owner-only readable (nginx never serves it; see the deny above).
if [[ -f "${FG_DIR}/_files/config/config.php" ]]; then
  chown www-data:www-data "${FG_DIR}/_files/config/config.php"
  chmod 0640 "${FG_DIR}/_files/config/config.php"
fi

motd_ssh
customize
cleanup_lxc
