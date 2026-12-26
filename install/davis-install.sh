#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tchapi/davis

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Davis (tchapi/davis) is a sabre/dav based CalDAV/CardDAV/WebDAV server
# with a Symfony 7 admin interface. Upstream publishes only Docker
# images; the native path inside those images is PHP-FPM/Caddy in front
# of a `composer install --no-dev` tree with a Doctrine database. This
# installer reproduces that stack natively: PHP 8.4 from Debian, the
# official GitHub release tarball built with Composer, SQLite (the
# upstream default database), Doctrine migrations, and the PHP built-in
# server as the HTTP listener on DAVIS_PORT (default 18180). A second
# unit (davis-worker) runs the Symfony Messenger consumer upstream ships
# for scheduled mail/subscription jobs.
DAVIS_REPO="tchapi/davis"
DAVIS_SCHEME="http"
DAVIS_PINNED_VERSION="5.6.4"
DAVIS_DEFAULT_PORT="18180"
DAVIS_HOST="${var_davis_host:-0.0.0.0}"
DAVIS_PORT="${var_davis_port:-${DAVIS_DEFAULT_PORT}}"
DAVIS_WORKERS="${var_davis_workers:-4}"
DAVIS_APP_DIR="/opt/davis/app"
DAVIS_ENV_FILE="/opt/davis/davis.env"
DAVIS_VERSION_FILE="/opt/davis/version"
DAVIS_ROUTER_FILE="/opt/davis/router.php"
DAVIS_DB_FILE="/opt/davis/data.db"

