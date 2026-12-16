#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/elie222/inbox-zero

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Inbox Zero settings. All values can be preset for unattended installs.
#   INBOX_ZERO_VERSION    Tap package version (default: 2.30.0, the
#                         version pinned by homebrew-tap pkg/packages.json
#                         and its formula). Keep the pin in step with the
#                         tap package; see the releases-shaped manifest
#                         note at tap_pkg_install below.
#   INBOX_ZERO_HOST       Listen address written to the env file as
#                         HOSTNAME (default: var_inbox_zero_host from
#                         the ct script, else 127.0.0.1, the tap formula
#                         service bind. Set 0.0.0.0 or a LAN address
#                         only behind a TLS reverse proxy: the Next.js
#                         server speaks plain HTTP.)
#   INBOX_ZERO_PORT       Listen port (default: var_inbox_zero_port from
#                         the ct script, else 18057, the tap registry
#                         port; upstream's Docker default is 3000)
#   INBOX_ZERO_BASE_URL   Public origin baked into the client on first
#                         start (default: var_inbox_zero_base_url from
#                         the ct script, else
#                         http://127.0.0.1:18057, the loopback launcher
#                         default). The launcher rewrites the built
#                         NEXT_PUBLIC_* placeholders to these values on
#                         FIRST start only (one-shot), so set it
#                         correctly before the first start; the
#                         installer always sets it before enabling the
#                         service.
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package inbox-zero-latest rolling release)
# The tap package is a self-locating launcher plus the Next.js
# standalone server, pinned Prisma schema/migrations, and a keg-local
# Prisma CLI. PostgreSQL 16 is external to the package and runs in
# this container via the core setup_postgresql helpers (database and
# user "inboxzero"), mirroring upstream's compose postgres:16. The
# installer generates the database password once and runs the
# keg-local prisma migrate deploy once (idempotent; the formula
# deliberately does not migrate on boot); the updater re-runs it after
# each package swap. Required boot variables (AUTH_SECRET,
# EMAIL_ENCRYPT_SECRET, EMAIL_ENCRYPT_SALT, INTERNAL_API_KEY, database
# password) are generated once into the mode-0600 per-service env file
# and never regenerated over an existing env file: a new AUTH_SECRET
# signs every user out, a new database password breaks the matching
# PostgreSQL role, and a new EMAIL_ENCRYPT_SECRET cannot decrypt
# credentials already stored in the database. The Google OAuth/PubSub
# values and DEFAULT_LLM_PROVIDER are seeded as clearly marked
# placeholders so the service boots and answers its local health probe
# without real Google credentials; the operator replaces them (and adds
# a provider key) before connecting a mailbox.
INBOX_ZERO_VERSION="${INBOX_ZERO_VERSION:-2.30.0}"
INBOX_ZERO_HOST="${INBOX_ZERO_HOST:-${var_inbox_zero_host:-127.0.0.1}}"
INBOX_ZERO_PORT="${INBOX_ZERO_PORT:-${var_inbox_zero_port:-18057}}"
INBOX_ZERO_BASE_URL="${INBOX_ZERO_BASE_URL:-${var_inbox_zero_base_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services inbox-zero.env). It
# holds the database password and app secrets, so it is mode 0600.
INBOX_ZERO_ENV_FILE="/opt/inbox-zero/inbox-zero.env"
INBOX_ZERO_CREDS_FILE="/root/inbox-zero-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
inbox_zero_host_valid() {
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

inbox_zero_port_valid() {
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

if ! inbox_zero_port_valid INBOX_ZERO_PORT "$INBOX_ZERO_PORT"; then
  exit 1
fi
if ! inbox_zero_host_valid "$INBOX_ZERO_HOST"; then
  msg_error "Invalid INBOX_ZERO_HOST value: $INBOX_ZERO_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$INBOX_ZERO_VERSION" == "latest" || ! "$INBOX_ZERO_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$INBOX_ZERO_VERSION" == *".."* ]]; then
  msg_error "Invalid INBOX_ZERO_VERSION value: $INBOX_ZERO_VERSION (expected an exact version such as 2.30.0)"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset. A bare IP keeps this default free of any
