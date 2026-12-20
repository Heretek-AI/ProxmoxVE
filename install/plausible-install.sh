#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/plausible/analytics

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

PLAUSIBLE_REPO="plausible/analytics"
PLAUSIBLE_VERSION="${PLAUSIBLE_VERSION:-latest}"
PLAUSIBLE_HOST="${PLAUSIBLE_HOST:-${var_plausible_host:-127.0.0.1}}"
PLAUSIBLE_PORT="${PLAUSIBLE_PORT:-${var_plausible_port:-18131}}"
PLAUSIBLE_BASE_URL="${PLAUSIBLE_BASE_URL:-${var_plausible_base_url:-}}"
PLAUSIBLE_CLICKHOUSE_PORT="8123"
PLAUSIBLE_ENV_FILE="/opt/plausible/plausible.env"
PLAUSIBLE_VAR_DIR="/opt/plausible/var/plausible"
PLAUSIBLE_APP_DIR="/opt/plausible/app"
PLAUSIBLE_ELIXIR_DIR="/opt/plausible/elixir"
PLAUSIBLE_VERSION_FILE="/opt/plausible/version"
PLAUSIBLE_CREDS_FILE="/root/plausible-credentials.txt"
PLAUSIBLE_ELIXIR_VERSION="1.19.4"
PLAUSIBLE_ELIXIR_URL="https://github.com/elixir-lang/elixir/releases/download/v${PLAUSIBLE_ELIXIR_VERSION}/elixir-otp-27.zip"
PLAUSIBLE_ELIXIR_SHA256="0ff2a75771d9b81d2b5d563df5c97bd27a58eeeb9b338323c1623b211ab4f2c2"

plausible_host_valid() {
  local host="$1" o1 o2 o3 o4 oct
  [[ "$host" == "localhost" ]] && return 0
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$oct > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

plausible_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: ${port}"
    return 1
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): ${port}"
    return 1
  fi
  return 0
}

if ! plausible_port_valid PLAUSIBLE_PORT "$PLAUSIBLE_PORT"; then
  exit 1
fi
if ! plausible_host_valid "$PLAUSIBLE_HOST"; then
  msg_error "Invalid PLAUSIBLE_HOST value: $PLAUSIBLE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PLAUSIBLE_VERSION" != "latest" && (! "$PLAUSIBLE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PLAUSIBLE_VERSION" == *".."*) ]]; then
  msg_error "Invalid PLAUSIBLE_VERSION value: $PLAUSIBLE_VERSION"
  exit 1
fi
if [[ -z "$PLAUSIBLE_BASE_URL" ]]; then
  PLAUSIBLE_BASE_URL="http://127.0.0.1:${PLAUSIBLE_PORT}"
fi
if [[ ! "$PLAUSIBLE_BASE_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid PLAUSIBLE_BASE_URL value: $PLAUSIBLE_BASE_URL (expected bare http(s) origin)"
  exit 1
fi

plausible_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PLAUSIBLE_ENV_FILE" 2>/dev/null | tail -n 1
}

plausible_env_host() {
  local host=""
  if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
    host="$(plausible_env_value LISTEN_IP)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PLAUSIBLE_HOST" ;;
  *)
    if [[ ! "$host" =~ ^(0\.0\.0\.0|localhost|([0-9]{1,3}\.){3}[0-9]{1,3})$ ]]; then
      host="$PLAUSIBLE_HOST"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

plausible_env_port() {
  local port=""
  if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
    port="$(plausible_env_value HTTP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PLAUSIBLE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PLAUSIBLE_PORT"
  fi
  printf '%s\n' "$port"
}

plausible_probe_host() {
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

plausible_clickhouse_password() {
  local url rest creds pass
  url="$(plausible_env_value CLICKHOUSE_DATABASE_URL)"
  [[ -n "$url" ]] || return 0
  rest="${url#*://}"
  if [[ "$rest" != *@* ]]; then
    return 0
  fi
  creds="${rest%%@*}"
  if [[ "$creds" != *:* ]]; then
    return 0
  fi
  pass="${creds#*:}"
  printf '%s\n' "$pass"
}

plausible_configure_clickhouse() {
  local ch_pass="$1"
  if [[ ! "$ch_pass" =~ ^[A-Za-z0-9]+$ ]]; then
    return 1
  fi
  if clickhouse-client --query "SELECT 1" >/dev/null 2>&1; then
    clickhouse-client --query "CREATE DATABASE IF NOT EXISTS plausible_events_db" >/dev/null || return 1
    clickhouse-client --query "ALTER USER default IDENTIFIED WITH sha256_password BY '${ch_pass}'" >/dev/null || return 1
  else
    CLICKHOUSE_PASSWORD="$ch_pass" clickhouse-client --user default --query "CREATE DATABASE IF NOT EXISTS plausible_events_db" >/dev/null || return 1
  fi
}

plausible_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"ok":true'* ]]
}

plausible_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(plausible_probe_host "$(plausible_env_host)")"
  port="$(plausible_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/system/health/live"
    ;;
  *)
    probe_url="${probe_host}:${port}/api/system/health/live"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if plausible_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