# Empty var_davis_version installs the pinned release above. Any other
# version must look like an upstream release number (X.Y.Z).
DAVIS_VERSION="${var_davis_version:-${DAVIS_PINNED_VERSION}}"
if [[ ! "${DAVIS_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_davis_version: ${DAVIS_VERSION} (expected a Davis release version such as ${DAVIS_PINNED_VERSION})"
  exit 1
fi

davis_port_valid() {
  local name="$1" val="$2"
  if [[ ! "$val" =~ ^[0-9]+$ ]] || ((val < 1 || val > 65535)); then
    msg_error "Invalid ${name} value: ${val} (expected an integer between 1 and 65535)"
    return 1
  fi
  return 0
}

davis_host_valid() {
  local host="$1"
  if [[ "${host}" == "localhost" ]]; then
    return 0
  fi
  if [[ "${host}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local octet
    for octet in "${BASH_REMATCH[@]:1}"; do
      if ((10#${octet} > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

if ! davis_port_valid DAVIS_PORT "${DAVIS_PORT}"; then
  exit 1
fi
if ! davis_host_valid "${DAVIS_HOST}"; then
  msg_error "Invalid DAVIS_HOST value: ${DAVIS_HOST} (expected an IPv4 bind such as 0.0.0.0, 127.0.0.1, or localhost)"
  exit 1
fi
if [[ ! "${DAVIS_WORKERS}" =~ ^[0-9]+$ ]] || ((DAVIS_WORKERS < 1 || DAVIS_WORKERS > 32)); then
  msg_error "Invalid DAVIS_WORKERS value: ${DAVIS_WORKERS} (expected an integer between 1 and 32)"
  exit 1
fi

davis_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

davis_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  case "$code" in
  200 | 301 | 302 | 303 | 307 | 308 | 401)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

davis_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(davis_probe_host "${DAVIS_HOST}")"
  port="${DAVIS_PORT}"
  case "$probe_host" in
  127.0.0.1)
    probe_url="${DAVIS_SCHEME}://127.0.0.1:${port}/"
    ;;
  *)
    # Specific LAN bind: curl defaults to plain HTTP, no literal scheme
    # with an interpolated remote host (Sonar S5332).
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if davis_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

davis_write_router() {
  local router_file="$1"
  mkdir -p "$(dirname "${router_file}")"
  cat >"${router_file}" <<'PHP'
<?php
// Router for the PHP built-in server serving the Davis public/ docroot.
// Static files are served by the built-in server itself; everything
// else goes through the Symfony front controller, with PATH_INFO style
// DAV URLs (e.g. /principals/users/<name>/) rewritten onto it.
$docroot = $_SERVER['DOCUMENT_ROOT'] ?? '';
$realRoot = $docroot !== '' ? realpath($docroot) : false;
if ($realRoot === false) {
    http_response_code(500);
    exit;
}
$uri = parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH) ?: '/';
$decoded = rawurldecode($uri);
if (str_contains($decoded, "\0")) {
    http_response_code(400);
    exit;
}
foreach (explode('/', trim($decoded, '/')) as $segment) {
    if ($segment !== '' && $segment[0] === '.') {
        http_response_code(404);
        exit;
    }
}
if ($decoded === '/') {
    $decoded = '/index.php';
}
$full = realpath($docroot . $decoded);
if ($full !== false && str_starts_with($full, $realRoot . DIRECTORY_SEPARATOR) && is_file($full)) {
    if (preg_match('#^(.+?\.php)(/.*)?$#', $decoded, $matches)) {
        if (($matches[2] ?? '') === '') {
            return false;
        }
        $_SERVER['SCRIPT_FILENAME'] = $full;
        $_SERVER['SCRIPT_NAME'] = $matches[1];
        $_SERVER['PHP_SELF'] = $matches[1] . $matches[2];
        $_SERVER['PATH_INFO'] = $matches[2];
        $_SERVER['ORIG_PATH_INFO'] = $matches[2];
        chdir(dirname($full));
        require $full;
        return true;
    }
    return false;
}
if (preg_match('#^(.+?\.php)(/.*)?$#', $decoded, $matches)) {
    $script = realpath($docroot . $matches[1]);
    if ($script !== false && str_starts_with($script, $realRoot . DIRECTORY_SEPARATOR) && is_file($script)) {
        $_SERVER['SCRIPT_FILENAME'] = $script;
        $_SERVER['SCRIPT_NAME'] = $matches[1];
        $_SERVER['PHP_SELF'] = $matches[1] . ($matches[2] ?? '');
        $_SERVER['PATH_INFO'] = $matches[2] ?? '';
        $_SERVER['ORIG_PATH_INFO'] = $_SERVER['PATH_INFO'];
        chdir(dirname($script));
        require $script;
        return true;
    }
}
$_SERVER['SCRIPT_FILENAME'] = $realRoot . '/index.php';
$_SERVER['SCRIPT_NAME'] = '/index.php';
$_SERVER['PHP_SELF'] = '/index.php';
$_SERVER['PATH_INFO'] = '';
$_SERVER['ORIG_PATH_INFO'] = '';
chdir($realRoot);
require $realRoot . '/index.php';
return true;
PHP
}

davis_write_launcher() {
  local launcher_path="$1"
  mkdir -p "$(dirname "${launcher_path}")"
  cat >"${launcher_path}" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

DAVIS_APP="/opt/davis/app"
DAVIS_ROUTER="/opt/davis/router.php"
DAVIS_ENV_FILE="/opt/davis/davis.env"
DAVIS_VERSION_FILE="/opt/davis/version"
DAVIS_PHP_ARGS=(
  -d memory_limit=512M
  -d max_input_vars=10000
  -d upload_max_filesize=512M
  -d post_max_size=512M
  -d max_execution_time=300
  -d display_errors=Off
  -d log_errors=On
)

case "${1:-}" in
  -h|--help)
    cat <<'USAGE'
Usage: davis [serve|console|worker|doctor|--version|--help]

  serve     run Davis via PHP's built-in HTTP server (default)
  console   run the Symfony console: davis console <command> [args...]
  worker    run the Messenger consumer loop (davis-worker unit)
  doctor    verify PHP version and required extensions
USAGE
    exit 0
    ;;
  --version)
    version="$(tr -d '[:space:]' <"$DAVIS_VERSION_FILE" 2>/dev/null || printf '%s' 'unknown')"
    printf 'davis %s (upstream tchapi/davis %s)\n' "$version" "$version"
    exit 0
    ;;
  "")
    set -- serve
    ;;
  serve|console|worker|doctor)
    ;;
  *)
    printf 'davis: unknown command: %s (try davis --help)\n' "$1" >&2
    exit 2
    ;;
