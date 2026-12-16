#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/goncalojbsousa/gamehub-backlog

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# GameHub Backlog settings. All values can be preset for unattended installs.
#   GAMEHUB_BACKLOG_VERSION    Tap package version (default:
#                              0.1.0.20260224-git196a9b8083a3, the
#                              version pinned by the tap formula). Keep the
#                              pin in step with the tap package; see the
#                              releases-shaped manifest note at
#                              tap_pkg_install below.
#   GAMEHUB_BACKLOG_HOST       Listen address written to the env file as
#                              HOSTNAME (default: var_gamehub_backlog_host
#                              from the ct script, else 127.0.0.1, the tap
#                              formula service bind. Set 0.0.0.0 or a LAN
#                              address only behind a TLS reverse proxy: the
#                              Next.js server speaks plain HTTP.)
#   GAMEHUB_BACKLOG_PORT       Listen port (default: var_gamehub_backlog_port
#                              from the ct script, else 18048, the tap
#                              registry port; upstream's next start default
#                              is all interfaces on 3000)
#   GAMEHUB_BACKLOG_URL        Public origin written to the env file as
#                              NEXTAUTH_URL (default:
#                              var_gamehub_backlog_url from the ct script,
#                              else http://127.0.0.1:18048). Set the public
#                              TLS origin when fronting the service behind
#                              a reverse proxy: upstream builds Steam
#                              callbacks and host checks from it.
#   TAP_ARCH                   Tap package arch (default: linux-x86_64, the
#                              only arch the standalone pipeline publishes
#                              for this package)
#   TAP_RELEASE_BASE           Tap release base override (default: the
#                              per-package gamehub-backlog-latest rolling
#                              release)
# The tap package is a self-locating launcher plus the Next.js
# standalone server, pinned Prisma schema/migrations, and a keg-local
# Prisma CLI. PostgreSQL 16 is external to the package and runs in this
# container via the core setup_postgresql helpers (database and user
# "gamehub"); the installer generates the database password once and runs
# the keg-local prisma migrate deploy once (idempotent; the formula
# deliberately does not migrate on boot). The updater re-runs it after
# each package swap. Required boot variables (DATABASE_URL, AUTH_SECRET)
# plus at least one complete sign-in provider are read by the launcher
# from the mode-0600 per-service env file and never regenerated over an
# existing env file: a new AUTH_SECRET signs every user out and a new
# database password breaks the matching PostgreSQL role. The Steam
# provider secret and IGDB Twitch credentials are seeded as clearly
# marked placeholders so the service boots and answers its local health
# probe; the operator replaces them (and/or configures Google, Discord,
# or email sign-in) before signing in or loading game data.
GAMEHUB_BACKLOG_VERSION="${GAMEHUB_BACKLOG_VERSION:-0.1.0.20260224-git196a9b8083a3}"
GAMEHUB_BACKLOG_HOST="${GAMEHUB_BACKLOG_HOST:-${var_gamehub_backlog_host:-127.0.0.1}}"
GAMEHUB_BACKLOG_PORT="${GAMEHUB_BACKLOG_PORT:-${var_gamehub_backlog_port:-18048}}"
GAMEHUB_BACKLOG_URL="${GAMEHUB_BACKLOG_URL:-${var_gamehub_backlog_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services gamehub-backlog.env).
# It holds the database password and app secrets, so it is mode 0600.
GAMEHUB_BACKLOG_ENV_FILE="/opt/gamehub-backlog/gamehub-backlog.env"
GAMEHUB_BACKLOG_CREDS_FILE="/root/gamehub-backlog-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
gamehub_backlog_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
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

gamehub_backlog_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! gamehub_backlog_port_valid GAMEHUB_BACKLOG_PORT "$GAMEHUB_BACKLOG_PORT"; then
  exit 1
fi
if ! gamehub_backlog_host_valid "$GAMEHUB_BACKLOG_HOST"; then
  msg_error "Invalid GAMEHUB_BACKLOG_HOST value: $GAMEHUB_BACKLOG_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$GAMEHUB_BACKLOG_VERSION" == "latest" || ! "$GAMEHUB_BACKLOG_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GAMEHUB_BACKLOG_VERSION" == *".."* ]]; then
  msg_error "Invalid GAMEHUB_BACKLOG_VERSION value: $GAMEHUB_BACKLOG_VERSION (expected an exact version such as 0.1.0.20260224-git196a9b8083a3)"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset. A bare IP keeps this default free of any