plausible_run_migrate() {
  if [[ ! -x /usr/local/bin/plausible ]]; then
    msg_error "Plausible launcher not found at /usr/local/bin/plausible."
    return 1
  fi
  PLAUSIBLE_ENV_FILE="$PLAUSIBLE_ENV_FILE" /usr/local/bin/plausible migrate
}

plausible_write_launcher() {
  local launcher_path="$1" release_bin="$2" var_default="$3" version="$4"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

PLAUSIBLE_VERSION="__VERSION__"
PLAUSIBLE_RELEASE_BIN="__RELEASE_BIN__"
PLAUSIBLE_VAR_DEFAULT="__VAR_DEFAULT__"

case "${1:-start}" in
  -h|--help)
    cat <<'USAGE'
Usage: plausible [start|createdb|migrate|--help|--version]

Runs Plausible Community Edition (plausible/analytics) from the compiled
Elixir release.
USAGE
    exit 0
    ;;
  --version)
    printf 'plausible %s (upstream plausible/analytics %s)\n' \
      "$PLAUSIBLE_VERSION" "$PLAUSIBLE_VERSION"
    exit 0
    ;;
  start|"") MODE="start" ;;
  createdb|migrate) MODE="$1" ;;
  *)
    printf 'plausible: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

if [[ -n "${PLAUSIBLE_ENV_FILE:-}" ]]; then
  if [[ ! -f "$PLAUSIBLE_ENV_FILE" ]]; then
    printf 'plausible: PLAUSIBLE_ENV_FILE is not a regular file: %s\n' "$PLAUSIBLE_ENV_FILE" >&2
    exit 1
  fi
  env_mode="$(stat -c '%a' -- "$PLAUSIBLE_ENV_FILE")" || exit 1
  if [[ "${env_mode: -2}" != "00" ]]; then
    printf 'plausible: PLAUSIBLE_ENV_FILE must be mode 600: %s\n' "$PLAUSIBLE_ENV_FILE" >&2
    exit 1
  fi
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    [[ "$env_line" == *=* ]] || {
      printf 'plausible: invalid line in %s\n' "$PLAUSIBLE_ENV_FILE" >&2
      exit 1
    }
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    [[ "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      printf 'plausible: invalid variable name in %s: %s\n' "$PLAUSIBLE_ENV_FILE" "$env_key" >&2
      exit 1
    }
    export "$env_key=$env_val"
  done <"$PLAUSIBLE_ENV_FILE"
fi

missing=0
for var in DATABASE_URL CLICKHOUSE_DATABASE_URL SECRET_KEY_BASE; do
  if [[ -z "${!var:-}" ]]; then
    printf 'plausible: %s is not set\n' "$var" >&2
    missing=1
  fi
done
(( missing )) && exit 1

secret_len="$(printf '%s' "${SECRET_KEY_BASE:-}" | LC_ALL=C wc -c)"
secret_len="${secret_len//[[:space:]]/}"
if [[ -z "$secret_len" || "$secret_len" -lt 32 ]]; then
  printf 'plausible: SECRET_KEY_BASE must be at least 32 bytes long\n' >&2
  exit 1
fi

export LISTEN_IP="${LISTEN_IP:-127.0.0.1}"
if [[ -z "${HTTP_PORT:-}" ]]; then
  HTTP_PORT="${PORT:-18131}"
fi
export HTTP_PORT
if [[ ! "$HTTP_PORT" =~ ^[0-9]+$ ]]; then
  printf 'plausible: invalid HTTP_PORT: %s\n' "$HTTP_PORT" >&2
  exit 1
fi
export BASE_URL="${BASE_URL:-http://127.0.0.1:$HTTP_PORT}"
export DATA_DIR="${DATA_DIR:-$PLAUSIBLE_VAR_DEFAULT}"
export TMPDIR="${TMPDIR:-$PLAUSIBLE_VAR_DEFAULT/tmp}"
export APP_VERSION="${APP_VERSION:-$PLAUSIBLE_VERSION}"
mkdir -p "$DATA_DIR" "$TMPDIR"

if [[ "${RELEASE_DISTRIBUTION:-none}" != "none" ]]; then
  printf 'plausible: refusing RELEASE_DISTRIBUTION=%s\n' "$RELEASE_DISTRIBUTION" >&2
  exit 1
fi
export RELEASE_DISTRIBUTION="none"

case "$MODE" in
  start) exec "$PLAUSIBLE_RELEASE_BIN" start ;;
  createdb) exec "$PLAUSIBLE_RELEASE_BIN" eval 'Plausible.Release.createdb' ;;
  migrate) exec "$PLAUSIBLE_RELEASE_BIN" eval 'Plausible.Release.interweave_migrate' ;;
  *) ;;