esac

# Load the bind configuration when readable (manual runs as root);
# under systemd the same values arrive via EnvironmentFile and this
# file is mode 0600 root:root, unreadable to the davis user, so only
# the allowlisted keys below are picked up either way.
if [[ -r "$DAVIS_ENV_FILE" ]]; then
  while IFS='=' read -r env_key env_val || [[ -n "${env_key:-}" ]]; do
    env_key="${env_key%$'\r'}"
    env_val="${env_val%$'\r'}"
    case "$env_key" in
      DAVIS_HOST|DAVIS_PORT|DAVIS_WORKERS)
        if [[ -n "$env_val" ]]; then
          export "$env_key=$env_val"
        fi
        ;;
      *)
        ;;
    esac
  done <"$DAVIS_ENV_FILE"
  unset env_key env_val
fi

DAVIS_HOST="${DAVIS_HOST:-0.0.0.0}"
DAVIS_PORT="${DAVIS_PORT:-18180}"
DAVIS_WORKERS="${DAVIS_WORKERS:-4}"

case "$DAVIS_PORT" in
  '' | *[!0-9]*)
    printf 'davis: invalid DAVIS_PORT: %s\n' "$DAVIS_PORT" >&2
    exit 1
    ;;
  *)
    if ((DAVIS_PORT < 1 || DAVIS_PORT > 65535)); then
      printf 'davis: DAVIS_PORT out of range (1-65535): %s\n' "$DAVIS_PORT" >&2
      exit 1
    fi
    ;;
esac
case "$DAVIS_HOST" in
  '' | *[!A-Za-z0-9.:-]*)
    printf 'davis: invalid DAVIS_HOST: %s\n' "$DAVIS_HOST" >&2
    exit 1
    ;;
  *) ;;
esac
case "$DAVIS_WORKERS" in
  '' | *[!0-9]*)
    printf 'davis: invalid DAVIS_WORKERS: %s\n' "$DAVIS_WORKERS" >&2
    exit 1
    ;;
  *)
    if ((DAVIS_WORKERS < 1 || DAVIS_WORKERS > 32)); then
      printf 'davis: DAVIS_WORKERS out of range (1-32): %s\n' "$DAVIS_WORKERS" >&2
      exit 1
    fi
    ;;
esac
if [[ ! -f "$DAVIS_APP/bin/console" || ! -f "$DAVIS_APP/public/index.php" ]]; then
  printf 'davis: application tree not found at %s\n' "$DAVIS_APP" >&2
  exit 1
fi
if [[ ! -f "$DAVIS_ROUTER" ]]; then
  printf 'davis: router not found at %s\n' "$DAVIS_ROUTER" >&2
  exit 1
fi

export APP_ENV="${APP_ENV:-prod}"
export APP_DEBUG="${APP_DEBUG:-0}"

command="$1"
shift || true

