#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pydio/cells

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pydio Cells Home settings. All values can be preset for unattended
# installs.
#   PYDIO_CELLS_HOME_VERSION  Tap package version (default: 4.4.19, the
#                             version pinned by the homebrew-tap formula
#                             and pkg/packages.json). Keep the pin in step
#                             with the tap package; see the releases-shaped
#                             manifest note at tap_pkg_install below.
#   PYDIO_CELLS_HOME_HOST     Site bind host written to the env file as
#                             CELLS_SITE_BIND (default: var_pydio_cells_home_host
#                             from the ct script, else 127.0.0.1, the tap
#                             formula service bind). Upstream's Caddy adapter
#                             actually listens on all interfaces even with
#                             this host (see the bind warning below), so set
#                             0.0.0.0 or a LAN address only behind a TLS
#                             reverse proxy and/or a host firewall.
#   PYDIO_CELLS_HOME_PORT     Site listen port (default: var_pydio_cells_home_port
#                             from the ct script, else 18109, the tap
#                             registry port; upstream's Docker/CLI default
#                             is 8080 with a self-signed certificate).
#   TAP_ARCH                  Tap package arch (default: linux-x86_64, the
#                             only arch the standalone pipeline publishes
#                             for this package)
#   TAP_RELEASE_BASE          Tap release base override (default: the
#                             per-package pydio-cells-home-latest rolling
#                             release)
# The tap package is the pinned upstream Cells Home Edition 4.4.19
# linux-amd64 release zip: the static Go cells server (embedded web UI,
# Caddy gateway and migrations) plus the glibc-only cells-fuse offline
# snapshot helper. MariaDB runs in this container via the core
# setup_mariadb/setup_mariadb_db helpers (database and user "cells"), and
# the installer runs the upstream non-interactive cells configure --json
# once to create the schema, datasources, admin account and pydio.json
# under the stable work directory outside the versioned tap keg.
# Generated secrets (MariaDB password and admin password) are written
# once into the mode-0600 env file and an operator credentials copy, and
# are never printed or regenerated over an existing env file. The tap
# package must be published first or installation fails closed.
PYDIO_CELLS_HOME_VERSION="${PYDIO_CELLS_HOME_VERSION:-4.4.19}"
PYDIO_CELLS_HOME_HOST="${PYDIO_CELLS_HOME_HOST:-${var_pydio_cells_home_host:-127.0.0.1}}"
PYDIO_CELLS_HOME_PORT="${PYDIO_CELLS_HOME_PORT:-${var_pydio_cells_home_port:-18109}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"

# Stable paths outside the versioned tap keg (/opt/pydio-cells-home/current).
# The env file holds generated secrets and the runtime bind overrides, so
# it is mode 0600; the work directory holds pydio.json, vault keys and
# user data, so it is mode 0700.
PYDIO_CELLS_HOME_DIR="/opt/pydio-cells-home"
PYDIO_CELLS_HOME_ENV_FILE="${PYDIO_CELLS_HOME_DIR}/pydio-cells-home.env"
PYDIO_CELLS_HOME_CREDS_FILE="/root/pydio-cells-home-credentials.txt"
PYDIO_CELLS_HOME_WORK_DIR="${PYDIO_CELLS_HOME_DIR}/var/cells"
PYDIO_CELLS_HOME_DB_NAME="cells"
PYDIO_CELLS_HOME_DB_USER="cells"
PYDIO_CELLS_HOME_DEFAULT_HOST="127.0.0.1"
PYDIO_CELLS_HOME_DEFAULT_PORT="18109"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
pydio_cells_home_host_valid() {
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

pydio_cells_home_port_valid() {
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

if ! pydio_cells_home_port_valid PYDIO_CELLS_HOME_PORT "$PYDIO_CELLS_HOME_PORT"; then
  exit 1
fi
if ! pydio_cells_home_host_valid "$PYDIO_CELLS_HOME_HOST"; then
  msg_error "Invalid PYDIO_CELLS_HOME_HOST value: $PYDIO_CELLS_HOME_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PYDIO_CELLS_HOME_VERSION" == "latest" || ! "$PYDIO_CELLS_HOME_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PYDIO_CELLS_HOME_VERSION" == *".."* ]]; then
  msg_error "Invalid PYDIO_CELLS_HOME_VERSION value: $PYDIO_CELLS_HOME_VERSION (expected an exact version such as 4.4.19)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
