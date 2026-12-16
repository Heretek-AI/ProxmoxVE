#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ClaperCo/Claper

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Claper settings. All values can be preset for unattended installs.
#   CLAPER_VERSION      Tap package version (default: 3.3.0, the version
#                       pinned by homebrew-tap pkg/packages.json and its
#                       formula; exact versions only, because the
#                       per-package manifest is releases-shaped and
#                       "latest" resolution fails closed)
#   CLAPER_HOST         Listen address written to the env file as
#                       LISTEN_IP (default: var_claper_host from the ct
#                       script, else 127.0.0.1, the tap formula service
#                       bind). Must be an IPv4/IPv6 literal such as
#                       127.0.0.1, 0.0.0.0, ::1, or ::; upstream parses
#                       it with :inet.parse_address/1 and rejects host
#                       names. Set 0.0.0.0 or a LAN address only behind a
#                       TLS reverse proxy; the endpoint speaks plain HTTP.
#   CLAPER_PORT         Listen port (default: var_claper_port from the ct
#                       script, else 18041, the tap registry port;
#                       upstream's default is 4000)
#   CLAPER_BASE_URL     Public origin (default: var_claper_base_url from
#                       the ct script, else
#                       http://127.0.0.1:18041, the loopback launcher
#                       default). Claper bakes BASE_URL into generated
#                       URLs, cookies, and the endpoint config at boot, so
#                       changing it later requires a service restart with
#                       the new value (session cookies signed with the old
#                       URL stop matching).
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the only
#                       arch the standalone pipeline publishes for this
#                       package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package claper-latest rolling release)
#   CLAPER_LIBCRYPTO4_SRC  Optional path to a local libcrypto.so.4 file
#                       to install at /usr/local/lib when the host lacks
#                       OpenSSL 4 (otherwise the official Debian libssl4
#                       package is provisioned, checksum verified).
# The tap package is ClaperCo/Claper's Elixir/Phoenix release (pinned
# v3.3.0 source, bundled ERTS, $ORIGIN-relative paths) behind the formula
# launcher. PostgreSQL 16 is external to the package and runs in this
# container via the core setup_postgresql helpers (database and user
# "claper"; upstream's compose uses postgres:15 and requires >= 15). The
# installer generates the database password and SECRET_KEY_BASE once into
# the mode-0600 per-service env file and never regenerates them over an
# existing env file. The formula's brew service does not migrate or seed on
# boot; the installer runs claper migrate + claper seed once before
# enabling the service (both idempotent), and the updater re-runs migrate
# after each package swap. Slide conversion shells out to host Ghostscript
# (gs), ImageMagick (magick/convert), and LibreOffice
# (libreoffice/soffice, installed via Debian libreoffice-impress); the
# bundled crypto NIF also needs an OpenSSL 4 libcrypto.so.4 provider, which
# Debian 13 does not ship natively, so the installer provisions Debian's
# libssl4 package (or honours CLAPER_LIBCRYPTO4_SRC).
CLAPER_VERSION="${CLAPER_VERSION:-3.3.0}"
CLAPER_HOST="${CLAPER_HOST:-${var_claper_host:-127.0.0.1}}"
CLAPER_PORT="${CLAPER_PORT:-${var_claper_port:-18041}}"
CLAPER_BASE_URL="${CLAPER_BASE_URL:-${var_claper_base_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services claper.env). It
# holds the database password and SECRET_KEY_BASE, so it is mode 0600.
CLAPER_ENV_FILE="/opt/claper/claper.env"
CLAPER_CREDS_FILE="/root/claper-credentials.txt"
CLAPER_VAR_DIR="/opt/claper/var/claper"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Debian 13 trixie ships OpenSSL 3.5 (libcrypto.so.3) only; the formula's
# bundled crypto NIF links libcrypto.so.4. Provision the official Debian
# OpenSSL 4 shared-library package (libssl4) when the configured apt
# sources do not already offer it: pinned build and sha256, fetched over
# HTTPS from the Debian pool. It installs alongside libssl3t64.
CLAPER_LIBSSL4_VERSION="4.0.4-1"
CLAPER_LIBSSL4_SHA256="11f046ff43fafedcb6143605e2a4ccfb518fd590ddae43d52e8726db175dd60b"

claper_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | :: | ::1)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

claper_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit candidate; the range check below applies.
    ;;
  esac
  ((port >= 1 && port <= 65535))
}

