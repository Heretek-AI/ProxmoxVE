#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getfider/fider

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Fider settings. All values can be preset for unattended installs.
#   FIDER_VERSION       Tap package version (default: 0.42.0, the
#                       version pinned by the homebrew-tap formula;
#                       "latest" resolves from the tap manifest)
#   FIDER_BASE_URL      Public URL users open (default:
#                       var_fider_base_url from the ct script, else
#                       the loopback http://127.0.0.1:<port>). It
#                       must match how users reach the service, for
#                       example https://feedback.example.com behind
#                       a TLS reverse proxy.
#   FIDER_HOST          Listen address written to the service env
#                       (default: 127.0.0.1, the tap formula service
#                       bind. Set 0.0.0.0 or a LAN address only
#                       behind a TLS reverse proxy / trusted
#                       network: the server itself speaks plain HTTP.)
#   FIDER_PORT          Listen port (default: 18026, the tap
#                       registry port; upstream's default is 3000)
#   FIDER_EMAIL_NOREPLY Sender address for notification mail
#                       (default: noreply@example.com)
#   FIDER_SMTP_HOST     SMTP host for outgoing mail (default:
#                       127.0.0.1, a local catcher placeholder)
#   FIDER_SMTP_PORT     SMTP port (default: 587)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package fider-latest rolling release, or
#                       fider-<version> when a version is pinned)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db); storage is external PostgreSQL over the
# pure-Go driver (the formula bundles no database and no libpq
# runtime dependency). Schema migrations are NOT run by the server:
# the explicit fider migrate step below runs once before the service
# is enabled, and again after upgrades in the ct update path
# (re-running it applies pending migrations only). The required
# DATABASE_URL, JWT_SECRET, BASE_URL and EMAIL_* values live in the
# mode-0600 per-service env file; the database password and the JWT
# secret are generated once (openssl rand -hex 32 / 64) and never
# regenerated over an existing env file, and never printed.
FIDER_VERSION="${FIDER_VERSION:-0.42.0}"
FIDER_BASE_URL="${FIDER_BASE_URL:-${var_fider_base_url:-}}"
FIDER_HOST="${FIDER_HOST:-127.0.0.1}"
FIDER_PORT="${FIDER_PORT:-18026}"
FIDER_EMAIL_NOREPLY="${FIDER_EMAIL_NOREPLY:-noreply@example.com}"
FIDER_SMTP_HOST="${FIDER_SMTP_HOST:-127.0.0.1}"
FIDER_SMTP_PORT="${FIDER_SMTP_PORT:-587}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable editable env file outside the versioned tap keg. It holds
# the PostgreSQL password and the JWT secret, so it is mode 0600.
FIDER_ENV_FILE="/opt/fider/fider.env"
FIDER_CREDS_FILE="/root/fider-credentials.txt"
FIDER_DB_CREDS_FILE="/root/fider-db-credentials.txt"