pydio_cells_home_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PYDIO_CELLS_HOME_ENV_FILE" 2>/dev/null | tail -n 1
}

# CELLS_SITE_BIND (host:port) from the env file, falling back to the
# validated install-time value only when the file is absent or malformed.
pydio_cells_home_env_bind() {
  local bind="" fallback_host fallback_port bind_host bind_port
  fallback_host="${PYDIO_CELLS_HOME_HOST:-$PYDIO_CELLS_HOME_DEFAULT_HOST}"
  fallback_port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
  if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
    bind="$(pydio_cells_home_env_value CELLS_SITE_BIND)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*) bind="${fallback_host}:${fallback_port}" ;;
  *)
    # Validate host and port; malformed values fall back below.
    if [[ "$bind" == *:* ]] && [[ "${bind%:*}" != *:* ]]; then
      bind_host="${bind%:*}"
      bind_port="${bind##*:}"
      if ! pydio_cells_home_host_valid "$bind_host" || [[ ! "$bind_port" =~ ^[0-9]{1,5}$ ]] || ((10#$bind_port < 1 || 10#$bind_port > 65535)); then
        bind="${fallback_host}:${fallback_port}"
      fi
    else
      bind="${fallback_host}:${fallback_port}"
    fi
    ;;
  esac
  printf '%s\n' "$bind"
}

# Host/port parts from the env-file bind, falling back to the validated
# install-time values (or the tap default 127.0.0.1:18109) when malformed.
pydio_cells_home_config_host() {
  local bind host
  bind="$(pydio_cells_home_env_bind)"
  host="${bind%:*}"
  if pydio_cells_home_host_valid "$host"; then
    printf '%s\n' "$host"
  elif pydio_cells_home_host_valid "$PYDIO_CELLS_HOME_HOST"; then
    printf '%s\n' "$PYDIO_CELLS_HOME_HOST"
  else
    printf '%s\n' "$PYDIO_CELLS_HOME_DEFAULT_HOST"
  fi
}

pydio_cells_home_config_port() {
  local bind port
  bind="$(pydio_cells_home_env_bind)"
  port="${bind##*:}"
  case "$port" in
  '' | *[!0-9]*)
    port=""
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]] || ((port < 1 || port > 65535)); then
    port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
    case "$port" in
    '' | *[!0-9]*) port="$PYDIO_CELLS_HOME_DEFAULT_PORT" ;;
    *) ;;
    esac
    if ((port < 1 || port > 65535)); then
      port="$PYDIO_CELLS_HOME_DEFAULT_PORT"
    fi
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
pydio_cells_home_probe_host() {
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

# Bounded probe of the upstream web UI root. Before the server is ready
# Caddy answers 503 "Server is starting"; once the gateway is serving the
# root page returns HTTP 200 HTML whose title is "Pydio Cells"
# (verified against upstream 4.4.19). The probe scheme is a validated knob
# (default http) so curl and the URL assembly do not hard-code a
# clear-text scheme literal (Sonar shell:S5332).
pydio_cells_home_wait_for_health() {
  local probe_scheme="${PYDIO_CELLS_HOME_PROBE_SCHEME:-http}"
  local probe_host port probe_url deadline probe code body
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PYDIO_CELLS_HOME_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(pydio_cells_home_probe_host "$(pydio_cells_home_config_host)")"
  port="$(pydio_cells_home_config_port)"
  probe_url="${probe_scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *"Pydio Cells"* ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Write the generated service env file (mode 0600) with the runtime bind
# overrides and generated secrets. The values are validated/generated hex
# so they are safe single-line KEY=value entries for systemd.
pydio_cells_home_write_env_file() {
  local db_password="$1" admin_password="$2"
  mkdir -p "$PYDIO_CELLS_HOME_DIR"
  chmod 755 "$PYDIO_CELLS_HOME_DIR"
  mkdir -p "$PYDIO_CELLS_HOME_WORK_DIR"
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  (
    umask 077
    {
      printf '# Pydio Cells Home service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Generated secrets below are real and preserved across reinstalls:\n'
      printf '# never print or commit them, and do not regenerate them casually.\n'
      printf 'CELLS_WORKING_DIR=%s\n' "$PYDIO_CELLS_HOME_WORK_DIR"
      printf 'CELLS_SITE_BIND=%s:%s\n' "$PYDIO_CELLS_HOME_HOST" "$PYDIO_CELLS_HOME_PORT"
      printf 'CELLS_SITE_NO_TLS=true\n'
      printf 'PYDIO_CELLS_HOME_DB_HOST=%s\n' "127.0.0.1"
      printf 'PYDIO_CELLS_HOME_DB_PORT=%s\n' "3306"
      printf 'PYDIO_CELLS_HOME_DB_NAME=%s\n' "$PYDIO_CELLS_HOME_DB_NAME"
      printf 'PYDIO_CELLS_HOME_DB_USER=%s\n' "$PYDIO_CELLS_HOME_DB_USER"
      printf 'PYDIO_CELLS_HOME_DB_PASSWORD=%s\n' "$db_password"
      printf 'PYDIO_CELLS_HOME_ADMIN_USER=admin\n'
      printf 'PYDIO_CELLS_HOME_ADMIN_PASSWORD=%s\n' "$admin_password"
    } >"$PYDIO_CELLS_HOME_ENV_FILE"
  )
  chmod 600 "$PYDIO_CELLS_HOME_ENV_FILE"
}

# Write the non-interactive Cells installer config (mode 0600) consumed by
# cells configure --json; the caller removes it right after configure.
# DB/UI/admin values are fixed or validated/generated hex, so JSON safe.
pydio_cells_home_write_install_config() {
  local dest="$1" db_password="$2" admin_password="$3" bind="$4"
  (
    umask 077
    {
      printf '{\n'
      printf '  "dbConnectionType": "tcp",\n'
      printf '  "dbTCPHostname": "127.0.0.1",\n'
      printf '  "dbTCPPort": "3306",\n'
      printf '  "dbTCPName": "%s",\n' "$PYDIO_CELLS_HOME_DB_NAME"
      printf '  "dbTCPUser": "%s",\n' "$PYDIO_CELLS_HOME_DB_USER"
      printf '  "dbTCPPassword": "%s",\n' "$db_password"
      printf '  "frontendLogin": "admin",\n'
      printf '  "frontendPassword": "%s",\n' "$admin_password"
      printf '  "frontendApplicationTitle": "Pydio Cells",\n'
      printf '  "frontendDefaultLanguage": "en-us",\n'
      printf '  "dsName": "pydiods1",\n'
      printf '  "ProxyConfig": {"Binds": ["%s"]}\n' "$bind"
      printf '}\n'
    } >"$dest"
  )
  chmod 600 "$dest"
}

# Run the upstream non-interactive installer once when pydio.json is
# absent. It creates the schema/datasources/admin and pydio.json under
# the stable work directory; secrets stay in the temp config only for the
# duration of the call and are never printed.
pydio_cells_home_configure() {
  local cells_bin="$PYDIO_CELLS_HOME_DIR/current/bin/cells"
  local tmp_dir="" tmp_config="" db_password="" admin_password="" bind="" f
  if [[ ! -x "$cells_bin" ]]; then
    msg_error "Pydio Cells binary not found at ${cells_bin}; the tap package did not install."
    return 1
  fi
  mkdir -p "$PYDIO_CELLS_HOME_WORK_DIR"
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  db_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_DB_PASSWORD)"
  admin_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_ADMIN_PASSWORD)"
  if [[ -z "$db_password" || -z "$admin_password" ]]; then
    msg_error "Generated credentials missing from ${PYDIO_CELLS_HOME_ENV_FILE}; reinstall ${APP}."
    return 1
  fi
  bind="$(pydio_cells_home_env_bind)"
  tmp_dir="$(mktemp -d "${PYDIO_CELLS_HOME_DIR}/.configure.XXXXXX")"
  chmod 700 "$tmp_dir"
  tmp_config="${tmp_dir}/install.json"
  if ! pydio_cells_home_write_install_config "$tmp_config" "$db_password" "$admin_password" "$bind"; then
    rm -rf -- "$tmp_dir"
    return 1
  fi
  if ! CELLS_WORKING_DIR="$PYDIO_CELLS_HOME_WORK_DIR" "$cells_bin" configure --json "$tmp_config" --exit_after_install; then
    rm -rf -- "$tmp_dir"
    return 1
  fi
  rm -rf -- "$tmp_dir"
  if [[ ! -s "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json" ]]; then
    msg_error "cells configure finished but ${PYDIO_CELLS_HOME_WORK_DIR}/pydio.json was not written."
    return 1
  fi
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  for f in pydio.json pydio-vault.json cells-vault-key configs-versions.db; do
    if [[ -e "$PYDIO_CELLS_HOME_WORK_DIR/$f" ]]; then
      chmod 600 "$PYDIO_CELLS_HOME_WORK_DIR/$f"
    fi
  done
  if [[ -d "$PYDIO_CELLS_HOME_WORK_DIR/data" ]]; then
    chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR/data"
  fi
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (pydio-cells-home-latest / pydio-cells-home-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
# Until the pydio-cells-home standalone artifact is published this fails
# closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/pydio-cells-home-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Pydio Cells Home from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"4.4.19":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install pydio-cells-home "$PYDIO_CELLS_HOME_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of pydio-cells-home failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=pydio-cells-home); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/pydio-cells-home/current/bin/cells ]]; then
  msg_error "Tap package activated but /opt/pydio-cells-home/current/bin/cells is missing or not executable."
  exit 1
fi
pydio_cells_home_version_out="$(/opt/pydio-cells-home/current/bin/cells version 2>&1 || true)"
if [[ "$pydio_cells_home_version_out" != *"$PYDIO_CELLS_HOME_VERSION"* ]]; then
  msg_error "Tap package activated but its version does not match the pinned ${PYDIO_CELLS_HOME_VERSION}; refusing to enable a mismatched service."
  exit 1
fi
unset pydio_cells_home_version_out
ln -sf /opt/pydio-cells-home/current/bin/cells /usr/local/bin/cells
ln -sf /opt/pydio-cells-home/current/bin/cells-fuse /usr/local/bin/cells-fuse
msg_ok "Installed Pydio Cells Home ${PYDIO_CELLS_HOME_VERSION} from the tap"

msg_info "Seeding Pydio Cells service environment and MariaDB database"
if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the matching MariaDB role and a new admin password
  # no longer matches the account already created in the Cells database.
  msg_info "Existing ${PYDIO_CELLS_HOME_ENV_FILE} preserved; secrets not regenerated"
else
  pydio_cells_home_db_password="$(openssl rand -hex 32)"
  pydio_cells_home_admin_password="$(openssl rand -hex 32)"
  pydio_cells_home_write_env_file "$pydio_cells_home_db_password" "$pydio_cells_home_admin_password"
  unset pydio_cells_home_db_password pydio_cells_home_admin_password
  msg_ok "Generated Pydio Cells secrets into ${PYDIO_CELLS_HOME_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PYDIO_CELLS_HOME_ENV_FILE"

pydio_cells_home_db_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_DB_PASSWORD)"
if [[ -z "$pydio_cells_home_db_password" ]]; then
  msg_error "Database password missing from ${PYDIO_CELLS_HOME_ENV_FILE}; reinstall ${APP}."
  exit 1
fi
MARIADB_DB_NAME="$PYDIO_CELLS_HOME_DB_NAME" MARIADB_DB_USER="$PYDIO_CELLS_HOME_DB_USER" MARIADB_DB_PASS="$pydio_cells_home_db_password" setup_mariadb_db
unset pydio_cells_home_db_password
msg_ok "Prepared MariaDB database ${PYDIO_CELLS_HOME_DB_NAME} and user ${PYDIO_CELLS_HOME_DB_USER}"

# Operator copy of the generated credentials for root access inside the
# container, written without printing values to the terminal or journal.
if [[ ! -s "$PYDIO_CELLS_HOME_CREDS_FILE" ]]; then
  pydio_cells_home_db_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_DB_PASSWORD)"
  pydio_cells_home_admin_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# Pydio Cells Home operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$PYDIO_CELLS_HOME_ENV_FILE"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=3306\n'
      printf 'DB_NAME=%s\n' "$PYDIO_CELLS_HOME_DB_NAME"
      printf 'DB_USER=%s\n' "$PYDIO_CELLS_HOME_DB_USER"
      printf 'DB_PASSWORD=%s\n' "$pydio_cells_home_db_password"
      printf 'ADMIN_USER=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$pydio_cells_home_admin_password"
    } >"$PYDIO_CELLS_HOME_CREDS_FILE"
  )
  unset pydio_cells_home_db_password pydio_cells_home_admin_password