esac
EOS
  sed -i \
    -e "s|__VERSION__|${version}|g" \
    -e "s|__RELEASE_BIN__|${release_bin}|g" \
    -e "s|__VAR_DEFAULT__|${var_default}|g" \
    "$launcher_path"
  chmod 755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  erlang \
  erlang-dev \
  git \
  gnupg \
  jq \
  libncurses6 \
  libstdc++6 \
  openssl \
  tar \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24 and Elixir ${PLAUSIBLE_ELIXIR_VERSION} (OTP 27)"
NODE_VERSION="24" setup_nodejs
elx_tmp="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${elx_tmp}/elixir.zip" "$PLAUSIBLE_ELIXIR_URL"
if ! printf '%s  %s\n' "$PLAUSIBLE_ELIXIR_SHA256" "${elx_tmp}/elixir.zip" | sha256sum -c - >/dev/null; then
  rm -rf "$elx_tmp"
  msg_error "Elixir ${PLAUSIBLE_ELIXIR_VERSION} archive checksum mismatch."
  exit 1
fi
rm -rf "$PLAUSIBLE_ELIXIR_DIR"
mkdir -p "$PLAUSIBLE_ELIXIR_DIR"
unzip -q "${elx_tmp}/elixir.zip" -d "$PLAUSIBLE_ELIXIR_DIR"
rm -rf "$elx_tmp"
msg_ok "Installed Node.js $(node -v) and Elixir ${PLAUSIBLE_ELIXIR_VERSION}"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing ClickHouse"
install -d -m 0755 /usr/share/keyrings
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  "https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key" \
  | gpg --dearmor --yes -o /usr/share/keyrings/clickhouse-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/clickhouse-keyring.gpg] https://packages.clickhouse.com/deb stable main" \
  >/etc/apt/sources.list.d/clickhouse.list
$STD apt update
$STD apt install -y clickhouse-server clickhouse-client
systemctl enable -q --now clickhouse-server
msg_ok "Installed ClickHouse"

