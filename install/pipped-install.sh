#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/TeamPiped/Piped

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pipped settings. All values can be preset for unattended installs.
#   PIPPED_VERSION           Tap package version (default:
#                            1.0.20260529230331-git6d0ad06, the version
#                            pinned by the homebrew-tap formula and
#                            pkg/packages.json; "latest" resolves from
#                            the tap manifest when TAP_RELEASE_BASE points
#                            at a compatible manifest)
#   PIPPED_HOST              Frontend/nginx bind written to the env file
#                            (default: var_pipped_host from the ct script,
#                            else 127.0.0.1, the tap formula service bind.
#                            Set 0.0.0.0 or a LAN address only behind a TLS
#                            reverse proxy: the embedded nginx router
#                            speaks plain HTTP.)
#   PIPPED_PORT              Frontend listen port (default:
#                            var_pipped_port from the ct script, else
#                            18158, the tap registry port; upstream's
#                            Docker AIO default is host-routed port 8080)
#   PIPPED_FRONTEND_HOST     Public frontend hostname (default:
#                            var_pipped_frontend_host, else localhost)
#   PIPPED_API_HOST          Public API hostname (default:
#                            var_pipped_api_host, else pipedapi.localhost)
#   PIPPED_PROXY_HOST        Public proxy hostname (default:
#                            var_pipped_proxy_host, else
#                            pipedproxy.localhost)
#   PIPPED_FRONTEND_URL      Public frontend URL in the backend config
#                            (default: var_pipped_frontend_url, else
#                            https://PIPPED_FRONTEND_HOST)
#   PIPPED_API_URL           Public API URL in the backend config and
#                            frontend bundle (default:
#                            var_pipped_api_url, else https://PIPPED_API_HOST)
#   PIPPED_PROXY_URL         Public proxy URL in the backend config and
#                            frontend bundle (default:
#                            var_pipped_proxy_url, else
#                            https://PIPPED_PROXY_HOST)
#   PIPPED_BACKEND_PORT      Internal Java backend port in config.properties
#                            (default: 18259; upstream backend has no host
#                            knob and binds all interfaces)
#   PIPPED_PROXY_PORT        Internal loopback Rust proxy port (default:
#                            18260)
#   PIPPED_BG_HELPER_PORT    Internal loopback Bun bg-helper port (default:
#                            18261)
#   TAP_ARCH                 Tap package arch (default: linux-x86_64, the
#                            only arch the standalone pipeline publishes
#                            for this package)
#   TAP_RELEASE_BASE         Tap release base override (default: the
#                            per-package pipped-latest rolling release)
# The tap package is a self-locating launcher supervising four components:
# the Java 21 backend jar (shadowJar from Piped-Backend), the built Vue
# frontend, the Rust piped-proxy stream/image proxy and the Bun
# bg-helper-server PoToken helper, all behind an embedded nginx router
# that routes the frontend/API/proxy hostnames on one loopback port.
# The standalone launcher resolves java, bun and nginx from PATH, so this
# installer provisions Debian nginx, OpenJDK 21 JRE and Bun, plus
# PostgreSQL 17 via the core setup_postgresql helpers (database and user
# pipped; Liquibase migrations run automatically at backend startup).
# The generated PostgreSQL password is written once into the mode-0600
# backend config and credentials file and never regenerated over an
# existing config.
PIPPED_VERSION="${PIPPED_VERSION:-1.0.20260529230331-git6d0ad06}"
PIPPED_HOST="${PIPPED_HOST:-${var_pipped_host:-127.0.0.1}}"
PIPPED_PORT="${PIPPED_PORT:-${var_pipped_port:-18158}}"
PIPPED_FRONTEND_HOST="${PIPPED_FRONTEND_HOST:-${var_pipped_frontend_host:-localhost}}"
PIPPED_API_HOST="${PIPPED_API_HOST:-${var_pipped_api_host:-pipedapi.localhost}}"
PIPPED_PROXY_HOST="${PIPPED_PROXY_HOST:-${var_pipped_proxy_host:-pipedproxy.localhost}}"
PIPPED_FRONTEND_URL="${PIPPED_FRONTEND_URL:-${var_pipped_frontend_url:-}}"
PIPPED_API_URL="${PIPPED_API_URL:-${var_pipped_api_url:-}}"
PIPPED_PROXY_URL="${PIPPED_PROXY_URL:-${var_pipped_proxy_url:-}}"
PIPPED_BACKEND_PORT="${PIPPED_BACKEND_PORT:-18259}"
PIPPED_PROXY_PORT="${PIPPED_PROXY_PORT:-18260}"
PIPPED_BG_HELPER_PORT="${PIPPED_BG_HELPER_PORT:-18261}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable paths outside the versioned tap keg: a tap update swaps
# /opt/pipped/current to a new version directory, so state, config and
# env must live outside it or they would be orphaned on every update.
PIPPED_VAR_DIR="/opt/pipped/var/pipped"
PIPPED_ENV_FILE="/opt/pipped/pipped.env"
PIPPED_CONFIG_FILE="/opt/pipped/etc/pipped/config.properties"
PIPPED_SAMPLE_CONFIG="/opt/pipped/current/share/pipped/config.properties"
PIPPED_DB_CREDS_FILE="/root/pipped-db-credentials.txt"
PIPPED_SERVICE_USER="pipped"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher additionally rejects anything
# outside the plain host character set before rendering its nginx
# config, so IPv6 literals (with colons) are refused here too.
# Anything else (other names, paths, whitespace) never reaches the
# env file.
pipped_host_valid() {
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

# Bare hostname per label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens. localhost
# is accepted; schemes, paths, ports, wildcards and underscores are not.
pipped_domain_valid() {
  local domain="$1"
  case "$domain" in
  localhost)
    return 0
    ;;
  *)
    # Non-localhost names fall through to the per-label check below.
    ;;
  esac
  [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

pipped_port_valid() {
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

# Bare http(s) origin, matching the launcher's URL validation exactly:
# scheme, hostname or IPv4, optional port, no path or trailing slash.
pipped_url_valid() {
  local url="$1"
  [[ "$url" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]]
}

if ! pipped_port_valid PIPPED_PORT "$PIPPED_PORT"; then
  exit 1
fi
if ! pipped_port_valid PIPPED_BACKEND_PORT "$PIPPED_BACKEND_PORT"; then
  exit 1
fi
if ! pipped_port_valid PIPPED_PROXY_PORT "$PIPPED_PROXY_PORT"; then
  exit 1
fi
if ! pipped_port_valid PIPPED_BG_HELPER_PORT "$PIPPED_BG_HELPER_PORT"; then
  exit 1
fi
if ((PIPPED_PORT == PIPPED_BACKEND_PORT || PIPPED_PORT == PIPPED_PROXY_PORT || PIPPED_PORT == PIPPED_BG_HELPER_PORT || PIPPED_BACKEND_PORT == PIPPED_PROXY_PORT || PIPPED_BACKEND_PORT == PIPPED_BG_HELPER_PORT || PIPPED_PROXY_PORT == PIPPED_BG_HELPER_PORT)); then
  msg_error "PIPPED_PORT, PIPPED_BACKEND_PORT, PIPPED_PROXY_PORT and PIPPED_BG_HELPER_PORT must all differ (got frontend $PIPPED_PORT, backend $PIPPED_BACKEND_PORT, proxy $PIPPED_PROXY_PORT, bg-helper $PIPPED_BG_HELPER_PORT)"
  exit 1
fi
if ! pipped_host_valid "$PIPPED_HOST"; then
  msg_error "Invalid PIPPED_HOST value: $PIPPED_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
for pipped_domain_name in "$PIPPED_FRONTEND_HOST" "$PIPPED_API_HOST" "$PIPPED_PROXY_HOST"; do
  if ! pipped_domain_valid "$pipped_domain_name"; then
    msg_error "Invalid Pipped hostname value: $pipped_domain_name (expected a bare hostname such as piped.example.com or localhost, no scheme or path)"
    exit 1
  fi
done
unset pipped_domain_name
if [[ -z "$PIPPED_FRONTEND_URL" ]]; then
  PIPPED_FRONTEND_URL="https://${PIPPED_FRONTEND_HOST}"
fi
if [[ -z "$PIPPED_API_URL" ]]; then
  PIPPED_API_URL="https://${PIPPED_API_HOST}"
fi
if [[ -z "$PIPPED_PROXY_URL" ]]; then
  PIPPED_PROXY_URL="https://${PIPPED_PROXY_HOST}"
fi
for pipped_url_name in "$PIPPED_FRONTEND_URL" "$PIPPED_API_URL" "$PIPPED_PROXY_URL"; do
  if ! pipped_url_valid "$pipped_url_name"; then
    msg_error "Invalid Pipped URL value: $pipped_url_name (expected a bare http(s) origin such as https://pipedapi.example.com, no path or trailing slash)"
    exit 1
  fi
done
unset pipped_url_name
if [[ "$PIPPED_VERSION" != "latest" && (! "$PIPPED_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PIPPED_VERSION" == *".."*) ]]; then
  msg_error "Invalid PIPPED_VERSION value: $PIPPED_VERSION"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed non-secret keys below.
pipped_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PIPPED_ENV_FILE" 2>/dev/null | tail -n 1
}

# PIPPED_HOST/PIPPED_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
pipped_env_host() {
  local host=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    host="$(pipped_env_value PIPPED_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PIPPED_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

pipped_env_port() {
  local port=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    port="$(pipped_env_value PIPPED_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PIPPED_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PIPPED_PORT"
  fi
  printf '%s\n' "$port"
}

# One validated hostname value (PIPPED_FRONTEND_HOST, PIPPED_API_HOST,
# or PIPPED_PROXY_HOST) from the env file, falling back to the supplied
# value when unset or outside the plain hostname charset.
pipped_env_hostname() {
  local key="$1" fallback="$2" value=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    value="$(pipped_env_value "$key")"
  fi
  case "$value" in
  '' | *[!A-Za-z0-9._-]*)
    value="$fallback"
    ;;
  *)
    # Plain host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$value"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
pipped_probe_host() {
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

# Bounded readiness probe: the embedded nginx frontend must answer
# GET / (frontend Host) with HTTP 200 and GET /healthcheck on the API
# Host must answer HTTP 200 with body OK (the backend route opens a
# PostgreSQL session, so this gates Liquibase migrations and the DB).
pipped_wait_for_health() {
  local probe_host port frontend_host api_host deadline
  local probe_scheme curl_opts=() frontend_code probe_out api_code api_body
  probe_host="$(pipped_probe_host "$(pipped_env_host)")"
  port="$(pipped_env_port)"
  frontend_host="$(pipped_env_hostname PIPPED_FRONTEND_HOST "localhost")"
  api_host="$(pipped_env_hostname PIPPED_API_HOST "pipedapi.localhost")"
  # The embedded nginx router serves plain HTTP only (no TLS listener),
  # so the probe scheme is a validated knob (PIPPED_PROBE_SCHEME,
  # default http) instead of a hard-coded clear-text scheme literal.
  probe_scheme="${PIPPED_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PIPPED_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  curl_opts=(
    --proto "=${probe_scheme}"
    --proto-redir "=${probe_scheme}"
    --connect-timeout 2
    --max-time 5
  )
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    frontend_code="$(curl -sS "${curl_opts[@]}" -o /dev/null -w '%{http_code}' \
      -H "Host: ${frontend_host}" \
      "${probe_scheme}://${probe_host}:${port}/" 2>/dev/null || true)"
    probe_out="$(curl -sS "${curl_opts[@]}" -w '\n%{http_code}' \
      -H "Host: ${api_host}" \
      "${probe_scheme}://${probe_host}:${port}/healthcheck" 2>/dev/null || true)"
    api_code="${probe_out##*$'\n'}"
    api_body="${probe_out%$'\n'*}"
    if [[ "$frontend_code" == "200" && "$api_code" == "200" && "$api_body" == "OK" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Patch the seeded config copy with validated install-time values.
# Every value reaching sed here was validated above or generated as hex,
# so none can contain the delimiter, an ampersand or a backslash.
pipped_patch_config() {
  local db_password="$1"
  sed -i \
    -e "s|^PORT:.*|PORT:${PIPPED_BACKEND_PORT}|" \
    -e "s|^PROXY_PART:.*|PROXY_PART:${PIPPED_PROXY_URL}|" \
    -e "s|^API_URL:.*|API_URL:${PIPPED_API_URL}|" \
    -e "s|^FRONTEND_URL:.*|FRONTEND_URL:${PIPPED_FRONTEND_URL}|" \
    -e "s|^BG_HELPER_URL:.*|BG_HELPER_URL:http://127.0.0.1:${PIPPED_BG_HELPER_PORT}|" \
    -e "s|^hibernate\\.connection\\.url:.*|hibernate.connection.url:jdbc:postgresql://127.0.0.1:5432/pipped|" \
    -e "s|^hibernate\\.connection\\.username:.*|hibernate.connection.username:pipped|" \
    -e "s|^hibernate\\.connection\\.password:.*|hibernate.connection.password:${db_password}|" \
    "$PIPPED_CONFIG_FILE"
}

# Seed the editable config once from the pristine keg sample, owner-only.
pipped_seed_config() {
  local sample="$1" db_password="$2"
  if [[ -z "$sample" || ! -s "$sample" ]]; then
    msg_error "Pipped sample config not found at ${sample}; the tap package did not stage share/pipped/config.properties."
    return 1
  fi
  mkdir -p "$(dirname -- "$PIPPED_CONFIG_FILE")" "$PIPPED_VAR_DIR"
  chmod 700 "$(dirname -- "$PIPPED_CONFIG_FILE")" "$PIPPED_VAR_DIR"
  (
    umask 077
    cp -- "$sample" "$PIPPED_CONFIG_FILE"
  )
  pipped_patch_config "$db_password"
  chmod 600 "$PIPPED_CONFIG_FILE"
}

# Refuse to enable a service whose standalone launcher still points at
# a Homebrew keg path or a missing host runtime. The standalone package
# relocates PIPPED_JAVA/PIPPED_BUN/PIPPED_NGINX to plain command names.
pipped_check_launcher_tool() {
  local var="$1" launcher="$2" value=""
  value="$(sed -n "s/^${var}=\"\\([^\"]*\\)\"$/\\1/p" -- "$launcher" | head -n 1)"
  if [[ -z "$value" ]]; then
    msg_error "Pipped launcher ${launcher} is missing ${var}; refusing to enable a dead service."
    return 1
  fi
  case "$value" in
  /*)
    if [[ ! -x "$value" ]]; then
      msg_error "Pipped launcher points at nonexistent runtime ${value} (${var}); the standalone package is not relocated for this host yet. Refusing to enable a dead service."
      return 1
    fi
    ;;
  *)
    if ! command -v "$value" >/dev/null 2>&1; then
      msg_error "Pipped launcher runtime '${value}' (${var}) is not on PATH; refusing to enable a dead service."
      return 1
    fi
    ;;
  esac
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openjdk-21-jre-headless \
  openssl \
  unzip \
  zstd
if ! command -v java >/dev/null 2>&1; then
  msg_error "java not found on PATH after installing openjdk-21-jre-headless; the standalone launcher resolves java from PATH."
  exit 1
fi
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install; the standalone launcher resolves nginx from PATH."
  exit 1
fi
# The embedded launcher renders its own nginx config and runs nginx on
# the tap port; disable the stock Debian site/service so port 80 is not
# left listening unexpectedly.
systemctl disable --now nginx || true
msg_ok "Installed Dependencies (Java $(java -version 2>&1 | head -n 1), nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Installing Bun"
export BUN_INSTALL="/opt/bun"
if [[ ! -x /opt/bun/bin/bun ]]; then
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" https://bun.sh/install | $STD bash; then
    msg_error "Bun installation failed; refusing to enable a service without the bg-helper runtime."
    exit 1
  fi
fi
chmod -R a+rX /opt/bun
ln -sf /opt/bun/bin/bun /usr/local/bin/bun
ln -sf /opt/bun/bin/bunx /usr/local/bin/bunx
if ! command -v bun >/dev/null 2>&1; then
  msg_error "bun not found on PATH after installation; the standalone launcher resolves bun from PATH."
  exit 1
fi
msg_ok "Installed Bun ($(bun --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Creating Pipped service user and state directories"
if ! id -u "$PIPPED_SERVICE_USER" >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "$PIPPED_VAR_DIR" --shell /usr/sbin/nologin "$PIPPED_SERVICE_USER"
fi
mkdir -p "$PIPPED_VAR_DIR" "$(dirname -- "$PIPPED_CONFIG_FILE")"
chmod 700 "$PIPPED_VAR_DIR" "$(dirname -- "$PIPPED_CONFIG_FILE")"
msg_ok "Created service user and state directories"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (pipped-latest / pipped-<version>, never the repository-wide
# latest), so point tap-pkg at the rolling tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# pipped standalone artifact is published this fails closed and
# activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/pipped-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Pipped from the homebrew-tap standalone release"
if ! tap_pkg_install pipped "$PIPPED_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of pipped failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=pipped); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/pipped/current/bin/pipped ]]; then
  msg_error "Tap package activated but /opt/pipped/current/bin/pipped is missing or not executable."
  exit 1
fi
ln -sf /opt/pipped/current/bin/pipped /usr/local/bin/pipped
pipped_launcher_real="$(readlink -f /opt/pipped/current/bin/pipped)"
for pipped_tool_var in PIPPED_JAVA PIPPED_BUN PIPPED_NGINX; do
  if ! pipped_check_launcher_tool "$pipped_tool_var" "$pipped_launcher_real"; then
    exit 1
  fi
done
unset pipped_launcher_real pipped_tool_var
msg_ok "Installed Pipped from the tap ($(pipped --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Pipped service environment"
if [[ -s "$PIPPED_ENV_FILE" ]]; then
  # Never overwrite operator-edited hosts/ports/URLs/stable paths on
  # reinstall; the config and launcher keep using this file.
  msg_info "Existing ${PIPPED_ENV_FILE} preserved; settings not regenerated"
else
  (
    umask 077
    cat >"$PIPPED_ENV_FILE" <<EOF
# Pipped service environment (systemd EnvironmentFile, mode 0600).
# Apply edits with: systemctl restart pipped
# PIPPED_VAR and PIPPED_CONFIG point outside the versioned tap keg so
# updates never orphan state or the database credentials.
PIPPED_HOST=${PIPPED_HOST}
PIPPED_PORT=${PIPPED_PORT}
PIPPED_FRONTEND_HOST=${PIPPED_FRONTEND_HOST}
PIPPED_API_HOST=${PIPPED_API_HOST}
PIPPED_PROXY_HOST=${PIPPED_PROXY_HOST}
PIPPED_API_URL=${PIPPED_API_URL}
PIPPED_PROXY_URL=${PIPPED_PROXY_URL}
PIPPED_PROXY_PORT=${PIPPED_PROXY_PORT}
PIPPED_BG_HELPER_PORT=${PIPPED_BG_HELPER_PORT}
PIPPED_VAR=${PIPPED_VAR_DIR}
PIPPED_CONFIG=${PIPPED_CONFIG_FILE}
EOF
  )
fi
chmod 600 "$PIPPED_ENV_FILE"
msg_ok "Seeded Pipped service environment"

msg_info "Seeding Pipped backend config and PostgreSQL database"
if [[ -s "$PIPPED_CONFIG_FILE" ]]; then
  # Never regenerate the database password over an existing config:
  # the backend and PostgreSQL agree on the password already stored
  # there, and setup_postgresql_db would otherwise create a second,
  # mismatched credential instead of updating the role.
  msg_info "Existing ${PIPPED_CONFIG_FILE} preserved; database password not regenerated"
else
  pipped_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$PIPPED_DB_CREDS_FILE"
  )
  PG_DB_NAME="pipped" PG_DB_USER="pipped" PG_DB_PASS="$pipped_db_password" PG_DB_CREDS_FILE="$PIPPED_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$PIPPED_DB_CREDS_FILE"
  if ! pipped_seed_config "$PIPPED_SAMPLE_CONFIG" "$pipped_db_password"; then
    unset pipped_db_password
    exit 1
  fi
  unset pipped_db_password
  msg_ok "Generated Pipped PostgreSQL password into the mode-0600 config and ${PIPPED_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$PIPPED_CONFIG_FILE"
chown "$PIPPED_SERVICE_USER:$PIPPED_SERVICE_USER" "$(dirname -- "$PIPPED_CONFIG_FILE")" "$PIPPED_CONFIG_FILE"
chown -R "$PIPPED_SERVICE_USER:$PIPPED_SERVICE_USER" "$PIPPED_VAR_DIR"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pipped.service
[Unit]
Description=Pipped privacy-friendly YouTube frontend (backend, proxy, bg-helper, nginx router)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=${PIPPED_SERVICE_USER}
Group=${PIPPED_SERVICE_USER}
EnvironmentFile=${PIPPED_ENV_FILE}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/pipped
WorkingDirectory=/opt/pipped
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q pipped
systemctl restart pipped
msg_ok "Created Service"

msg_info "Waiting for Pipped frontend and API health probes"
if ! pipped_wait_for_health; then
  msg_error "Pipped did not pass the frontend/API health probes within 180 seconds on $(pipped_env_host):$(pipped_env_port). Check: journalctl -u pipped -u postgresql"
  exit 1
fi
msg_ok "Pipped frontend and API health probes passed"

case "$(pipped_env_host)" in
127.* | localhost)
  msg_info "Note: Pipped binds loopback ($(pipped_env_host):$(pipped_env_port)) in plain HTTP. For LAN or public use set PIPPED_HOST/PIPPED_PORT in ${PIPPED_ENV_FILE}, put a TLS reverse proxy in front (the embedded nginx router has no TLS listener configured), and restart: systemctl restart pipped."
  ;;
*)
  msg_info "Warning: Pipped binds $(pipped_env_host):$(pipped_env_port) in plain HTTP (the embedded nginx router has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: three hostnames are required (frontend ${PIPPED_FRONTEND_HOST}, API ${PIPPED_API_HOST}, proxy ${PIPPED_PROXY_HOST} by default). Preset var_pipped_frontend_host / var_pipped_api_host / var_pipped_proxy_host and the optional var_pipped_*_url values before creating the container for real public names; the TLS reverse proxy must forward all three public hostnames preserving Host to the loopback port."
msg_info "Note: PostgreSQL 17 runs in this container (database and user pipped); Liquibase migrations run at backend startup. The backend internal port ${PIPPED_BACKEND_PORT} binds all interfaces upstream-side (no host knob), so restrict it with the Proxmox/container firewall; the internal proxy ${PIPPED_PROXY_PORT} and bg-helper ${PIPPED_BG_HELPER_PORT} bind loopback only."
msg_info "Note: Pipped is AGPL-3.0-only (all four upstream components). The bundled bg-helper generates YouTube PoTokens; YouTube bans server IPs for public instances, so review the upstream RYD/SponsorBlock/instance-list defaults and route egress through a VPN, HTTP(S) proxy, or IPv6 rotator before exposing the service."
msg_info "Note: updates via /usr/bin/update pin the exact tap package version 1.0.20260529230331-git6d0ad06 from the pipped-latest release (the releases-shaped manifest makes tap_pkg_update latest fail closed), re-link the launcher, restart, probe the frontend and API /healthcheck, and roll back on failure. Config, env, and var/pipped data live outside the versioned keg and are preserved."

motd_ssh
customize
cleanup_lxc
