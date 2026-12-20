#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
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

CLAPER_REPO="ClaperCo/Claper"
CLAPER_VERSION="${CLAPER_VERSION:-latest}"
CLAPER_HOST="${CLAPER_HOST:-${var_claper_host:-127.0.0.1}}"
CLAPER_PORT="${CLAPER_PORT:-${var_claper_port:-18041}}"
CLAPER_BASE_URL="${CLAPER_BASE_URL:-${var_claper_base_url:-}}"
CLAPER_ENV_FILE="/opt/claper/claper.env"
CLAPER_CREDS_FILE="/root/claper-credentials.txt"
CLAPER_VAR_DIR="/opt/claper/var/claper"
CLAPER_APP_DIR="/opt/claper/app"
CLAPER_ELIXIR_ROOT="/opt/claper/.elixir-install"
CLAPER_VERSION_FILE="/opt/claper/version"
CLAPER_ELIXIR_SPEC="elixir@1.18.4"
CLAPER_OTP_SPEC="otp@28.0.1"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

claper_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | :: | ::1)
    return 0
    ;;
  *) ;;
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
  '' | *[!0-9]*) return 1 ;;
  *) ;;
  esac
  ((port >= 1 && port <= 65535))
}

claper_version_valid() {
  local version="$1"
  [[ "$version" == "latest" || ("$version" =~ ^[0-9][0-9A-Za-z._-]{0,63}$ && "$version" != *".."*) ]]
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
  msg_error "Invalid CLAPER_HOST value: $CLAPER_HOST (expected an IP literal such as 127.0.0.1, 0.0.0.0, ::1, or ::)"
  exit 1
fi
if ! claper_version_valid "$CLAPER_VERSION"; then
  msg_error "Invalid CLAPER_VERSION value: $CLAPER_VERSION"
  exit 1
fi

if [[ -z "$CLAPER_BASE_URL" ]]; then
  CLAPER_BASE_URL="http://127.0.0.1:${CLAPER_PORT}"
fi
if ! claper_base_url_valid "$CLAPER_BASE_URL"; then
  msg_error "Invalid CLAPER_BASE_URL value: $CLAPER_BASE_URL (expected a bare http(s) origin)"
  exit 1
fi

claper_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLAPER_ENV_FILE" 2>/dev/null | tail -n 1
}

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

claper_run_migrate() {
  local claper_bin="${CLAPER_BIN:-/usr/local/bin/claper}"
  CLAPER_ENV_FILE="$CLAPER_ENV_FILE" "$claper_bin" migrate
}

claper_run_seed() {
  local claper_bin="${CLAPER_BIN:-/usr/local/bin/claper}"
  CLAPER_ENV_FILE="$CLAPER_ENV_FILE" "$claper_bin" seed
}

claper_patch_source() {
  local src_dir="$1"
  if [[ -f "${src_dir}/rel/env.sh.eex" ]]; then
    sed -i -E 's|^export RELEASE_DISTRIBUTION=.*|export RELEASE_DISTRIBUTION=none|' "${src_dir}/rel/env.sh.eex"
  fi
}

claper_write_launcher() {
  local launcher_path="$1" release_bin="$2" var_default="$3" version="$4"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

CLAPER_VERSION="__VERSION__"
CLAPER_RELEASE_BIN="__RELEASE_BIN__"
CLAPER_VAR_DEFAULT="__VAR_DEFAULT__"

case "${1:-start}" in
  -h|--help)
    cat <<'USAGE'
Usage: claper [start|migrate|seed|--help|--version]

Runs Claper (ClaperCo/Claper) from the compiled Elixir release.
USAGE
    exit 0
    ;;
  --version)
    printf 'claper %s (upstream ClaperCo/Claper %s)\n' "$CLAPER_VERSION" "$CLAPER_VERSION"
    exit 0
    ;;
  start|"") MODE="start" ;;
  migrate|seed) MODE="$1" ;;
  *)
    printf 'claper: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