case "$command" in
  doctor)
    exec php -d display_errors=On -r '
      $required = ["ctype", "curl", "dom", "fileinfo", "filter", "gd", "hash", "iconv", "intl", "json", "libxml", "mbstring", "openssl", "pcre", "pdo", "pdo_sqlite", "simplexml", "spl", "xml", "xmlreader", "xmlwriter", "zip"];
      if (version_compare(PHP_VERSION, "8.2.0", "<")) {
        fwrite(STDERR, "PHP " . PHP_VERSION . " is older than the Davis minimum 8.2.0\n");
        exit (1);
      }
      $missing = array_values(array_filter($required, fn ($e) => !extension_loaded($e)));
      if ($missing) {
        fwrite(STDERR, "missing required PHP extensions: " . implode(", ", $missing) . "\n");
        exit (1);
      }
      echo "PHP " . PHP_VERSION . " Davis requirements OK\n";
    '
    ;;
  serve)
    bind="$DAVIS_HOST:$DAVIS_PORT"
    case "$DAVIS_HOST" in
      *:*)
        [[ "$DAVIS_HOST" != \[*\] ]] && bind="[${DAVIS_HOST}]:${DAVIS_PORT}"
        ;;
      *) ;;
    esac
    export PHP_CLI_SERVER_WORKERS="$DAVIS_WORKERS"
    exec php "${DAVIS_PHP_ARGS[@]}" -S "$bind" -t "$DAVIS_APP/public" "$DAVIS_ROUTER"
    ;;
  console)
    cd "$DAVIS_APP"
    exec php "${DAVIS_PHP_ARGS[@]}" bin/console "$@"
    ;;
  worker)
    cd "$DAVIS_APP"
    while true; do
      php "${DAVIS_PHP_ARGS[@]}" bin/console messenger:consume async --time-limit=3600 || true
      sleep 5
    done
    ;;
esac
EOS
  chmod 755 "${launcher_path}"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  tar \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing PHP"
PHP_VERSION="8.4" PHP_FPM="NO" PHP_APACHE="NO" \
  PHP_MODULE="intl,mbstring,xml,zip,curl,gd" \
  PHP_UPLOAD_MAX_FILESIZE="512M" PHP_POST_MAX_SIZE="512M" \
  PHP_MEMORY_LIMIT="512M" PHP_MAX_EXECUTION_TIME="300" \
  setup_php
php_version="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null || true)"
case "${php_version}" in
  8.4 | 8.5 | 8.6)
    # Davis supports PHP 8.2-8.6; Debian 13 ships 8.4.
    ;;
  *)
    msg_error "Davis requires PHP 8.2 or newer after setup_php (found: ${php_version:-none}); refusing to enable a broken service."
    exit 1
    ;;
esac
# pdo_sqlite ships in Debian's php<X.Y>-sqlite3 package, which
# setup_php's module list cannot name; install the remaining
# extensions for the PHP actually provisioned and fail closed below
# if any required extension is missing.
$STD apt-get install -y \
  "php${php_version}-intl" \
  "php${php_version}-mbstring" \
  "php${php_version}-xml" \
  "php${php_version}-curl" \
  "php${php_version}-zip" \
  "php${php_version}-gd" \
  "php${php_version}-sqlite3"
msg_ok "Installed PHP ${php_version}"

msg_info "Installing Composer"
setup_composer
msg_ok "Installed Composer"

msg_info "Creating Davis Service User"
if ! id -u davis >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /var/lib/davis --shell /usr/sbin/nologin davis
fi
msg_ok "Created Davis Service User"

msg_info "Fetching and building Davis ${DAVIS_VERSION} from GitHub"
build_work="$(mktemp -d)"
archive="${build_work}/davis.tar.gz"
tarball_url="https://github.com/${DAVIS_REPO}/archive/refs/tags/v${DAVIS_VERSION}.tar.gz"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 -o "${archive}" "${tarball_url}"; then
  rm -rf "${build_work}"
  msg_error "Failed to download Davis ${DAVIS_VERSION} archive."
  exit 1
fi
mkdir -p "${build_work}/src"
if ! tar -xzf "${archive}" -C "${build_work}/src" --strip-components=1; then
  rm -rf "${build_work}"
  msg_error "Failed to extract Davis ${DAVIS_VERSION} archive."
  exit 1
