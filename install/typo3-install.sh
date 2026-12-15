#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/typo3/typo3

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# TYPO3 CMS (PHP) is deployed exactly as upstream documents self-hosting:
# the official release tarball from get.typo3.org (typo3_src) unpacked
# under the web root, served by nginx + PHP-FPM, with a MariaDB database.
# The tarball ships vendor/, so no Composer run is needed at install time.
# Official release tarballs are served at https://get.typo3.org/<version>
# (re-verified 2026-12-15: https://get.typo3.org/13.4.34 returns the
# typo3_src-13.4.34.tar.gz archive; get.typo3.org publishes no sidecar
# .sha256sum/.md5sum file, so this installer pins the SHA-256 it computed
# for the pinned release and the updater cross-checks the GitHub release
# asset digest reported by the GitHub API).
# Requires PHP ^8.2 (composer.json "require.php" of typo3/cms 13.4);
# Debian 13 ships PHP 8.4, which satisfies it. Required extensions per
# composer.json: PDO, dom, intl, json, libxml, mbstring, pcre, session,
# tokenizer, xml — plus pdo_mysql for the MariaDB connection.
TYPO3_DIR="/var/www/html"
TYPO3_CREDENTIALS_FILE="/root/typo3-credentials.txt"

# Pinned upstream release (re-verified 2026-12-15):
#   https://get.typo3.org/13.4.34  (typo3_src-13.4.34.tar.gz, 25.0M)
#   sha256 7bbbac08eb51455b3f6e192826e565acbab1165ba56aea90ce2b541615e5bcf6
TYPO3_VERSION="13.4.34"
TYPO3_SHA256="7bbbac08eb51455b3f6e192826e565acbab1165ba56aea90ce2b541615e5bcf6"
TYPO3_DOWNLOAD_BASE="https://get.typo3.org"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  mariadb-server \
  nginx \
  php-fpm \
  php-mysql \
  php-mbstring \
  php-xml \
  php-intl \
  php-gd \
  php-curl \
  php-zip
msg_ok "Installed Dependencies"

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_typo3_version is exported by ct/typo3.sh so it survives lxc-attach;
# exported values are honoured unattended.
TYPO3_REQUESTED="${var_typo3_version:-}"
if [[ -n "${TYPO3_REQUESTED}" && "${TYPO3_REQUESTED}" != "latest" ]]; then
  TYPO3_REQUESTED="${TYPO3_REQUESTED#v}"