claper_version_valid() {
  local version="$1"
  [[ "$version" != "latest" && "$version" =~ ^[0-9][0-9A-Za-z._-]{0,63}$ && "$version" != *".."* ]]
}

claper_base_url_valid() {
  local url="$1"
  [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]
}

if ! claper_port_valid "$CLAPER_PORT"; then
  msg_error "Invalid CLAPER_PORT value: $CLAPER_PORT (expected a port number 1-65535)"
  exit 1
fi
if ! claper_host_valid "$CLAPER_HOST"; then
  msg_error "Invalid CLAPER_HOST value: $CLAPER_HOST (expected an IP literal such as 127.0.0.1, 0.0.0.0, ::1, or ::; upstream rejects host names)"
  exit 1
fi
if ! claper_version_valid "$CLAPER_VERSION"; then
  msg_error "Invalid CLAPER_VERSION value: $CLAPER_VERSION (expected an exact version such as 3.3.0; latest resolution fails closed on the releases-shaped manifest)"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset. A bare IP keeps this default free of any
# clear-text scheme literal in variable position; the launcher needs
# the full origin, so the scheme is attached exactly once here.
if [[ -z "$CLAPER_BASE_URL" ]]; then
  CLAPER_BASE_URL="http://127.0.0.1:${CLAPER_PORT}"
fi
if ! claper_base_url_valid "$CLAPER_BASE_URL"; then
  msg_error "Invalid CLAPER_BASE_URL value: $CLAPER_BASE_URL (expected a bare http(s) origin such as https://claper.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below. The file
# is not sourced: the launcher parses its lines verbatim so percent-encoded
# and metacharacter values reach Claper unchanged.
claper_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLAPER_ENV_FILE" 2>/dev/null | tail -n 1
}

# LISTEN_IP/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values when unset or
# malformed.
claper_config_host() {
  local host="" fallback="${CLAPER_HOST:-127.0.0.1}"
  if [[ -s "$CLAPER_ENV_FILE" ]]; then
    host="$(claper_env_value LISTEN_IP)"
  fi
  if ! claper_host_valid "$host"; then
    host="$fallback"
  fi
  printf '%s\n' "$host"
}

claper_config_port() {
  local port="" fallback="${CLAPER_PORT:-18041}"
  if [[ -s "$CLAPER_ENV_FILE" ]]; then
    port="$(claper_env_value PORT)"
  fi
  if ! claper_port_valid "$port"; then
    port="$fallback"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; ::1 and a specific LAN bind are probed directly.
claper_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.*)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Local probe URL for the root route GET /. Upstream mounts the
# attendee join LiveView at / (unauthenticated), which answers HTTP 200
# once Phoenix is serving and the database connection works. Loopback
# binds probe the literal loopback URL; ::1 and a specific LAN bind are
# probed scheme-less (curl defaults to plain HTTP, the only protocol
# this endpoint speaks behind the operator's TLS reverse proxy).
claper_probe_url() {
  local probe_host port
  probe_host="$(claper_probe_host "$(claper_config_host)")"
  port="$(claper_config_port)"
  case "$probe_host" in
  127.0.0.1)
    printf 'http://127.0.0.1:%s/\n' "$port"
    ;;
  *)
    printf '%s:%s/\n' "$probe_host" "$port"
    ;;
  esac
}

# One bounded probe of the root route: HTTP 200 proves the Phoenix
# endpoint is serving.
claper_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