fi
if [[ ! -f "${build_work}/src/bin/console" || ! -f "${build_work}/src/public/index.php" || ! -f "${build_work}/src/composer.json" ]]; then
  rm -rf "${build_work}"
  msg_error "Davis ${DAVIS_VERSION} archive has an unexpected layout (missing bin/console, public/index.php or composer.json)."
  exit 1
fi
# --no-scripts: post-install cache clears need the seeded .env.local
# (APP_SECRET, DATABASE_URL) which only exists after the app tree is
# in place; the installer runs cache:clear itself below.
if ! COMPOSER_ALLOW_SUPERUSER=1 composer install \
  --working-dir="${build_work}/src" \
  --no-dev \
  --no-interaction \
  --prefer-dist \
  --optimize-autoloader \
  --no-scripts; then
  rm -rf "${build_work}"
  msg_error "Composer install failed for Davis ${DAVIS_VERSION}."
  exit 1
fi
if [[ ! -f "${build_work}/src/vendor/autoload.php" ]]; then
  rm -rf "${build_work}"
  msg_error "Composer install produced no vendor/autoload.php."
  exit 1
fi

rm -rf "${DAVIS_APP_DIR}"
mkdir -p "${DAVIS_APP_DIR}"
cp -a "${build_work}/src/." "${DAVIS_APP_DIR}/"
rm -rf "${build_work}"
chown -R davis:davis "${DAVIS_APP_DIR}"
mkdir -p "${DAVIS_APP_DIR}/var/cache" "${DAVIS_APP_DIR}/var/log"
chown -R davis:davis "${DAVIS_APP_DIR}/var"
printf '%s\n' "${DAVIS_VERSION}" >"${DAVIS_VERSION_FILE}"
msg_ok "Installed Davis ${DAVIS_VERSION} application tree"

davis_write_router "${DAVIS_ROUTER_FILE}"
davis_write_launcher /usr/local/bin/davis

msg_info "Checking Davis PHP runtime requirements"
if ! davis doctor; then
  msg_error "Davis PHP requirements check failed (davis doctor); refusing to enable the service."
  exit 1
fi
msg_ok "Davis PHP requirements check passed"

msg_info "Seeding Davis configuration"
mkdir -p "$(dirname "${DAVIS_DB_FILE}")"
touch "${DAVIS_DB_FILE}"
chown davis:davis "${DAVIS_DB_FILE}"
chmod 0640 "${DAVIS_DB_FILE}"
chown davis:davis "$(dirname "${DAVIS_DB_FILE}")"
chmod 0750 "$(dirname "${DAVIS_DB_FILE}")" 2>/dev/null || true

if [[ -s "${DAVIS_APP_DIR}/.env.local" ]]; then
  msg_info "Existing ${DAVIS_APP_DIR}/.env.local preserved"
else
  davis_secret="$(openssl rand -hex 32)"
  (
    umask 077
    cat >"${DAVIS_APP_DIR}/.env.local" <<EOF
APP_ENV=prod
APP_DEBUG=0
APP_SECRET=${davis_secret}
DATABASE_URL=sqlite:///${DAVIS_DB_FILE}
MAILER_DSN=null://null
EOF
  )
  chown davis:davis "${DAVIS_APP_DIR}/.env.local"
  chmod 0600 "${DAVIS_APP_DIR}/.env.local"
  unset davis_secret
fi

if [[ -s "${DAVIS_ENV_FILE}" ]]; then
  msg_info "Existing ${DAVIS_ENV_FILE} preserved"
else
  (
    umask 077
    cat >"${DAVIS_ENV_FILE}" <<EOF
# Davis runtime environment (systemd EnvironmentFile, mode 0600).
# DAVIS_HOST/DAVIS_PORT/DAVIS_WORKERS are operator-editable; apply
# edits with: systemctl restart davis
DAVIS_HOST=${DAVIS_HOST}
DAVIS_PORT=${DAVIS_PORT}
DAVIS_WORKERS=${DAVIS_WORKERS}
EOF
  )
  chmod 0600 "${DAVIS_ENV_FILE}"