msg_info "Fetching and building Plausible Community Edition from GitHub"
if [[ "$PLAUSIBLE_VERSION" == "latest" ]]; then
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${PLAUSIBLE_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  PLAUSIBLE_VERSION="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
else
  tarball_url="https://github.com/${PLAUSIBLE_REPO}/archive/refs/tags/v${PLAUSIBLE_VERSION}.tar.gz"
fi
if [[ -z "$PLAUSIBLE_VERSION" || -z "$tarball_url" ]]; then
  msg_error "Failed to resolve Plausible release metadata from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
archive="${build_work}/plausible.tar.gz"
src_dir="${build_work}/src"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download Plausible ${PLAUSIBLE_VERSION} archive."
  exit 1
fi
mkdir -p "$src_dir"
tar -xzf "$archive" -C "$src_dir" --strip-components=1

(
  export PATH="${PLAUSIBLE_ELIXIR_DIR}/bin:${PATH}"
  export MIX_ENV="ce"
  export HOME="$build_work"
  export MIX_HOME="${build_work}/.mix"
  export HEX_HOME="${build_work}/.hex"
  cd "$src_dir"
  mix local.hex --force
  mix local.rebar --force
  mix deps.get --only ce
  mix deps.compile
  npm install --ignore-scripts --prefix assets --no-audit --no-fund
  npm install --ignore-scripts --prefix tracker --no-audit --no-fund
  npm run deploy --prefix tracker
  mix compile
  mix assets.deploy
  mix phx.digest priv/static
  mix download_country_database
  [[ -s priv/geodb/dbip-country.mmdb.gz ]]
  mix release --overwrite
)
if [[ ! -x "${src_dir}/_build/ce/rel/plausible/bin/plausible" ]]; then
  rm -rf "$build_work"
  msg_error "mix release did not produce _build/ce/rel/plausible/bin/plausible."
  exit 1
fi

rm -rf "$PLAUSIBLE_APP_DIR"
cp -a "${src_dir}/_build/ce/rel/plausible" "$PLAUSIBLE_APP_DIR"
rm -rf "$build_work"
chmod -R a+rX "$PLAUSIBLE_APP_DIR"
plausible_write_launcher /usr/local/bin/plausible "${PLAUSIBLE_APP_DIR}/bin/plausible" "$PLAUSIBLE_VAR_DIR" "$PLAUSIBLE_VERSION"
printf '%s\n' "$PLAUSIBLE_VERSION" >"$PLAUSIBLE_VERSION_FILE"
msg_ok "Installed Plausible ${PLAUSIBLE_VERSION} ($(plausible --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Plausible state directory"
mkdir -p "$PLAUSIBLE_VAR_DIR/tmp"
chmod 700 "$PLAUSIBLE_VAR_DIR" "$PLAUSIBLE_VAR_DIR/tmp"
msg_ok "Created state directory"

msg_info "Seeding Plausible service environment and databases"
if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
  msg_info "Existing ${PLAUSIBLE_ENV_FILE} preserved; secrets not regenerated"
else
  plausible_pg_password="$(openssl rand -hex 32)"
  plausible_clickhouse_secret="$(openssl rand -hex 32)"
  plausible_secret_key_base="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$PLAUSIBLE_CREDS_FILE"
  )
  PG_DB_NAME="plausible_db" PG_DB_USER="plausible" PG_DB_PASS="$plausible_pg_password" PG_DB_CREDS_FILE="$PLAUSIBLE_CREDS_FILE" setup_postgresql_db
  chmod 600 "$PLAUSIBLE_CREDS_FILE"
  (
    umask 077
    {
      printf '# Plausible Community Edition service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart plausible\n'
      printf 'BASE_URL=%s\n' "$PLAUSIBLE_BASE_URL"
      printf 'SECRET_KEY_BASE=%s\n' "$plausible_secret_key_base"
      printf 'DATABASE_URL=postgres://plausible:%s@127.0.0.1:5432/plausible_db\n' "$plausible_pg_password"
      printf 'CLICKHOUSE_DATABASE_URL=http://default:%s@127.0.0.1:%s/plausible_events_db\n' "$plausible_clickhouse_secret" "$PLAUSIBLE_CLICKHOUSE_PORT"
      printf 'LISTEN_IP=%s\n' "$PLAUSIBLE_HOST"
      printf 'HTTP_PORT=%s\n' "$PLAUSIBLE_PORT"
      printf 'ENVIRONMENT=prod\n'
      printf 'SELFHOST=true\n'
      printf 'DISABLE_REGISTRATION=invite_only\n'
      printf 'DATA_DIR=%s\n' "$PLAUSIBLE_VAR_DIR"
      printf 'PERSISTENT_CACHE_DIR=%s\n' "$PLAUSIBLE_VAR_DIR"
      printf 'TMPDIR=%s/tmp\n' "$PLAUSIBLE_VAR_DIR"
    } >"$PLAUSIBLE_ENV_FILE"
  )
  unset plausible_pg_password plausible_clickhouse_secret plausible_secret_key_base
  msg_ok "Generated Plausible secrets into ${PLAUSIBLE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PLAUSIBLE_ENV_FILE"