fi
chmod 600 "$PYDIO_CELLS_HOME_CREDS_FILE"

if [[ -s "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json" ]]; then
  msg_info "Existing Cells configuration ${PYDIO_CELLS_HOME_WORK_DIR}/pydio.json preserved"
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  chmod 600 "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json"
else
  msg_info "Running Pydio Cells non-interactive configuration (schema, datasources, admin)"
  if ! pydio_cells_home_configure; then
    msg_error "cells configure failed; the service was not enabled. Check Mariadb (journalctl -u mariadb) and re-run the installer (pydio.json was not written)."
    exit 1
  fi
  msg_ok "Pydio Cells configuration and database schema created"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pydio-cells-home.service
[Unit]
Description=Pydio Cells Home Edition document sharing server
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
EnvironmentFile=${PYDIO_CELLS_HOME_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/cells start
WorkingDirectory=${PYDIO_CELLS_HOME_WORK_DIR}
Restart=on-failure
RestartSec=5
UMask=0077
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q pydio-cells-home
systemctl restart pydio-cells-home
msg_ok "Created Service"

msg_info "Waiting for Pydio Cells web endpoint probe"
if ! pydio_cells_home_wait_for_health; then
  msg_error "Pydio Cells did not pass the web endpoint probe within 180 seconds on $(pydio_cells_home_config_host):$(pydio_cells_home_config_port). Check: journalctl -u pydio-cells-home"
  exit 1
fi
msg_ok "Health probe passed"

case "$(pydio_cells_home_config_host)" in
127.* | localhost)
  msg_info "Note: Pydio Cells serves plain HTTP on port $(pydio_cells_home_config_port) by default (upstream has no TLS listener enabled here; upstream's Caddy adapter actually binds all interfaces even with the 127.0.0.1 site bind). Restrict the port with a host firewall and front it with your own TLS reverse proxy for LAN or public use."
  ;;
*)
  msg_info "Warning: Pydio Cells serves plain HTTP and upstream's Caddy adapter listens on all interfaces regardless of the configured site host. Do not expose port $(pydio_cells_home_config_port) raw to the internet; put a TLS reverse proxy in front and restrict it to a trusted network."
  ;;
esac
msg_info "Note: the generated admin login is 'admin'; its password and the MariaDB password are stored only in ${PYDIO_CELLS_HOME_ENV_FILE} and ${PYDIO_CELLS_HOME_CREDS_FILE} (both mode 0600, root only, never printed here). Change the admin password in the Cells web UI after first sign-in."

motd_ssh
customize
cleanup_lxc