fi
if [[ -n "${TYPO3_REQUESTED}" && "${TYPO3_REQUESTED}" != "latest" && ! "${TYPO3_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid TYPO3 version: ${var_typo3_version:-} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# typo3-update [latest | X.Y.Z]: resolves the newest TYPO3 release (or the
# pinned version), downloads the official tarball from get.typo3.org,
# verifies its SHA-256 against the GitHub release asset digest from the
# GitHub API, snapshots the web root and dumps the database, swaps the
# web root (preserving typo3conf/ and fileadmin/), restarts PHP-FPM and
# nginx, and keeps the snapshot for manual recovery. It refuses
# downgrades (sort -V) and fails closed on any unparseable version or
# digest. The standalone /usr/local/bin/typo3-update accepts the
# resolved sha256 as its optional second argument (the in-container
# update path passes it).
msg_info "Creating TYPO3 Updater"
cat <<'TUPDATE' >/usr/local/bin/typo3-update
#!/usr/bin/env bash
# Usage: typo3-update [latest | X.Y.Z] [sha256:<64-hex> tarball digest]
set -euo pipefail

TYPO3_DIR="${TYPO3_DIR:-/var/www/html}"
STATE_DIR="${TYPO3_STATE_DIR:-/var/lib/typo3}"
VERSION_FILE="${STATE_DIR}/installed-version"
WEBROOT_BACKUP_ROOT="${TYPO3_BACKUP_ROOT:-/var/backups/typo3}"
DOWNLOAD_BASE="${TYPO3_DOWNLOAD_BASE:-https://get.typo3.org}"
CREDS_FILE="${TYPO3_CREDENTIALS_FILE:-/root/typo3-credentials.txt}"

# Serialize concurrent updater invocations before any download or swap:
# two runs would otherwise race on the same web root. The lock file is
# deliberately never unlinked (unlinking would let a concurrent run open
# a fresh inode and win flock on a different file); process exit closes
# fd 9 and releases the lock.
exec 9>"${TYPO3_LOCK_FILE:-/var/lock/typo3-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another typo3-update is already running" >&2
  exit 1
fi

# cred_get KEY: first "KEY=..." line of the credentials file, value unquoted.
cred_get() {
  local line=""
  if [[ -r "${CREDS_FILE}" ]]; then
    line="$(grep -E "^[[:space:]]*$1=" "${CREDS_FILE}" | head -n 1)" || line=""
  fi
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

resolve_version() {
  local requested="$1" tag=""
  if [[ "${requested}" == "latest" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://api.github.com/repos/typo3/typo3/releases/latest | jq -r '.tag_name')"
    tag="${tag#v}"
  else
    tag="${requested#v}"
  fi
  printf '%s' "${tag}"
}

# resolve_gh_digest VERSION: sha256 of typo3_src-<VERSION>.tar.gz from the
# GitHub release asset list (the authoritative checksum cross-check --
# get.typo3.org publishes no sidecar checksum file). Fails closed: an
# unparseable or missing digest aborts the update.
resolve_gh_digest() {
  local version="$1" digest=""
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/typo3/typo3/releases/tags/v${version}" \
    | jq -r --arg name "typo3_src-${version}.tar.gz" \
      '.assets[]? | select(.name == $name) | .digest // empty')"
  printf '%s' "${digest}"
}

requested="${1:-latest}"
version="$(resolve_version "${requested}")"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid TYPO3 release version: ${version}" >&2
  exit 1
}

previous_version=""
if [[ -r "${VERSION_FILE}" ]]; then
  previous_version="$(tr -d '[:space:]' <"${VERSION_FILE}")"
fi
[[ "${previous_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed TYPO3 version from ${VERSION_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${version}" == "${previous_version}" ]]; then
  echo "TYPO3 ${version} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a TYPO3 upgrade migrates the database in place,
# after which the older release cannot read it (see snapshot note).
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved TYPO3 ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Digest for the new version: an explicit second argument wins (the
# in-container /usr/bin/update path resolves it from GitHub); otherwise
# resolve it here from the GitHub release asset.
new_digest="${2:-}"
if [[ -z "${new_digest}" ]]; then
  new_digest="$(resolve_gh_digest "${version}")" || new_digest=""
fi
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid tarball digest for TYPO3 ${version}; leaving ${previous_version} unchanged" >&2
  exit 1
}
new_sha256="${new_digest#sha256:}"

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

# Download before touching the running stack: a slow or failed download
# (unknown release, network outage) leaves the current release serving.
download_url="${DOWNLOAD_BASE}/${version}"
echo "Downloading TYPO3 ${version} from ${download_url}"
curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  -o "${work_dir}/typo3_src-${version}.tar.gz" "${download_url}"

# Verify before touching anything: the computed SHA-256 must equal the
# pinned GitHub asset digest (cross-checked against get.typo3.org, which
# publishes no sidecar checksum file).
actual_sha256="$(sha256sum "${work_dir}/typo3_src-${version}.tar.gz" | awk '{print $1}')"
[[ "${actual_sha256}" == "${new_sha256}" ]] || {
  echo "ERROR: TYPO3 ${version} tarball checksum mismatch (expected ${new_sha256}, got ${actual_sha256}); refusing to install" >&2
  exit 1
}

# Snapshot before the swap (web root + database dump) for manual
# recovery, kept under the backup root and never auto-restored. A
# failed dump aborts before the swap: never upgrade blind.
backup_dir="${WEBROOT_BACKUP_ROOT}/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
echo "Pre-update snapshot: ${backup_dir}"
tar -czf "${backup_dir}/webroot.tar.gz" -C "$(dirname "${TYPO3_DIR}")" "$(basename "${TYPO3_DIR}")"
db_root_password="$(cred_get TYPO3_DB_ROOT_PASSWORD)"
db_password="$(cred_get TYPO3_DB_PASSWORD)"
if [[ -n "${db_root_password}" ]]; then
  MYSQL_PWD="${db_root_password}" mariadb-dump --single-transaction typo3 >"${backup_dir}/typo3-db.sql"
elif [[ -n "${db_password}" ]]; then
  MYSQL_PWD="${db_password}" mariadb-dump --single-transaction -u typo3 typo3 >"${backup_dir}/typo3-db.sql"
else
  echo "ERROR: no TYPO3 database credentials found in ${CREDS_FILE}; cannot snapshot the database before updating" >&2
  exit 1
fi

# Swap the web root: preserve typo3conf/ and fileadmin/ (operator data)
# across the release tarball, which ships neither. The previous web
# root is kept in the snapshot above; this swap is a directory replace,
# not an in-place overwrite, so a failure mid-swap leaves the snapshot
# as the recovery path.
extract_root="${work_dir}/extract"
mkdir -p "${extract_root}"
tar -xzf "${work_dir}/typo3_src-${version}.tar.gz" -C "${extract_root}"
src_root="${extract_root}/typo3_src-${version}"
[[ -f "${src_root}/index.php" && -f "${src_root}/typo3/index.php" ]] || {
  echo "ERROR: downloaded TYPO3 ${version} tarball does not contain the expected web root; leaving ${previous_version} unchanged" >&2
  exit 1
}
rm -rf "${TYPO3_DIR}.new"
mv "${src_root}" "${TYPO3_DIR}.new"
if [[ -d "${TYPO3_DIR}/typo3conf" ]]; then
  mkdir -p "${TYPO3_DIR}.new/typo3conf"
  cp -a "${TYPO3_DIR}/typo3conf/." "${TYPO3_DIR}.new/typo3conf/"
fi
if [[ -d "${TYPO3_DIR}/fileadmin" ]]; then
  mkdir -p "${TYPO3_DIR}.new/fileadmin"
  cp -a "${TYPO3_DIR}/fileadmin/." "${TYPO3_DIR}.new/fileadmin/"
fi
rm -rf "${TYPO3_DIR}.old"
mv "${TYPO3_DIR}" "${TYPO3_DIR}.old"
mv "${TYPO3_DIR}.new" "${TYPO3_DIR}"
# The snapshot above is the rollback; drop the swapped-out tree only
# once the new root is in place (it is the same content as webroot.tar.gz).
rm -rf "${TYPO3_DIR}.old"
mkdir -p "${STATE_DIR}"
printf '%s\n' "${version}" >"${VERSION_FILE}"

# Restart the stack and prove the new release answers before declaring
# success. PHP-FPM is socket-activated per-pool; nginx is the front.
systemctl restart nginx php*-fpm mariadb >/dev/null 2>&1 || systemctl restart nginx >/dev/null 2>&1 || true
healthy=0
health_tries="${TYPO3_HEALTH_TRIES:-60}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  # The Install Tool front controller answers on a fresh install; once
  # typo3conf/settings.php exists TYPO3 redirects / to the frontend.
  # Accept any HTTP response (install tool or frontend) as healthy.
  if curl -sS --max-time 5 -o /dev/null http://127.0.0.1/ 2>/dev/null; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: TYPO3 ${version} did not become healthy on port 80; the pre-update snapshot at ${backup_dir} is retained for manual recovery" >&2
  exit 1
fi

trap - EXIT
rm -rf "${work_dir}"
echo "Installed TYPO3 ${version}"
TUPDATE
chmod +x /usr/local/bin/typo3-update
msg_ok "Created TYPO3 Updater"

msg_info "Installing TYPO3 ${TYPO3_VERSION}"
mkdir -p "$TYPO3_DIR" /var/lib/typo3
work_tmp="$(mktemp -d)"

# Resolve the install pin before touching the web root. Default is the
# pinned release above; "latest" or an explicit X.Y.Z (exported by
# ct/typo3.sh) resolves the concrete version and its SHA-256 from the
# GitHub release asset digest reported by the GitHub API (get.typo3.org
# publishes no sidecar checksum), failing closed on anything
# unparseable. The pinned default needs no network resolution.
INSTALL_VERSION="${TYPO3_VERSION}"
INSTALL_SHA256="${TYPO3_SHA256}"
if [[ "${TYPO3_REQUESTED:-}" == "latest" ]]; then
  INSTALL_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/typo3/typo3/releases/latest | jq -r '.tag_name')"
  INSTALL_VERSION="${INSTALL_VERSION#v}"
  GH_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/typo3/typo3/releases/tags/v${INSTALL_VERSION}" |
    jq -r --arg name "typo3_src-${INSTALL_VERSION}.tar.gz" \
      '.assets[]? | select(.name == $name) | .digest // empty')"
  [[ "${GH_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve a valid TYPO3 ${INSTALL_VERSION} tarball digest from GitHub"
    exit 1
  }
  INSTALL_SHA256="${GH_DIGEST#sha256:}"
elif [[ -n "${TYPO3_REQUESTED:-}" ]]; then
  INSTALL_VERSION="${TYPO3_REQUESTED}"
  GH_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/typo3/typo3/releases/tags/v${INSTALL_VERSION}" |
    jq -r --arg name "typo3_src-${INSTALL_VERSION}.tar.gz" \
      '.assets[]? | select(.name == $name) | .digest // empty')"
  [[ "${GH_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve a valid TYPO3 ${INSTALL_VERSION} tarball digest from GitHub"
    exit 1
  }
  INSTALL_SHA256="${GH_DIGEST#sha256:}"
fi
[[ "${INSTALL_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid TYPO3 release version (got: ${INSTALL_VERSION:-<empty>})"
  exit 1
}
[[ "${INSTALL_SHA256}" =~ ^[0-9a-f]{64}$ ]] || {
  msg_error "Could not resolve a valid TYPO3 ${INSTALL_VERSION} tarball SHA-256"
  exit 1
}

# Download the pinned tarball from get.typo3.org and verify its SHA-256
# before extracting anything (get.typo3.org publishes no sidecar
# checksum file; the pinned value above, or the GitHub asset digest for
# a resolved "latest"/explicit version, is the verification anchor).
curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  -o "${work_tmp}/typo3_src-${INSTALL_VERSION}.tar.gz" "${TYPO3_DOWNLOAD_BASE}/${INSTALL_VERSION}"
ACTUAL_SHA256="$(sha256sum "${work_tmp}/typo3_src-${INSTALL_VERSION}.tar.gz" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${INSTALL_SHA256}" ]]; then
  msg_error "TYPO3 ${INSTALL_VERSION} tarball checksum mismatch (expected ${INSTALL_SHA256}, got ${ACTUAL_SHA256})"
  exit 1
fi
msg_ok "Verified TYPO3 ${INSTALL_VERSION} tarball SHA-256"

# Extract the release tarball into the web root. The tarball ships
# vendor/ and index.php at its root, so no Composer run is needed.
tar -xzf "${work_tmp}/typo3_src-${INSTALL_VERSION}.tar.gz" -C "${work_tmp}"
cp -a "${work_tmp}/typo3_src-${INSTALL_VERSION}/." "$TYPO3_DIR/"
rm -rf "${work_tmp}"
: >"${TYPO3_DIR}/typo3conf/.gitkeep" 2>/dev/null || true
mkdir -p "$TYPO3_DIR/typo3conf" "$TYPO3_DIR/fileadmin" "$TYPO3_DIR/typo3temp"
chown -R www-data:www-data "$TYPO3_DIR"
printf '%s\n' "${INSTALL_VERSION}" >/var/lib/typo3/installed-version
msg_ok "Installed TYPO3 ${INSTALL_VERSION}"

# --- Credentials: generated per install (mode 600, never committed) ----------
# SECURITY: the TYPO3 admin password and the MariaDB passwords sign and
# gate the backend. Generate fresh high-entropy values per install; the
# admin password is recorded once in /root/typo3-credentials.txt (mode
# 600) for the operator to use in the Install Tool setup and then
# change. An existing credentials file is preserved verbatim on
# reinstall (rotating the database passwords later breaks the existing
# TYPO3 installation's access to its database).
if [[ ! -e "${TYPO3_CREDENTIALS_FILE}" ]]; then
  TYPO3_ADMIN_PASSWORD_VALUE="$(openssl rand -base64 24 | tr -d '\n')"
  TYPO3_DB_PASSWORD_VALUE="$(openssl rand -hex 32)"
  TYPO3_DB_ROOT_PASSWORD_VALUE="$(openssl rand -hex 32)"
  for _secret in "${TYPO3_ADMIN_PASSWORD_VALUE}" "${TYPO3_DB_PASSWORD_VALUE}" "${TYPO3_DB_ROOT_PASSWORD_VALUE}"; do
    [[ -n "${_secret}" && "${#_secret}" -ge 24 ]] || {
      msg_error "Failed to generate a TYPO3 secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${TYPO3_CREDENTIALS_FILE}"
TYPO3_ADMIN_USERNAME=admin
TYPO3_ADMIN_PASSWORD=${TYPO3_ADMIN_PASSWORD_VALUE}
TYPO3_DB_HOST=localhost
TYPO3_DB_NAME=typo3
TYPO3_DB_USER=typo3
TYPO3_DB_PASSWORD=${TYPO3_DB_PASSWORD_VALUE}
TYPO3_DB_ROOT_PASSWORD=${TYPO3_DB_ROOT_PASSWORD_VALUE}
EOF
  )
  chmod 600 "${TYPO3_CREDENTIALS_FILE}"
fi
chmod 600 "${TYPO3_CREDENTIALS_FILE}"
msg_ok "Created TYPO3 Credentials"

# --- MariaDB database and user ------------------------------------------------
$STD systemctl enable --now mariadb
DB_ROOT_PASSWORD_VALUE="$(grep -E '^TYPO3_DB_ROOT_PASSWORD=' "${TYPO3_CREDENTIALS_FILE}" | head -n 1 | cut -d= -f2-)"
DB_PASSWORD_VALUE="$(grep -E '^TYPO3_DB_PASSWORD=' "${TYPO3_CREDENTIALS_FILE}" | head -n 1 | cut -d= -f2-)"
[[ -n "${DB_ROOT_PASSWORD_VALUE}" && -n "${DB_PASSWORD_VALUE}" ]] || {
  msg_error "TYPO3 database credentials missing from ${TYPO3_CREDENTIALS_FILE}"
  exit 1
}
# The passwords are generated hex/base64 (no quotes or backslashes), so
# interpolating them into the SQL string cannot break out of the literal.
$STD mariadb -uroot <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${DB_ROOT_PASSWORD_VALUE}');
CREATE DATABASE IF NOT EXISTS typo3 CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'typo3'@'localhost' IDENTIFIED BY '${DB_PASSWORD_VALUE}';
GRANT ALL PRIVILEGES ON typo3.* TO 'typo3'@'localhost';
FLUSH PRIVILEGES;
SQL
msg_ok "Created TYPO3 Database"

# --- nginx + PHP-FPM site ------------------------------------------------------
# PHP-FPM socket: Debian's php-fpm package listens on
# /run/php/php8.4-fpm.sock (one pool). Detect the socket file rather than
# hard-coding the PHP minor version.
PHP_FPM_SOCK="$(ls /run/php/php*-fpm.sock 2>/dev/null | head -n 1 || true)"
if [[ -z "${PHP_FPM_SOCK}" ]]; then
  msg_info "Starting PHP-FPM to create its socket"
  $STD systemctl enable --now php-fpm 2>/dev/null || $STD systemctl enable --now "php8.4-fpm" 2>/dev/null || true
  PHP_FPM_SOCK="$(ls /run/php/php*-fpm.sock 2>/dev/null | head -n 1 || true)"
fi
[[ -n "${PHP_FPM_SOCK}" ]] || {
  msg_error "Could not detect the PHP-FPM socket under /run/php/"
  exit 1
}
cat >/etc/nginx/sites-available/typo3 <<EOF
server {
    listen 80 default_server;
    server_name _;
    root ${TYPO3_DIR};
    index index.php index.html;

    client_max_body_size 64M;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${PHP_FPM_SOCK};
    }

    location ~* ^/(typo3conf|fileadmin|typo3temp|uploads)/.*\.(php|phtml|php\d|phps|phar|shtml|cgi|pl|asp|aspx|shtm|htm|html)$ {
        deny all;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt { access_log off; log_not_found off; }
    error_page 404 /index.php;
}
EOF
ln -sf /etc/nginx/sites-available/typo3 /etc/nginx/sites-enabled/typo3
rm -f /etc/nginx/sites-enabled/default
$STD nginx -t
msg_ok "Configured nginx"

# --- Install Tool enablement ---------------------------------------------------
# TYPO3's Install Tool is gated by typo3conf/ENABLE_INSTALL_TOOL; the
# battle-tested existence itself enables it. The file is created with
# mode 0600 owned by www-data (the PHP-FPM user) so only the web stack
# and root can read or remove it. Remove it when setup is done.
install -o www-data -g www-data -m 0600 /dev/null "$TYPO3_DIR/typo3conf/ENABLE_INSTALL_TOOL"
msg_ok "Enabled TYPO3 Install Tool"

# --- PHP tuning for TYPO3 -------------------------------------------------------
# TYPO3 13 needs a larger upload/post ceiling than PHP's defaults and
# writes under typo3temp; raise the limits in a drop-in and restart
# PHP-FPM so the pool re-reads them.
PHP_VERSION="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')"
cat >"/etc/php/${PHP_VERSION}/fpm/conf.d/99-typo3.ini" <<'EOF'
upload_max_filesize = 64M
post_max_size = 64M
memory_limit = 512M
max_execution_time = 300
EOF
$STD systemctl restart php-fpm 2>/dev/null || $STD systemctl restart "php${PHP_VERSION}-fpm" 2>/dev/null || true
$STD systemctl enable --now nginx
$STD systemctl restart nginx
msg_ok "Started TYPO3 web stack"

# The web stack is up; wait (bounded by an overall deadline, each probe
# by its own timeouts) until TYPO3 itself answers on loopback before
# claiming success. On a fresh install with no typo3conf/settings.php
# TYPO3 answers with the Install Tool.
msg_info "Waiting for TYPO3 HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -sS --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1/ 2>/dev/null; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "TYPO3 did not become ready on port 80 (check: journalctl -u nginx -u php-fpm -n 50)"
  exit 1
fi
msg_ok "TYPO3 is ready"

motd_ssh
customize
cleanup_lxc