if [[ -n "${CLAPER_ENV_FILE:-}" ]]; then
  if [[ ! -f "$CLAPER_ENV_FILE" ]]; then
    printf 'claper: CLAPER_ENV_FILE is not a regular file: %s\n' "$CLAPER_ENV_FILE" >&2
    exit 1
  fi
  env_mode="$(stat -c '%a' -- "$CLAPER_ENV_FILE")" || exit 1
  if [[ "${env_mode: -2}" != "00" ]]; then
    printf 'claper: CLAPER_ENV_FILE must be mode 600: %s\n' "$CLAPER_ENV_FILE" >&2
    exit 1
  fi
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    [[ "$env_line" == *=* ]] || {
      printf 'claper: invalid line in %s\n' "$CLAPER_ENV_FILE" >&2
      exit 1
    }
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    [[ "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      printf 'claper: invalid variable name in %s: %s\n' "$CLAPER_ENV_FILE" "$env_key" >&2
      exit 1
    }
    export "$env_key=$env_val"
  done <"$CLAPER_ENV_FILE"
fi

missing=0
for var in DATABASE_URL SECRET_KEY_BASE; do
  if [[ -z "${!var:-}" ]]; then
    printf 'claper: %s is not set\n' "$var" >&2
    missing=1
  fi
done
(( missing )) && exit 1

secret_len="$(printf '%s' "${SECRET_KEY_BASE:-}" | LC_ALL=C wc -c)"
secret_len="${secret_len//[[:space:]]/}"
if [[ -z "$secret_len" || "$secret_len" -lt 32 ]]; then
  printf 'claper: SECRET_KEY_BASE must be at least 32 bytes long\n' >&2
  exit 1
fi

export LISTEN_IP="${LISTEN_IP:-127.0.0.1}"
export PORT="${PORT:-18041}"
export BASE_URL="${BASE_URL:-http://127.0.0.1:$PORT}"
export PRESENTATION_STORAGE_DIR="${PRESENTATION_STORAGE_DIR:-$CLAPER_VAR_DEFAULT}"
export PRESENTATION_STORAGE="${PRESENTATION_STORAGE:-local}"
mkdir -p "${PRESENTATION_STORAGE_DIR}/uploads"

if [[ "${RELEASE_DISTRIBUTION:-none}" != "none" ]]; then
  printf 'claper: refusing RELEASE_DISTRIBUTION=%s\n' "$RELEASE_DISTRIBUTION" >&2
  exit 1
fi
export RELEASE_DISTRIBUTION="none"

case "$MODE" in
  start) exec "$CLAPER_RELEASE_BIN" start ;;
  migrate) exec "$CLAPER_RELEASE_BIN" eval 'Claper.Release.migrate' ;;
  seed) exec "$CLAPER_RELEASE_BIN" eval 'Claper.Release.seeds' ;;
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
  ghostscript \
  git \
  imagemagick \
  jq \
  libncurses-dev \
  libreoffice-impress \
  libssl-dev \
  openssl \
  tar \
  unzip
if ! command -v gs >/dev/null 2>&1; then
  msg_error "Ghostscript (gs) is missing after installing ghostscript."
  exit 1
fi
if ! command -v magick >/dev/null 2>&1 && ! command -v convert >/dev/null 2>&1; then
  msg_error "ImageMagick (magick/convert) is missing after installing imagemagick."
  exit 1
fi
if ! command -v libreoffice >/dev/null 2>&1 && ! command -v soffice >/dev/null 2>&1; then
  msg_error "LibreOffice (libreoffice/soffice) is missing after installing libreoffice-impress."
  exit 1