# clear-text scheme literal in variable position; the launcher needs
# the full origin, so the scheme is attached exactly once here.
if [[ -z "$GAMEHUB_BACKLOG_URL" ]]; then
  GAMEHUB_BACKLOG_URL="http://127.0.0.1:${GAMEHUB_BACKLOG_PORT}"
fi
if [[ ! "$GAMEHUB_BACKLOG_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid GAMEHUB_BACKLOG_URL value: $GAMEHUB_BACKLOG_URL (expected a bare http(s) origin such as https://gamehub.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
gamehub_backlog_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GAMEHUB_BACKLOG_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOSTNAME/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
gamehub_backlog_env_host() {
  local host=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    host="$(gamehub_backlog_env_value HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GAMEHUB_BACKLOG_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

gamehub_backlog_env_port() {
  local port=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    port="$(gamehub_backlog_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GAMEHUB_BACKLOG_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GAMEHUB_BACKLOG_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
gamehub_backlog_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the Next.js standalone server root. The app
# answers / with a 2xx (or a 3xx redirect to sign-in/setup) once the
# server is serving; any other result keeps the wait loop going until
# the deadline. Database readiness is gated separately by the
# keg-local prisma migrate deploy that runs before the service starts.
gamehub_backlog_health_once() {
  local probe_url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2* | 3*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

gamehub_backlog_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(gamehub_backlog_probe_host "$(gamehub_backlog_env_host)")"
  port="$(gamehub_backlog_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if gamehub_backlog_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the keg-local Prisma migrations once (idempotent). Reads
# DATABASE_URL literally from the env file (never sources or prints it)
# and uses the pinned schema + CLI staged in the tap keg.
gamehub_backlog_run_migrate() {
  local prisma_cli="/opt/gamehub-backlog/current/libexec/app/node_modules/prisma/build/index.js"
  local schema="/opt/gamehub-backlog/current/share/gamehub-backlog/prisma/schema.prisma"
  local database_url=""
  if [[ ! -s "$prisma_cli" ]]; then
    msg_error "Prisma CLI not found at ${prisma_cli}; the tap package did not stage it."
    return 1
  fi
  if [[ ! -s "$schema" ]]; then
    msg_error "Prisma schema not found at ${schema}; the tap package did not stage it."
    return 1
  fi
  database_url="$(gamehub_backlog_env_value DATABASE_URL)"
  if [[ -z "$database_url" ]]; then
    msg_error "DATABASE_URL is missing from ${GAMEHUB_BACKLOG_ENV_FILE}; reinstall GameHub Backlog."
    return 1
  fi
  DATABASE_URL="$database_url" node "$prisma_cli" migrate deploy --schema "$schema"
}

# Generate the per-service env file and PostgreSQL database/user once.
# An existing env file is preserved and its secrets are never regenerated:
# a new AUTH_SECRET signs every user out, and a new database password
# breaks the matching PostgreSQL role.
gamehub_backlog_seed_env() {
  local db_password auth_secret auth_salt database_url
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    msg_info "Existing ${GAMEHUB_BACKLOG_ENV_FILE} preserved; secrets not regenerated"
  else
    mkdir -p "$(dirname "$GAMEHUB_BACKLOG_ENV_FILE")"
    db_password="$(openssl rand -hex 32)"
    auth_secret="$(openssl rand -base64 32)"
    auth_salt="$(openssl rand -hex 16)"
    # Pre-create the credentials file mode 0600 so the helper's append
    # never lands in a world-readable file, then enforce the mode again
    # after the helper has written the generated password into it.
    (
      umask 077
      : >"$GAMEHUB_BACKLOG_CREDS_FILE"
    )
    PG_DB_NAME="gamehub" PG_DB_USER="gamehub" PG_DB_PASS="$db_password" PG_DB_CREDS_FILE="$GAMEHUB_BACKLOG_CREDS_FILE" setup_postgresql_db
    chmod 600 "$GAMEHUB_BACKLOG_CREDS_FILE"
    database_url="postgresql://gamehub:${db_password}@127.0.0.1:5432/gamehub?schema=public"
    (
      umask 077
      {
        printf '# GameHub Backlog service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart gamehub-backlog\n'
        printf '# Generated secrets below are real; never rotate them casually: a new\n'
        printf '# AUTH_SECRET signs every user out, and a new database password breaks\n'
        printf '# the matching PostgreSQL role.\n'
        printf 'DATABASE_URL=%s\n' "$database_url"
        printf 'AUTH_SECRET=%s\n' "$auth_secret"
        printf 'AUTH_SALT=%s\n' "$auth_salt"
        printf 'NEXTAUTH_URL=%s\n' "$GAMEHUB_BACKLOG_URL"
        printf '# Required non-empty so the launcher boots, but still placeholders:\n'
        printf '# replace NEXTAUTH_STEAM_SECRET with a real Steam provider secret, or\n'
        printf '# configure Google (AUTH_GOOGLE_ID/AUTH_GOOGLE_SECRET), Discord\n'
        printf '# (AUTH_DISCORD_ID/AUTH_DISCORD_SECRET), or email\n'
        printf '# (EMAIL_SERVER_HOST/EMAIL_SERVER_PORT/EMAIL_SERVER_USER/\n'
        printf '# EMAIL_SERVER_PASSWORD/EMAIL_FROM) in this file. At least one\n'
        printf '# complete sign-in provider is required for users to sign in.\n'
        printf 'NEXTAUTH_STEAM_SECRET=replace-with-steam-provider-secret\n'
        printf '# IGDB game catalogue data needs Twitch developer credentials:\n'
        printf '# replace both placeholders to make search and game pages load data.\n'
        printf 'IGDB_CLIENT=replace-with-twitch-client-id\n'
        printf 'IGDB_CLIENT_SECRET=replace-with-twitch-client-secret\n'
        printf 'IGDB_API_URL=https://api.igdb.com/\n'
        printf 'HOSTNAME=%s\n' "$GAMEHUB_BACKLOG_HOST"
        printf 'PORT=%s\n' "$GAMEHUB_BACKLOG_PORT"
        printf 'NODE_ENV=production\n'
      } >"$GAMEHUB_BACKLOG_ENV_FILE"
    )
    unset db_password auth_secret auth_salt database_url
    msg_ok "Generated GameHub Backlog secrets into ${GAMEHUB_BACKLOG_ENV_FILE} (mode 0600, never printed)"
  fi
  chmod 600 "$GAMEHUB_BACKLOG_ENV_FILE"
}

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
gamehub_backlog_write_creds() {
  local ops_database_url ops_auth_secret ops_auth_salt
  if [[ ! -s "$GAMEHUB_BACKLOG_CREDS_FILE" ]]; then
    (
      umask 077
      : >"$GAMEHUB_BACKLOG_CREDS_FILE"
    )
  fi
  if ! grep -q '^AUTH_SECRET=' "$GAMEHUB_BACKLOG_CREDS_FILE" 2>/dev/null; then
    ops_database_url="$(gamehub_backlog_env_value DATABASE_URL)"
    ops_auth_secret="$(gamehub_backlog_env_value AUTH_SECRET)"
    ops_auth_salt="$(gamehub_backlog_env_value AUTH_SALT)"
    (
      umask 077
      {
        printf '# GameHub Backlog operator credentials (generated at install time, mode 0600).\n'
        printf '# Keep this file private: anyone who can read it can administer this instance.\n'
        printf '# The same values live in %s (mode 0600).\n' "$GAMEHUB_BACKLOG_ENV_FILE"
        printf 'DATABASE_URL=%s\n' "$ops_database_url"
        printf 'AUTH_SECRET=%s\n' "$ops_auth_secret"
        printf 'AUTH_SALT=%s\n' "$ops_auth_salt"
        printf '# Never rotate AUTH_SECRET casually: a new secret signs all users out.\n'
      } >>"$GAMEHUB_BACKLOG_CREDS_FILE"
    )
    unset ops_database_url ops_auth_secret ops_auth_salt
    msg_ok "Wrote operator credentials to ${GAMEHUB_BACKLOG_CREDS_FILE} (mode 0600, never printed)"
  fi
  chmod 600 "$GAMEHUB_BACKLOG_CREDS_FILE"
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
gamehub_backlog_rollback_and_probe() {
  if tap_pkg_rollback gamehub-backlog; then
    ln -sf /opt/gamehub-backlog/current/bin/gamehub-backlog /usr/local/bin/gamehub-backlog
    systemctl restart gamehub-backlog || true
    if gamehub_backlog_wait_for_health; then
      msg_error "Rolled back to the previous GameHub Backlog version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the / probe; check journalctl -u gamehub-backlog"
    fi
  else
    msg_error "Rollback failed; check journalctl -u gamehub-backlog"
  fi
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "GameHub Backlog requires Node 24.x on PATH (found: ${node_major:-none}); refusing to enable a service the packaged build targets."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (gamehub-backlog-latest / gamehub-backlog-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the gamehub-backlog standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/gamehub-backlog-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing GameHub Backlog from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,
# "latest":...,"releases":{"<version>":{"linux-x86_64":{...}}}}), so
# resolving "latest" finds no entry and fails closed. Keep the pin in
# step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install gamehub-backlog "$GAMEHUB_BACKLOG_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of gamehub-backlog failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=gamehub-backlog); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/gamehub-backlog/current/bin/gamehub-backlog ]]; then
  msg_error "Tap package activated but /opt/gamehub-backlog/current/bin/gamehub-backlog is missing or not executable."
  exit 1
fi
ln -sf /opt/gamehub-backlog/current/bin/gamehub-backlog /usr/local/bin/gamehub-backlog
msg_ok "Installed GameHub Backlog from the tap ($(gamehub-backlog --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone
# package that is relocated to "node" from PATH (the cal-com /
# inbox-zero pattern); an absolute path that does not exist here means
# the package was not relocated for standalone hosts. Fail closed
# instead of writing a service that cannot start.
gamehub_backlog_launcher_node="$(sed -n 's/^[[:space:]]*GAMEHUB_BACKLOG_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/gamehub-backlog/current/bin/gamehub-backlog)" | head -n 1)"
if [[ -z "$gamehub_backlog_launcher_node" ]]; then
  gamehub_backlog_launcher_node="$(sed -n 's/.*GAMEHUB_BACKLOG_NODE:=\([^}"]*\).*/\1/p' "$(readlink -f /opt/gamehub-backlog/current/bin/gamehub-backlog)" | head -n 1)"
fi
case "$gamehub_backlog_launcher_node" in
/*)
  if [[ ! -x "$gamehub_backlog_launcher_node" ]]; then
    msg_error "GameHub Backlog launcher points at nonexistent Node runtime ${gamehub_backlog_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$gamehub_backlog_launcher_node" ]]; then
    msg_error "GameHub Backlog launcher is missing GAMEHUB_BACKLOG_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "GameHub Backlog launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$gamehub_backlog_launcher_node" >/dev/null 2>&1; then
    msg_error "GameHub Backlog launcher Node runtime '${gamehub_backlog_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset gamehub_backlog_launcher_node

msg_info "Seeding GameHub Backlog service environment and PostgreSQL database"
gamehub_backlog_seed_env

msg_info "Writing GameHub Backlog operator credentials"
gamehub_backlog_write_creds

msg_info "Running GameHub Backlog database migrations (prisma migrate deploy)"
if ! gamehub_backlog_run_migrate; then
  msg_error "prisma migrate deploy failed; the service was not enabled. Fix the database/env cause and re-run the installer (the migration is idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "GameHub Backlog database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/gamehub-backlog.service
[Unit]
Description=GameHub Backlog video game backlog tracker (Next.js standalone server)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${GAMEHUB_BACKLOG_ENV_FILE}
Environment=GAMEHUB_BACKLOG_ENV_FILE=${GAMEHUB_BACKLOG_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/gamehub-backlog
WorkingDirectory=/opt/gamehub-backlog
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q gamehub-backlog
systemctl restart gamehub-backlog
msg_ok "Created Service"

msg_info "Waiting for GameHub Backlog health probe"
if ! gamehub_backlog_wait_for_health; then
  msg_error "GameHub Backlog did not pass the / probe within 180 seconds on $(gamehub_backlog_env_host):$(gamehub_backlog_env_port). Check: journalctl -u gamehub-backlog"
  exit 1
fi
msg_ok "GameHub Backlog health probe passed"

case "$(gamehub_backlog_env_host)" in
127.* | localhost)
  msg_info "Note: GameHub Backlog binds loopback ($(gamehub_backlog_env_host):$(gamehub_backlog_env_port)) in plain HTTP. For LAN or public use set HOSTNAME/PORT and NEXTAUTH_URL in ${GAMEHUB_BACKLOG_ENV_FILE}, put a TLS reverse proxy in front (the packaged Next.js server has no TLS listener configured), and restart: systemctl restart gamehub-backlog."
  ;;
*)
  msg_info "Warning: GameHub Backlog binds $(gamehub_backlog_env_host):$(gamehub_backlog_env_port) in plain HTTP (the packaged Next.js server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: NEXTAUTH_STEAM_SECRET, IGDB_CLIENT, and IGDB_CLIENT_SECRET are seeded as placeholders so the service boots and serves the local probe. Replace them with real Steam/Twitch credentials (or configure Google, Discord, or email sign-in in ${GAMEHUB_BACKLOG_ENV_FILE}) and restart the service before signing in or loading game data. Game catalogue data comes entirely from the IGDB API."

motd_ssh
customize
cleanup_lxc