if [[ ! -s "$PLAUSIBLE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$PLAUSIBLE_CREDS_FILE"
  )
fi
if ! grep -q '^SECRET_KEY_BASE=' "$PLAUSIBLE_CREDS_FILE" 2>/dev/null; then
  ops_base_url="$(plausible_env_value BASE_URL)"
  ops_secret_key_base="$(plausible_env_value SECRET_KEY_BASE)"
  ops_database_url="$(plausible_env_value DATABASE_URL)"
  ops_clickhouse_database_url="$(plausible_env_value CLICKHOUSE_DATABASE_URL)"
  (
    umask 077
    {
      printf '# Plausible operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$PLAUSIBLE_ENV_FILE"
      printf 'BASE_URL=%s\n' "$ops_base_url"
      printf 'SECRET_KEY_BASE=%s\n' "$ops_secret_key_base"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'CLICKHOUSE_DATABASE_URL=%s\n' "$ops_clickhouse_database_url"
    } >>"$PLAUSIBLE_CREDS_FILE"
  )
  unset ops_base_url ops_secret_key_base ops_database_url ops_clickhouse_database_url
  msg_ok "Wrote operator credentials to ${PLAUSIBLE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PLAUSIBLE_CREDS_FILE"

msg_info "Configuring ClickHouse access"
plausible_clickhouse_secret="$(plausible_clickhouse_password)"
if [[ -z "$plausible_clickhouse_secret" ]]; then
  msg_error "CLICKHOUSE_DATABASE_URL in ${PLAUSIBLE_ENV_FILE} does not carry a default-user password."
  exit 1
fi
if ! plausible_configure_clickhouse "$plausible_clickhouse_secret"; then
  msg_error "Failed to configure ClickHouse (database plausible_events_db / default-user password)."
  unset plausible_clickhouse_secret
  exit 1
fi
unset plausible_clickhouse_secret
msg_ok "ClickHouse access configured"

msg_info "Running Plausible database migrations (plausible migrate)"
if ! plausible_run_migrate; then
  msg_error "plausible migrate failed; check journalctl -u postgresql -u clickhouse-server"
  exit 1
fi
msg_ok "Plausible database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/plausible.service
[Unit]
Description=Plausible Community Edition privacy-friendly web analytics
After=network-online.target postgresql.service clickhouse-server.service
Wants=network-online.target postgresql.service clickhouse-server.service

[Service]
Type=simple
EnvironmentFile=${PLAUSIBLE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/plausible
WorkingDirectory=/opt/plausible
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q plausible
systemctl restart plausible
msg_ok "Created Service"

msg_info "Waiting for Plausible health probe"
if ! plausible_wait_for_health; then
  msg_error "Plausible did not pass the /api/system/health/live probe within 180 seconds on $(plausible_env_host):$(plausible_env_port). Check: journalctl -u plausible"
  exit 1
fi
msg_ok "Plausible health probe passed"

case "$(plausible_env_host)" in
127.* | localhost)
  msg_info "Note: Plausible binds loopback ($(plausible_env_host):$(plausible_env_port)) in plain HTTP. For LAN or public use set LISTEN_IP/HTTP_PORT in ${PLAUSIBLE_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart plausible. Set BASE_URL to the matching public origin."
  ;;
*)
  msg_info "Warning: Plausible binds $(plausible_env_host):$(plausible_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$PLAUSIBLE_BASE_URL" == "http://127.0.0.1:${PLAUSIBLE_PORT}" ]]; then
  msg_info "Note: BASE_URL is the loopback default ${PLAUSIBLE_BASE_URL}. Set BASE_URL in ${PLAUSIBLE_ENV_FILE} to your public origin before using real sites and restart."
fi
msg_info "Note: PostgreSQL 16 (plausible_db, user plausible) and ClickHouse (plausible_events_db) run in this container; secrets live only in ${PLAUSIBLE_ENV_FILE} and ${PLAUSIBLE_CREDS_FILE} (mode 0600)."
msg_info "Note: open BASE_URL and create the first account; DISABLE_REGISTRATION defaults to invite_only afterwards. Licensed AGPL-3.0-or-later."

motd_ssh
customize
cleanup_lxc