# clear-text scheme literal in variable position; the launcher needs
# the full origin, so the scheme is attached exactly once here.
if [[ -z "$INBOX_ZERO_BASE_URL" ]]; then
  INBOX_ZERO_BASE_URL="http://127.0.0.1:${INBOX_ZERO_PORT}"
fi
if [[ ! "$INBOX_ZERO_BASE_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid INBOX_ZERO_BASE_URL value: $INBOX_ZERO_BASE_URL (expected a bare http(s) origin such as https://mail.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
inbox_zero_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$INBOX_ZERO_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOSTNAME/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
inbox_zero_env_host() {
  local host=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    host="$(inbox_zero_env_value HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$INBOX_ZERO_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

inbox_zero_env_port() {
  local port=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    port="$(inbox_zero_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$INBOX_ZERO_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$INBOX_ZERO_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
inbox_zero_probe_host() {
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

# One bounded probe of the upstream health route. In upstream v2.30.0
# (apps/web/app/api/health/route.ts) GET /api/health answers HTTP 200
# with JSON {"status":"ok"} when no x-health-api-key header is sent.
# That route is a lightweight liveness check and does not query the
# database; database readiness is gated separately by the
# prisma migrate deploy that runs before the service is enabled. The
# probe checks both the 200 status and the status/ok tokens in the
# body.
inbox_zero_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

inbox_zero_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(inbox_zero_probe_host "$(inbox_zero_env_host)")"
  port="$(inbox_zero_env_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if inbox_zero_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the keg-local Prisma migrations once (idempotent). Uses the
# env file (DATABASE_URL/DIRECT_URL) and the pinned schema, config and
# CLI staged in the tap keg; never prints the database URL.
inbox_zero_run_migrate() {
  local prisma_cli="/opt/inbox-zero/current/libexec/prisma-cli/node_modules/prisma/build/index.js"
  local prisma_modules="/opt/inbox-zero/current/libexec/prisma-cli/node_modules"
  local prisma_config="/opt/inbox-zero/current/share/inbox-zero/prisma.config.ts"
  if [[ ! -s "$prisma_cli" ]]; then
    msg_error "Prisma CLI not found at ${prisma_cli}; the tap package did not stage it."
    return 1
  fi
  if [[ ! -s "$prisma_config" ]]; then
    msg_error "Prisma config not found at ${prisma_config}; the tap package did not stage it."
    return 1
  fi
  (
    set -a
    # shellcheck source=/dev/null
    source "$INBOX_ZERO_ENV_FILE"
    set +a
    NODE_PATH="$prisma_modules" node "$prisma_cli" migrate deploy --config "$prisma_config"
  )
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
  msg_error "Inbox Zero requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged build targets."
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
# releases (inbox-zero-latest / inbox-zero-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the inbox-zero standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/inbox-zero-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Inbox Zero from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"2.30.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install inbox-zero "$INBOX_ZERO_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of inbox-zero failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=inbox-zero); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/inbox-zero/current/bin/inbox-zero ]]; then
  msg_error "Tap package activated but /opt/inbox-zero/current/bin/inbox-zero is missing or not executable."
  exit 1
fi
ln -sf /opt/inbox-zero/current/bin/inbox-zero /usr/local/bin/inbox-zero
msg_ok "Installed Inbox Zero from the tap ($(inbox-zero --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone
# package that is relocated to "node" from PATH (the bluesky-pds
# pattern); an absolute path that does not exist here means the
# package was not relocated for standalone hosts. Fail closed
# instead of writing a service that cannot start.
inbox_zero_launcher_node="$(sed -n 's/^INBOX_ZERO_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/inbox-zero/current/bin/inbox-zero)" | head -n 1)"
case "$inbox_zero_launcher_node" in
/*)
  if [[ ! -x "$inbox_zero_launcher_node" ]]; then
    msg_error "Inbox Zero launcher points at nonexistent Node runtime ${inbox_zero_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$inbox_zero_launcher_node" ]]; then
    msg_error "Inbox Zero launcher is missing INBOX_ZERO_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "Inbox Zero launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$inbox_zero_launcher_node" >/dev/null 2>&1; then
    msg_error "Inbox Zero launcher Node runtime '${inbox_zero_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset inbox_zero_launcher_node

msg_info "Seeding Inbox Zero service environment and PostgreSQL database"
if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, a new AUTH_SECRET
  # signs every user out, and a new EMAIL_ENCRYPT_SECRET cannot
  # decrypt credentials already stored in the database. Recover the
  # generated database password from the env file below only to
  # re-assert nothing: PostgreSQL and its role persist across
  # reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${INBOX_ZERO_ENV_FILE} preserved; secrets not regenerated"
else
  inbox_zero_db_password="$(openssl rand -hex 32)"
  inbox_zero_auth_secret="$(openssl rand -hex 32)"
  inbox_zero_encrypt_secret="$(openssl rand -hex 32)"
  inbox_zero_encrypt_salt="$(openssl rand -hex 16)"
  inbox_zero_internal_api_key="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$INBOX_ZERO_CREDS_FILE"
  )
  PG_DB_NAME="inboxzero" PG_DB_USER="inboxzero" PG_DB_PASS="$inbox_zero_db_password" PG_DB_CREDS_FILE="$INBOX_ZERO_CREDS_FILE" setup_postgresql_db
  chmod 600 "$INBOX_ZERO_CREDS_FILE"
  inbox_zero_database_url="postgresql://inboxzero:${inbox_zero_db_password}@127.0.0.1:5432/inboxzero?schema=public"
  (
    umask 077
    {
      printf '# Inbox Zero service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart inbox-zero\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# AUTH_SECRET signs every user out, a new database password breaks the\n'
      printf '# matching PostgreSQL role, and a new EMAIL_ENCRYPT_SECRET cannot\n'
      printf '# decrypt credentials already stored in the database.\n'
      printf 'DATABASE_URL=%s\n' "$inbox_zero_database_url"
      printf 'DIRECT_URL=%s\n' "$inbox_zero_database_url"
      printf 'AUTH_SECRET=%s\n' "$inbox_zero_auth_secret"
      printf 'EMAIL_ENCRYPT_SECRET=%s\n' "$inbox_zero_encrypt_secret"
      printf 'EMAIL_ENCRYPT_SALT=%s\n' "$inbox_zero_encrypt_salt"
      printf 'INTERNAL_API_KEY=%s\n' "$inbox_zero_internal_api_key"
      printf '# Required non-empty for boot, but still placeholders: replace the\n'
      printf '# Google OAuth client and Pub/Sub topic with your own Google Cloud\n'
      printf '# values before connecting Gmail, and add the key for your chosen\n'
      printf '# DEFAULT_LLM_PROVIDER (for example ANTHROPIC_API_KEY, OPENAI_API_KEY,\n'
      printf '# or LLM_API_KEY). Outlook/Microsoft, Redis/Upstash, and CRON_SECRET\n'
      printf '# settings can be appended as KEY=value lines here too.\n'
      printf 'GOOGLE_CLIENT_ID=replace-with-google-oauth-client-id\n'
      printf 'GOOGLE_CLIENT_SECRET=replace-with-google-oauth-client-secret\n'
      printf 'GOOGLE_PUBSUB_TOPIC_NAME=projects/replace-with-google-project/topics/inbox-zero\n'
      printf 'DEFAULT_LLM_PROVIDER=anthropic\n'
      printf 'NEXT_PUBLIC_BASE_URL=%s\n' "$INBOX_ZERO_BASE_URL"
      printf 'HOSTNAME=%s\n' "$INBOX_ZERO_HOST"
      printf 'PORT=%s\n' "$INBOX_ZERO_PORT"
      printf 'NODE_ENV=production\n'
    } >"$INBOX_ZERO_ENV_FILE"
  )
  unset inbox_zero_db_password inbox_zero_auth_secret inbox_zero_encrypt_secret inbox_zero_encrypt_salt inbox_zero_internal_api_key inbox_zero_database_url
  msg_ok "Generated Inbox Zero secrets into ${INBOX_ZERO_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$INBOX_ZERO_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$INBOX_ZERO_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$INBOX_ZERO_CREDS_FILE"
  )
fi
if ! grep -q '^AUTH_SECRET=' "$INBOX_ZERO_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(inbox_zero_env_value DATABASE_URL)"
  ops_auth_secret="$(inbox_zero_env_value AUTH_SECRET)"
  ops_encrypt_secret="$(inbox_zero_env_value EMAIL_ENCRYPT_SECRET)"
  ops_encrypt_salt="$(inbox_zero_env_value EMAIL_ENCRYPT_SALT)"
  ops_internal_api_key="$(inbox_zero_env_value INTERNAL_API_KEY)"
  (
    umask 077
    {
      printf '# Inbox Zero operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$INBOX_ZERO_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'AUTH_SECRET=%s\n' "$ops_auth_secret"
      printf 'EMAIL_ENCRYPT_SECRET=%s\n' "$ops_encrypt_secret"
      printf 'EMAIL_ENCRYPT_SALT=%s\n' "$ops_encrypt_salt"
      printf 'INTERNAL_API_KEY=%s\n' "$ops_internal_api_key"
      printf '# Never rotate AUTH_SECRET casually: a new secret signs all users out.\n'
    } >>"$INBOX_ZERO_CREDS_FILE"
  )
  unset ops_database_url ops_auth_secret ops_encrypt_secret ops_encrypt_salt ops_internal_api_key
  msg_ok "Wrote operator credentials to ${INBOX_ZERO_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$INBOX_ZERO_CREDS_FILE"

msg_info "Running Inbox Zero database migrations (prisma migrate deploy)"
if ! inbox_zero_run_migrate; then
  msg_error "prisma migrate deploy failed; the service was not enabled. Fix the database/env cause and re-run the installer (the migration is idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Inbox Zero database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/inbox-zero.service
[Unit]
Description=Inbox Zero AI email assistant (Next.js standalone server)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${INBOX_ZERO_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/inbox-zero
WorkingDirectory=/opt/inbox-zero
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q inbox-zero
systemctl restart inbox-zero
msg_ok "Created Service"

msg_info "Waiting for Inbox Zero health probe"
if ! inbox_zero_wait_for_health; then
  msg_error "Inbox Zero did not pass the /api/health probe within 180 seconds on $(inbox_zero_env_host):$(inbox_zero_env_port). Check: journalctl -u inbox-zero"
  exit 1
fi
msg_ok "Inbox Zero health probe passed"

case "$(inbox_zero_env_host)" in
127.* | localhost)
  msg_info "Note: Inbox Zero binds loopback ($(inbox_zero_env_host):$(inbox_zero_env_port)) in plain HTTP. For LAN or public use set HOSTNAME/PORT in ${INBOX_ZERO_ENV_FILE}, put a TLS reverse proxy in front (the packaged Next.js server has no TLS listener configured), and restart: systemctl restart inbox-zero. NEXT_PUBLIC_BASE_URL was rewritten into the client bundle on first start; changing it later requires reinstalling the package."
  ;;
*)
  msg_info "Warning: Inbox Zero binds $(inbox_zero_env_host):$(inbox_zero_env_port) in plain HTTP (the packaged Next.js server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$INBOX_ZERO_BASE_URL" == "http://127.0.0.1:${INBOX_ZERO_PORT}" ]]; then
  msg_info "Note: NEXT_PUBLIC_BASE_URL is the loopback default ${INBOX_ZERO_BASE_URL}. The launcher rewrote the build placeholders to it on first start (one-shot); for Gmail/Outlook OAuth callbacks and webhooks set INBOX_ZERO_BASE_URL (var_inbox_zero_base_url) to your public origin before creating the container, or reinstall."
fi
msg_info "Note: GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, and GOOGLE_PUBSUB_TOPIC_NAME are seeded as placeholders so the service boots and serves the local health probe; replace them with your Google Cloud OAuth/PubSub values, set your LLM provider key (for example ANTHROPIC_API_KEY, OPENAI_API_KEY, or LLM_API_KEY), and restart the service (systemctl restart inbox-zero) before connecting Gmail or Outlook. Scheduled jobs, BullMQ worker, and optional Redis/Upstash are not run by the web process; see upstream compose and the tap formula caveats for the CRON_SECRET scheduler endpoints and optional Redis variables."

motd_ssh
customize
cleanup_lxc