fi
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 22 and Elixir/OTP (${CLAPER_ELIXIR_SPEC}, ${CLAPER_OTP_SPEC})"
NODE_VERSION="22" setup_nodejs
mkdir -p /opt/claper "${CLAPER_ELIXIR_ROOT}/installs/otp" "${CLAPER_ELIXIR_ROOT}/installs/elixir"
elx_tmp="$(mktemp -d)"
claper_otp_version="${CLAPER_OTP_SPEC#otp@}"
claper_elixir_version="${CLAPER_ELIXIR_SPEC#elixir@}"
claper_elixir_otp="${claper_otp_version%%.*}"
case "$claper_elixir_version" in
1.14.*) if ((claper_elixir_otp > 25)); then claper_elixir_otp=25; fi ;;
1.15.* | 1.16.*) if ((claper_elixir_otp > 26)); then claper_elixir_otp=26; fi ;;
1.17.* | 1.18.*) if ((claper_elixir_otp > 27)); then claper_elixir_otp=27; fi ;;
1.19.*) if ((claper_elixir_otp > 28)); then claper_elixir_otp=28; fi ;;
*) if ((claper_elixir_otp > 29)); then claper_elixir_otp=29; fi ;;
esac
claper_otp_dir="${CLAPER_ELIXIR_ROOT}/installs/otp/${claper_otp_version}"
claper_elixir_dir="${CLAPER_ELIXIR_ROOT}/installs/elixir/${claper_elixir_version}-otp-${claper_elixir_otp}"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${elx_tmp}/otp.tar.gz" \
  "https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/OTP-${claper_otp_version}.tar.gz"; then
  rm -rf "$elx_tmp"
  msg_error "Failed to download Erlang/OTP ${claper_otp_version} for Debian."
  exit 1
fi
rm -rf "$claper_otp_dir"
mkdir -p "$claper_otp_dir"
if ! tar -xzf "${elx_tmp}/otp.tar.gz" --strip-components=1 -C "$claper_otp_dir"; then
  rm -rf "$elx_tmp"
  msg_error "Failed to extract Erlang/OTP ${claper_otp_version}."
  exit 1
fi
if ! (cd "$claper_otp_dir" && ./Install -sasl "$claper_otp_dir"); then
  rm -rf "$elx_tmp"
  msg_error "Failed to install Erlang/OTP ${claper_otp_version}."
  exit 1
fi
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${elx_tmp}/elixir.zip" \
  "https://github.com/elixir-lang/elixir/releases/download/v${claper_elixir_version}/elixir-otp-${claper_elixir_otp}.zip"; then
  rm -rf "$elx_tmp"
  msg_error "Failed to download Elixir ${claper_elixir_version}."
  exit 1
fi
rm -rf "$claper_elixir_dir"
mkdir -p "$claper_elixir_dir"
if ! unzip -q "${elx_tmp}/elixir.zip" -d "$claper_elixir_dir"; then
  rm -rf "$elx_tmp"
  msg_error "Failed to extract Elixir ${claper_elixir_version}."
  exit 1
fi
rm -rf "$elx_tmp"
unset claper_otp_version claper_elixir_version claper_elixir_otp claper_otp_dir claper_elixir_dir
otp_bin="$(find "${CLAPER_ELIXIR_ROOT}/installs/otp" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
elx_bin="$(find "${CLAPER_ELIXIR_ROOT}/installs/elixir" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
if [[ -z "$otp_bin" || -z "$elx_bin" ]]; then
  msg_error "Elixir/OTP toolchain installation under ${CLAPER_ELIXIR_ROOT} produced no bin directories."
  exit 1