claper_wait_for_health() {
  local deadline probe_url
  probe_url="$(claper_probe_url)"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if claper_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# The bundled crypto NIF links libcrypto.so.4 (OpenSSL 4); the host must
# provide it or resolve a self-contained bundle from the active package.
claper_libcrypto4_available() {
  if find "${CLAPER_CURRENT_DIR:-/opt/claper/current}" -name libcrypto.so.4 -type f -print -quit 2>/dev/null | grep -q .; then
    return 0
  fi
  ldconfig -p 2>/dev/null | grep -qE 'libcrypto\.so\.4([[:space:]]|$)' || return 1
}

# Ensure an OpenSSL 4 libcrypto.so.4 provider is available before any
# release task or service boot loads the crypto NIF. An operator-supplied
# CLAPER_LIBCRYPTO4_SRC wins; next an apt-packaged libssl4; on Debian 13
# trixie (OpenSSL 3 only) fetch the pinned, sha256-verified official
# libssl4 package from the Debian pool and install it with dpkg.
claper_ensure_libcrypto4() {
  if claper_libcrypto4_available; then
    return 0
  fi
  if [[ -n "${CLAPER_LIBCRYPTO4_SRC:-}" ]]; then
    if [[ ! -f "$CLAPER_LIBCRYPTO4_SRC" || ! -s "$CLAPER_LIBCRYPTO4_SRC" ]]; then
      msg_error "CLAPER_LIBCRYPTO4_SRC is not a readable non-empty regular file: ${CLAPER_LIBCRYPTO4_SRC}"
      return 1
    fi
    mkdir -p /usr/local/lib
    install -m 0755 -o root -g root "$CLAPER_LIBCRYPTO4_SRC" /usr/local/lib/libcrypto.so.4 || return 1
    ldconfig
  elif apt-cache show libssl4 >/dev/null 2>&1; then
    if ! $STD apt install -y libssl4; then
      msg_error "Failed to install the Debian libssl4 package; provide /usr/local/lib/libcrypto.so.4 or set CLAPER_LIBCRYPTO4_SRC."
      return 1
    fi
    ldconfig
  else
    local arch=""
    arch="$(dpkg --print-architecture 2>/dev/null || true)"
    if [[ "$arch" != "amd64" ]]; then
      msg_error "OpenSSL 4 libcrypto.so.4 is missing and the configured apt sources do not offer libssl4; for ${arch:-unknown} install a libcrypto.so.4 provider into /usr/local/lib (or set CLAPER_LIBCRYPTO4_SRC) and run ldconfig."
      return 1
    fi
    local deb_url="https://deb.debian.org/debian/pool/main/o/openssl/libssl4_${CLAPER_LIBSSL4_VERSION}_amd64.deb"
    local deb_tmp=""
    deb_tmp="$(mktemp /tmp/claper-libssl4.XXXXXX.deb)" || return 1
    if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 120 -o "$deb_tmp" "$deb_url"; then
      rm -f "$deb_tmp"
      msg_error "Failed to download the Debian libssl4 package from ${deb_url}; provide /usr/local/lib/libcrypto.so.4 or set CLAPER_LIBCRYPTO4_SRC."
      return 1
    fi
    if ! printf '%s  %s\n' "$CLAPER_LIBSSL4_SHA256" "$deb_tmp" | sha256sum -c --status; then
      local actual=""
      actual="$(sha256sum "$deb_tmp" | awk '{print $1}')"
      rm -f "$deb_tmp"
      msg_error "libssl4 checksum mismatch (expected ${CLAPER_LIBSSL4_SHA256}, got ${actual}); refusing to install"
      return 1
    fi
    # libssl4 depends on openssl-provider-legacy (present in trixie's apt
    # sources); install it first so dpkg -i resolves the dependency.
    if apt-cache show openssl-provider-legacy >/dev/null 2>&1; then
      if ! $STD apt install -y openssl-provider-legacy; then
        rm -f "$deb_tmp"
        msg_error "Failed to install openssl-provider-legacy required by libssl4"
        return 1
      fi
    fi
    if ! $STD dpkg -i "$deb_tmp"; then
      rm -f "$deb_tmp"
      msg_error "Failed to install the Debian libssl4 package (dpkg -i); provide /usr/local/lib/libcrypto.so.4 or set CLAPER_LIBCRYPTO4_SRC."
      return 1
    fi
    rm -f "$deb_tmp"
    ldconfig
  fi
  if ! claper_libcrypto4_available; then
    msg_error "OpenSSL 4 libcrypto.so.4 provider is still missing after installation; provide /usr/local/lib/libcrypto.so.4 (or set CLAPER_LIBCRYPTO4_SRC to a local file) and run ldconfig, then re-run the installer."
    return 1
  fi
  return 0
}

# Write the initial per-service env file (mode 0600) and create the
# stable storage directory outside the versioned tap keg. Called only
# when no env file exists; secrets are never regenerated over a preserved
# file. The launcher parses KEY=value lines verbatim (no shell quoting).
claper_write_env_file() {
  local db_password="$1"
  local secret_key_base="$2"
  local database_url="postgres://claper:${db_password}@127.0.0.1:5432/claper"
  mkdir -p "$(dirname "$CLAPER_ENV_FILE")" "$CLAPER_VAR_DIR/uploads"
  chmod 700 "$(dirname "$CLAPER_ENV_FILE")" "$CLAPER_VAR_DIR" "$CLAPER_VAR_DIR/uploads"
  (
    umask 077
    {
      printf '# Claper service environment (launcher CLAPER_ENV_FILE, mode 0600).\n'
      printf '# Parsed verbatim by the claper launcher: one KEY=value per line, no quotes.\n'
      printf '# Apply edits with: systemctl restart claper\n'
      printf '# Generated secrets below are real; never rotate them casually or commit them.\n'
      printf 'DATABASE_URL=%s\n' "$database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$secret_key_base"
      printf 'LISTEN_IP=%s\n' "$CLAPER_HOST"
      printf 'PORT=%s\n' "$CLAPER_PORT"
      printf 'BASE_URL=%s\n' "$CLAPER_BASE_URL"
      printf 'PRESENTATION_STORAGE_DIR=%s\n' "$CLAPER_VAR_DIR"
      printf 'PRESENTATION_STORAGE=local\n'
    } >"$CLAPER_ENV_FILE"
  )
  chmod 600 "$CLAPER_ENV_FILE"
}

# Run the pinned release's migration task (Claper.Release.migrate/0)
# with the launcher parsing the mode-0600 env file; never prints the URL.
claper_run_migrate() {
  local claper_bin="${CLAPER_BIN:-/usr/local/bin/claper}"
  CLAPER_ENV_FILE="$CLAPER_ENV_FILE" "$claper_bin" migrate
}

# Run the pinned release's seed task (Claper.Release.seeds/0) once at
# install; it creates the default admin when no users exist and is
# idempotent on reinstall.
claper_run_seed() {
  local claper_bin="${CLAPER_BIN:-/usr/local/bin/claper}"
  CLAPER_ENV_FILE="$CLAPER_ENV_FILE" "$claper_bin" seed
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  ghostscript \
  imagemagick \
  jq \
  libreoffice-impress \
  openssl \
  zstd
if ! command -v gs >/dev/null 2>&1; then
  msg_error "Ghostscript (gs) is missing after installing ghostscript; Claper slide conversion requires it."
  exit 1
fi
if ! command -v magick >/dev/null 2>&1 && ! command -v convert >/dev/null 2>&1; then
  msg_error "ImageMagick (magick/convert) is missing after installing imagemagick; Claper thumbnail conversion requires it."
  exit 1
fi
if ! command -v libreoffice >/dev/null 2>&1 && ! command -v soffice >/dev/null 2>&1; then
  msg_error "LibreOffice (libreoffice/soffice) is missing after installing libreoffice-impress; PPT/PPTX uploads require it."
  exit 1
fi
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Provisioning OpenSSL 4 libcrypto.so.4 provider"
if ! claper_ensure_libcrypto4; then
  exit 1
fi
msg_ok "Provisioned OpenSSL 4 libcrypto.so.4 provider"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"; then
  msg_error "Failed to fetch tap-pkg helper from ${COMMUNITY_SCRIPTS_URL}"
  exit 1
fi
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates a per-package rolling release
# (claper-latest, never the repository-wide latest; the claper-latest
# release publish is in flight for 3.3.0), so point tap-pkg at that tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/claper-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Claper from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"3.3.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install claper "$CLAPER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of claper failed (nothing was activated). The standalone package claper-${CLAPER_VERSION}-${TAP_ARCH}.tar.zst must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=claper; the claper-latest release publish may still be in flight); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/claper/current/bin/claper ]]; then
  msg_error "Tap package activated but /opt/claper/current/bin/claper is missing or not executable."
  exit 1
fi
ln -sf /opt/claper/current/bin/claper /usr/local/bin/claper
msg_ok "Installed Claper from the tap ($(/usr/local/bin/claper --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Claper service environment and PostgreSQL database"
if [[ -s "$CLAPER_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role and a new SECRET_KEY_BASE
  # invalidates existing signed cookies/sessions. PostgreSQL and its role
  # persist across reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${CLAPER_ENV_FILE} preserved; secrets not regenerated"
else
  claper_db_password="$(openssl rand -hex 32)"
  claper_secret_key_base="$(openssl rand -base64 48)"
  # openssl rand -base64 48 yields 64 characters; refuse to seed anything
  # shorter than the launcher/upstream 32-byte minimum.
  claper_secret_bytes="$(printf '%s' "$claper_secret_key_base" | LC_ALL=C wc -c | tr -d '[:space:]')"
  if [[ -z "$claper_secret_bytes" || "$claper_secret_bytes" -lt 32 ]]; then
    msg_error "Generated SECRET_KEY_BASE is shorter than 32 bytes; refusing to seed a secret the launcher would reject."
    exit 1
  fi
  unset claper_secret_bytes
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$CLAPER_CREDS_FILE"
  )
  PG_DB_NAME="claper" PG_DB_USER="claper" PG_DB_PASS="$claper_db_password" PG_DB_CREDS_FILE="$CLAPER_CREDS_FILE" setup_postgresql_db
  chmod 600 "$CLAPER_CREDS_FILE"
  claper_write_env_file "$claper_db_password" "$claper_secret_key_base"
  unset claper_db_password claper_secret_key_base
  msg_ok "Generated Claper secrets into ${CLAPER_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CLAPER_ENV_FILE"

# The storage directory lives outside the versioned tap keg so uploads
# survive updates; PRESENTATION_STORAGE_DIR points at the parent (the
# release appends /uploads).
mkdir -p "$CLAPER_VAR_DIR/uploads"
chmod 700 "$CLAPER_VAR_DIR" "$CLAPER_VAR_DIR/uploads"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$CLAPER_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$CLAPER_CREDS_FILE"
  )
fi
if ! grep -q '^SECRET_KEY_BASE=' "$CLAPER_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(claper_env_value DATABASE_URL)"
  ops_secret_key_base="$(claper_env_value SECRET_KEY_BASE)"
  (
    umask 077
    {
      printf '# Claper operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$CLAPER_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$ops_secret_key_base"
    } >>"$CLAPER_CREDS_FILE"
  )
  unset ops_database_url ops_secret_key_base
  msg_ok "Wrote operator credentials to ${CLAPER_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CLAPER_CREDS_FILE"

msg_info "Running Claper database migrations (claper migrate)"
if ! claper_run_migrate; then
  msg_error "claper migrate failed; the service was not enabled. Fix the database/env cause and re-run the installer (the migration is idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Claper database migrations applied"

msg_info "Seeding Claper database (claper seed)"
if ! claper_run_seed; then
  msg_error "claper seed failed; the service was not enabled. Re-run the installer (the seed is idempotent) and check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Claper database seeded (default admin admin@claper.co / claper; change the password immediately)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/claper.service
[Unit]
Description=Claper interactive live presentation platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=CLAPER_ENV_FILE=${CLAPER_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=PRESENTATION_STORAGE_DIR=${CLAPER_VAR_DIR}
Environment=PRESENTATION_STORAGE=local
ExecStart=/usr/local/bin/claper start
WorkingDirectory=${CLAPER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q claper
systemctl restart claper
msg_ok "Created Service"

msg_info "Waiting for Claper HTTP probe"
if ! claper_wait_for_health; then
  msg_error "Claper did not pass the HTTP probe on / within 180 seconds at $(claper_config_host):$(claper_config_port). Check: journalctl -u claper"
  exit 1
fi
msg_ok "Claper HTTP probe passed"

case "$(claper_config_host)" in
127.* | ::1)
  msg_info "Note: Claper binds loopback ($(claper_config_host):$(claper_config_port)) in plain HTTP. For LAN or public use set LISTEN_IP/PORT/BASE_URL in ${CLAPER_ENV_FILE}, put a TLS reverse proxy in front on your public hostname, and restart: systemctl restart claper. BASE_URL is read at boot, so a change needs a restart."
  ;;
*)
  msg_info "Warning: Claper binds $(claper_config_host):$(claper_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network."
  ;;
esac
if [[ "$CLAPER_BASE_URL" == "http://127.0.0.1:${CLAPER_PORT}" ]]; then
  msg_info "Note: BASE_URL is the loopback default ${CLAPER_BASE_URL}. Set BASE_URL (var_claper_base_url) in ${CLAPER_ENV_FILE} to your public origin such as https://claper.example.com before attendees join from their phones, then restart: systemctl restart claper."
fi
msg_info "Note: claper seed created the default admin admin@claper.co / claper when no users existed; log in and change that password immediately."
msg_info "Note: slide conversion uses host Ghostscript (gs), ImageMagick (magick/convert), and LibreOffice (installed via libreoffice-impress for PPT/PPTX; PDF uploads need only Ghostscript and ImageMagick). Uploads live under ${CLAPER_VAR_DIR}/uploads (PRESENTATION_STORAGE_DIR=${CLAPER_VAR_DIR}; S3 via PRESENTATION_STORAGE=s3 and S3_* variables is supported unchanged). Erlang distribution defaults off (RELEASE_DISTRIBUTION=none); remote/stop require an explicit sname/name opt-in plus a private per-install RELEASE_COOKIE."

motd_ssh
customize
cleanup_lxc