# Bare public domain, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
fider_hostname_valid() {
  local hostname="$1"
  [[ "$hostname" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the env file.
fider_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | ::1 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

# http(s) origin with an optional port, no path, whitespace or other
# decoration; a present port must be in range.
fider_base_url_valid() {
  local url="$1" port=""
  if [[ ! "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
    return 1
  fi
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
    if ((port < 1 || port > 65535)); then
      return 1
    fi
  fi
  return 0
}

fider_email_valid() {
  local email="$1"
  [[ "$email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]
}

case "$FIDER_PORT" in
*[!0-9]* | '')
  msg_error "Invalid FIDER_PORT value: $FIDER_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((FIDER_PORT < 1 || FIDER_PORT > 65535)); then
  msg_error "FIDER_PORT out of range (1-65535): $FIDER_PORT"
  exit 1
fi
case "$FIDER_SMTP_PORT" in
*[!0-9]* | '')
  msg_error "Invalid FIDER_SMTP_PORT value: $FIDER_SMTP_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((FIDER_SMTP_PORT < 1 || FIDER_SMTP_PORT > 65535)); then
  msg_error "FIDER_SMTP_PORT out of range (1-65535): $FIDER_SMTP_PORT"
  exit 1
fi
if ! fider_bind_valid "$FIDER_HOST"; then
  msg_error "Invalid FIDER_HOST value: $FIDER_HOST (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
if [[ -z "$FIDER_BASE_URL" ]]; then
  FIDER_BASE_URL="$(printf 'http://127.0.0.1:%s' "$FIDER_PORT")"
fi
if ! fider_base_url_valid "$FIDER_BASE_URL"; then
  msg_error "Invalid FIDER_BASE_URL value: $FIDER_BASE_URL (expected an http(s) origin such as https://feedback.example.com, no path)"
  exit 1
fi
if ! fider_email_valid "$FIDER_EMAIL_NOREPLY"; then
  msg_error "Invalid FIDER_EMAIL_NOREPLY value: $FIDER_EMAIL_NOREPLY (expected a sender address such as noreply@example.com)"
  exit 1
fi
if ! fider_hostname_valid "$FIDER_SMTP_HOST" && ! fider_bind_valid "$FIDER_SMTP_HOST"; then
  msg_error "Invalid FIDER_SMTP_HOST value: $FIDER_SMTP_HOST (expected a hostname or IP address such as smtp.example.com or 127.0.0.1)"
  exit 1
fi
if [[ "$FIDER_VERSION" != "latest" && (! "$FIDER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$FIDER_VERSION" == *".."*) ]]; then
  msg_error "Invalid FIDER_VERSION value: $FIDER_VERSION"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
fider_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FIDER_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable after install), falling
# back to the validated install-time port.
fider_env_port() {
  local port=""
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    port="$(fider_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$FIDER_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$FIDER_PORT"
  fi
  printf '%s\n' "$port"
}

# HOST from the env file (operator-editable after install), falling
# back to the validated install-time bind.
fider_env_host() {
  local host=""
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    host="$(fider_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$FIDER_HOST"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
fider_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded health probe: Fider answers GET /_health with HTTP 200
# once it is serving (the formula caveat check, also exposed as the
# launcher ping subcommand). Any other result keeps the loop going
# until the deadline.
fider_wait_for_health() {
  local bind port host deadline code probe_url
  bind="$(fider_env_host)"
  port="$(fider_env_port)"
  host="$(fider_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/_health"
    ;;
  *)
    probe_url="${host}:${port}/_health"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run the explicit schema migrations with values read back from the
# env file (fider migrate). The server itself never migrates, so
# this runs once before first start and again after upgrades;
# re-running it is idempotent (pending migrations only). Values are
# passed explicitly and never printed or sourced: the env file is a
# systemd EnvironmentFile, not a shell script.
fider_run_migrate() {
  local database_url="" jwt_value="" base_url="" email_noreply="" smtp_host="" smtp_port="" host="" port=""
  database_url="$(fider_env_value DATABASE_URL)"
  jwt_value="$(fider_env_value JWT_SECRET)"
  base_url="$(fider_env_value BASE_URL)"
  email_noreply="$(fider_env_value EMAIL_NOREPLY)"
  smtp_host="$(fider_env_value EMAIL_SMTP_HOST)"
  smtp_port="$(fider_env_value EMAIL_SMTP_PORT)"
  host="$(fider_env_value HOST)"
  port="$(fider_env_value PORT)"
  if [[ -z "$database_url" || -z "$jwt_value" || -z "$base_url" || -z "$email_noreply" || -z "$smtp_host" || -z "$smtp_port" ]]; then
    msg_error "Fider environment file ${FIDER_ENV_FILE} is missing a required value (DATABASE_URL, JWT_SECRET, BASE_URL, EMAIL_NOREPLY, EMAIL_SMTP_HOST or EMAIL_SMTP_PORT); refusing to run migrations."
    return 1
  fi
  DATABASE_URL="$database_url" JWT_SECRET="$jwt_value" BASE_URL="$base_url" EMAIL_NOREPLY="$email_noreply" EMAIL_SMTP_HOST="$smtp_host" EMAIL_SMTP_PORT="$smtp_port" HOST="${host:-127.0.0.1}" PORT="${port:-18026}" /usr/local/bin/fider migrate
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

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
# releases (fider-latest / fider-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in
# tap-pkg.func never resolves to this package. Point the helper at
# the per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value. Until the fider standalone
# artifact is published this fails closed with nothing activated.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$FIDER_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/fider-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/fider-${FIDER_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Fider from the homebrew-tap standalone release"
if ! tap_pkg_install fider "$FIDER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of fider failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=fider); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/fider/current/bin/fider ]]; then
  msg_error "Tap package activated but /opt/fider/current/bin/fider is missing or not executable."
  exit 1
fi
ln -sf /opt/fider/current/bin/fider /usr/local/bin/fider
msg_ok "Installed Fider from the tap ($(fider --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Fider state directory"
mkdir -p /opt/fider
chmod 700 /opt/fider
msg_ok "Created state directory"

msg_info "Seeding Fider environment and PostgreSQL database"
if [[ -s "$FIDER_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # server and PostgreSQL agree on the database password already
  # stored there (password not regenerated), and a new JWT secret
  # would log every existing user out. setup_postgresql_db would
  # likewise create a second, mismatched credential instead of
  # updating the role.
  msg_info "Existing ${FIDER_ENV_FILE} preserved; secrets not regenerated"
else
  fider_db_password="$(openssl rand -hex 32)"
  fider_jwt_secret="$(openssl rand -hex 64)"
  # Pre-create the credentials file mode 0600 so the helper append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$FIDER_DB_CREDS_FILE"
  )
  PG_DB_NAME="fider" PG_DB_USER="fider" PG_DB_PASS="$fider_db_password" PG_DB_CREDS_FILE="$FIDER_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$FIDER_DB_CREDS_FILE"
  (
    umask 077
    {
      printf 'DATABASE_URL=postgresql://fider:%s@127.0.0.1:5432/fider?sslmode=disable\n' "$fider_db_password"
      printf 'JWT_SECRET=%s\n' "$fider_jwt_secret"
      printf 'BASE_URL=%s\n' "$FIDER_BASE_URL"
      printf 'EMAIL_NOREPLY=%s\n' "$FIDER_EMAIL_NOREPLY"
      printf 'EMAIL_SMTP_HOST=%s\n' "$FIDER_SMTP_HOST"
      printf 'EMAIL_SMTP_PORT=%s\n' "$FIDER_SMTP_PORT"
      printf 'HOST=%s\n' "$FIDER_HOST"
      printf 'PORT=%s\n' "$FIDER_PORT"
      printf 'BLOB_STORAGE=sql\n'
    } >"$FIDER_ENV_FILE"
  )
  unset fider_db_password fider_jwt_secret
  msg_ok "Generated Fider PostgreSQL password and JWT secret into the mode-0600 env file and ${FIDER_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$FIDER_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env
# file and written without ever being printed to the terminal or
# journal. The PostgreSQL password itself also lives in the
# mode-0600 database credentials file written by setup_postgresql_db.
if [[ ! -s "$FIDER_CREDS_FILE" ]]; then
  ops_database_url="$(fider_env_value DATABASE_URL)"
  ops_jwt_secret="$(fider_env_value JWT_SECRET)"
  ops_base_url="$(fider_env_value BASE_URL)"
  (
    umask 077
    {
      printf '# Fider operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$FIDER_ENV_FILE"
      printf '# The PostgreSQL password also lives in %s (mode 0600).\n' "$FIDER_DB_CREDS_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'BASE_URL=%s\n' "$ops_base_url"
      printf '# Reuse exactly these JWT and database values for an existing database.\n'
    } >"$FIDER_CREDS_FILE"
  )
  unset ops_database_url ops_jwt_secret ops_base_url
  msg_ok "Wrote operator credentials to ${FIDER_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$FIDER_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/fider.service
[Unit]
Description=Fider user feedback platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${FIDER_ENV_FILE}
ExecStart=/usr/local/bin/fider
WorkingDirectory=/opt/fider
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

# Migrations are explicit: the server never migrates itself, so run
# fider migrate once before the service is enabled (and again after
# upgrades; see the ct update path). A failure here leaves the
# service disabled rather than crash-looping against an unmigrated
# database.
msg_info "Running Fider database migrations (fider migrate)"
if ! fider_run_migrate; then
  msg_error "fider migrate failed; the service was not enabled. Check PostgreSQL and ${FIDER_ENV_FILE}, then retry the install."
  exit 1
fi
msg_ok "Fider database migrations applied"

systemctl enable -q fider
systemctl restart fider
msg_ok "Created Service"

msg_info "Waiting for Fider health probe"
if ! fider_wait_for_health; then
  msg_error "Fider did not pass the /_health probe within 120 seconds on $(fider_env_host):$(fider_env_port). Check: journalctl -u fider"
  exit 1
fi
msg_ok "Fider health probe passed"

case "$(fider_env_value BASE_URL)" in
http://127.0.0.1:*)
  msg_info "Warning: BASE_URL is the loopback placeholder. Set BASE_URL in ${FIDER_ENV_FILE} to the public URL users open (for example your https address behind a TLS reverse proxy; preset FIDER_BASE_URL or var_fider_base_url before creating the container), then: systemctl restart fider."
  ;;
*)
  # A non-loopback BASE_URL was seeded; nothing to warn about here.
  ;;
esac
case "$(fider_env_host)" in
127.* | ::1 | localhost)
  msg_info "Note: Fider binds loopback ($(fider_env_host):$(fider_env_port)). Front it with a TLS reverse proxy on your public hostname for LAN or public use, keep BASE_URL matching how users reach it, and/or set HOST=/PORT= in ${FIDER_ENV_FILE} and restart the service."
  ;;
*)
  msg_info "Warning: Fider binds $(fider_env_host):$(fider_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network, and keep BASE_URL matching how users reach it."
  ;;
esac
case "$(fider_env_value EMAIL_SMTP_HOST)" in
127.0.0.1 | localhost | ::1)
  msg_info "Note: EMAIL_SMTP_HOST points at a local placeholder, so notification mail will not be delivered. Set EMAIL_NOREPLY, EMAIL_SMTP_HOST and EMAIL_SMTP_PORT in ${FIDER_ENV_FILE} to a real SMTP server (or the Mailgun/SES variables upstream supports), then: systemctl restart fider."
  ;;
*)
  # A non-local SMTP host was seeded; nothing to warn about here.
  ;;
esac
msg_info "Note: never rotate the JWT secret casually: every existing session token is signed with it, so a new secret logs all users out. Back up ${FIDER_ENV_FILE}, ${FIDER_CREDS_FILE} and ${FIDER_DB_CREDS_FILE} together with the PostgreSQL data."

motd_ssh
customize
cleanup_lxc