fi
msg_ok "Installed Node.js $(node -v) and Elixir/OTP"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching and building Claper from GitHub"
if [[ "$CLAPER_VERSION" == "latest" ]]; then
  release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${CLAPER_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  CLAPER_VERSION="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
else
  tarball_url="https://github.com/${CLAPER_REPO}/archive/refs/tags/v${CLAPER_VERSION}.tar.gz"
fi
if [[ -z "$CLAPER_VERSION" || -z "$tarball_url" ]]; then
  msg_error "Failed to resolve Claper release metadata from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
archive="${build_work}/claper.tar.gz"
src_dir="${build_work}/src"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "$archive" "$tarball_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download Claper ${CLAPER_VERSION} archive."
  exit 1
fi
mkdir -p "$src_dir"
tar -xzf "$archive" -C "$src_dir" --strip-components=1
claper_patch_source "$src_dir"

(
  export PATH="${elx_bin}:${otp_bin}:${PATH}"
  export MIX_ENV="prod"
  export PRESENTATION_STORAGE_DIR="$CLAPER_VAR_DIR"
  export HOME="$build_work"
  export MIX_HOME="${build_work}/.mix"
  export HEX_HOME="${build_work}/.hex"
  cd "$src_dir"
  mix local.hex --force || exit 1
  mix local.rebar --force || exit 1
  mix deps.get --only prod || exit 1
  mix compile || exit 1
  mix assets.deploy || exit 1
  mix release --overwrite || exit 1
)
if [[ ! -x "${src_dir}/_build/prod/rel/claper/bin/claper" ]]; then
  rm -rf "$build_work"
  msg_error "mix release did not produce _build/prod/rel/claper/bin/claper."
  exit 1
fi

rm -rf "$CLAPER_APP_DIR"
cp -a "${src_dir}/_build/prod/rel/claper" "$CLAPER_APP_DIR"
rm -rf "$build_work"
chmod -R a+rX "$CLAPER_APP_DIR"
claper_write_launcher /usr/local/bin/claper "${CLAPER_APP_DIR}/bin/claper" "$CLAPER_VAR_DIR" "$CLAPER_VERSION"
printf '%s\n' "$CLAPER_VERSION" >"$CLAPER_VERSION_FILE"
msg_ok "Installed Claper ${CLAPER_VERSION} ($(claper --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Claper service environment and PostgreSQL database"
mkdir -p "$CLAPER_VAR_DIR/uploads"
chmod 700 "$CLAPER_VAR_DIR" "$CLAPER_VAR_DIR/uploads"
if [[ -s "$CLAPER_ENV_FILE" ]]; then
  msg_info "Existing ${CLAPER_ENV_FILE} preserved; secrets not regenerated"
else
  claper_db_password="$(openssl rand -hex 32)"
  claper_secret_key_base="$(openssl rand -base64 48 | tr -d '\n')"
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

if [[ ! -s "$CLAPER_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$CLAPER_CREDS_FILE"
  )
fi
if ! grep -q '^SECRET_KEY_BASE=' "$CLAPER_CREDS_FILE" 2>/dev/null; then
  ops_base_url="$(claper_env_value BASE_URL)"
  ops_database_url="$(claper_env_value DATABASE_URL)"
  ops_secret_key_base="$(claper_env_value SECRET_KEY_BASE)"
  (
    umask 077
    {
      printf '# Claper operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# Seeded default web login: admin@claper.co / claper (change immediately).\n'
      printf 'BASE_URL=%s\n' "$ops_base_url"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$ops_secret_key_base"
    } >>"$CLAPER_CREDS_FILE"
  )
  unset ops_base_url ops_database_url ops_secret_key_base
  msg_ok "Wrote operator credentials to ${CLAPER_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CLAPER_CREDS_FILE"

msg_info "Running Claper database migrations and initial seed"
if ! claper_run_migrate; then
  msg_error "claper migrate failed; check journalctl -u postgresql"
  exit 1
fi
if ! claper_run_seed; then
  msg_error "claper seed failed; check journalctl -u postgresql"
  exit 1
fi
msg_ok "Applied migrations and seeded initial Claper data"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/claper.service
[Unit]
Description=Claper interactive presentation platform (Elixir/Phoenix release)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=CLAPER_ENV_FILE=${CLAPER_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/claper
WorkingDirectory=/opt/claper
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
  msg_error "Claper did not pass the root probe within 180 seconds on $(claper_config_host):$(claper_config_port). Check: journalctl -u claper"
  exit 1
fi
msg_ok "Claper HTTP probe passed"

case "$(claper_config_host)" in
127.* | ::1)
  msg_info "Note: Claper binds loopback ($(claper_config_host):$(claper_config_port)) in plain HTTP. Put a TLS reverse proxy on your public hostname in front, set BASE_URL in ${CLAPER_ENV_FILE} to your public origin, and restart: systemctl restart claper."
  ;;
*)
  msg_info "Warning: Claper binds $(claper_config_host):$(claper_config_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy."
  ;;
esac
msg_info "Note: claper seed created the default admin admin@claper.co with password claper when no users exist -- change it immediately. PostgreSQL 16 (database claper) runs in this container; secrets live only in ${CLAPER_ENV_FILE} and ${CLAPER_CREDS_FILE} (mode 0600)."

motd_ssh
customize
cleanup_lxc