fi
msg_ok "Seeded Davis configuration"

msg_info "Initializing Davis database and cache"
if ! runuser -u davis -- env HOME=/var/lib/davis /usr/local/bin/davis console doctrine:migrations:migrate --no-interaction; then
  msg_info "Doctrine migrations did not run; falling back to schema creation"
  if ! runuser -u davis -- env HOME=/var/lib/davis /usr/local/bin/davis console doctrine:schema:create --no-interaction; then
    msg_error "Davis database initialization failed (migrations and schema:create both failed); check ${DAVIS_DB_FILE} permissions."
    exit 1
  fi
fi
if ! runuser -u davis -- env HOME=/var/lib/davis /usr/local/bin/davis console cache:clear --no-interaction; then
  msg_error "Davis cache clear failed; check journalctl (service not enabled)."
  exit 1
fi
msg_ok "Initialized Davis database and cache"

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/davis.service
[Unit]
Description=Davis DAV server (CalDAV, CardDAV, WebDAV)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=davis
Group=davis
EnvironmentFile=${DAVIS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=HOME=/var/lib/davis
ExecStart=/usr/local/bin/davis serve
WorkingDirectory=${DAVIS_APP_DIR}
Restart=on-failure
RestartSec=5
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/davis-worker.service
[Unit]
Description=Davis Messenger worker (scheduled jobs and mail)
After=network-online.target davis.service
Wants=network-online.target davis.service

[Service]
Type=simple
User=davis
Group=davis
EnvironmentFile=${DAVIS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=HOME=/var/lib/davis
ExecStart=/usr/local/bin/davis worker
WorkingDirectory=${DAVIS_APP_DIR}
Restart=on-failure
RestartSec=10
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q davis davis-worker
systemctl restart davis
msg_ok "Created Services"

msg_info "Waiting for Davis health probe"
if ! davis_wait_for_health; then
  msg_error "Davis did not answer on ${DAVIS_SCHEME}://$(davis_probe_host "${DAVIS_HOST}"):${DAVIS_PORT}/ within 180 seconds. Check: journalctl -u davis -n 50 --no-pager"
  exit 1
fi
msg_ok "Davis health probe passed"

if systemctl start davis-worker; then
  msg_ok "Started Davis Messenger worker"
else
  msg_warn "Could not start davis-worker; the web service is running, but scheduled jobs and mail notifications need it. Check: journalctl -u davis-worker -n 50 --no-pager"
fi

case "${DAVIS_HOST}" in
127.* | localhost)
  msg_info "Note: Davis binds loopback (${DAVIS_HOST}:${DAVIS_PORT}) in plain HTTP. Front it with your own TLS reverse proxy before exposing it beyond this host; set DAVIS_HOST in ${DAVIS_ENV_FILE} and restart the service to bind an address directly."
  ;;
*)
  msg_info "Warning: Davis binds ${DAVIS_HOST}:${DAVIS_PORT} in plain HTTP (no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy (for example Caddy, upstream's standalone image flavour) and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: open ${DAVIS_SCHEME}://<this-container>:${DAVIS_PORT}/ and create the first administrator account from the web interface on first run. DAV endpoints live under the web root (principals, calendars and address books); point CalDAV/CardDAV clients at ${DAVIS_SCHEME}://<this-container>:${DAVIS_PORT}/."
msg_info "Note: application secret and SQLite DATABASE_URL live in ${DAVIS_APP_DIR}/.env.local (mode 0600, davis-owned); the SQLite database is ${DAVIS_DB_FILE}. Both are preserved across updates. Mail sending is disabled by default (MAILER_DSN=null://null in .env.local); edit it to your SMTP server to enable scheduling notifications."

motd_ssh
customize
cleanup_lxc
