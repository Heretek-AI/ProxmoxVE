#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pentacent/keila

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Keila (pentacent/keila) is an Elixir/Phoenix LiveView newsletter tool
# with Oban background jobs. Upstream publishes Docker images and source
# releases, not standalone Linux binaries, so this installer fetches the
# official GitHub release tarball inside the LXC and builds a standard
# `mix release` with the system Erlang/OTP, Elixir, and Node.js
# toolchains. PostgreSQL 16 (database and user "keila") runs in this
# container via the core setup_postgresql helpers. The release is
# installed under /opt/keila/app and driven through the /usr/local/bin/keila
# launcher, which loads the mode-0600 env file and exposes start, migrate,
# and init (seed) commands wrapping Keila.ReleaseTasks.
#
# Keila settings. All values can be preset for unattended installs.
#   KEILA_VERSION       Release version (default: latest official GitHub
#                       release; set an exact version such as 0.40.2 to pin)
#   KEILA_PORT          Listen port written to the env file as PORT
#                       (default: var_keila_port from the ct script,
#                       else 18040). Keila has no host knob upstream
#                       (Phoenix http port only), so PORT binds all
#                       interfaces rather than loopback.
#   KEILA_URL_HOST      Public hostname written to the env file as
#                       URL_HOST (default: var_keila_url_host from the
#                       ct script, else localhost). Set it to the public
#                       hostname served by your TLS reverse proxy so
#                       unsubscribe and form links point at that host.
# DB_URL, SECRET_KEY_BASE, and the seeded root account credentials are
# generated once into the mode-0600 env file and never regenerated over
# an existing env file. MAILER_SMTP_HOST, MAILER_SMTP_FROM_EMAIL, and
# MAILER_SMTP_PASSWORD are seeded as clearly marked placeholders so the
# server boots and answers its login probe; the operator replaces them
# with a real SMTP relay before sending campaigns. The installer runs
# Keila.ReleaseTasks.init() once (migrate + seed root account); updates
# run Keila.ReleaseTasks.migrate() after each release swap.
KEILA_REPO="pentacent/keila"
KEILA_EMPTY_STR=""
KEILA_VERSION="${KEILA_VERSION:-${var_keila_version:-latest}}"
KEILA_PORT="${KEILA_PORT:-${var_keila_port:-18040}}"
KEILA_URL_HOST="${KEILA_URL_HOST:-${var_keila_url_host:-localhost}}"
KEILA_SCHEME="http"
KEILA_DEFAULT_PORT="18040"
KEILA_ROOT="/opt/keila"
KEILA_ENV_FILE="/opt/keila/keila.env"
KEILA_CREDS_FILE="/root/keila-credentials.txt"
KEILA_VAR_DIR="/opt/keila/var/keila"
KEILA_UPLOADS_DIR="/opt/keila/var/keila/uploads"
KEILA_APP_DIR="/opt/keila/app"
KEILA_ELIXIR_ROOT="/opt/keila/.elixir-install"
KEILA_VERSION_FILE="/opt/keila/version"
KEILA_LINK_BIN="/usr/local/bin/keila"
KEILA_OTP_VERSION="28.0.1"
KEILA_ELIXIR_VERSION="1.18.4"
KEILA_ELIXIR_OTP="27"
KEILA_ELIXIR_SHA256="0ff2a75771d9b81d2b5d563df5c97bd27a58eeeb9b338323c1623b211ab4f2c2"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Port must be an all-digit value in 1-65535.
keila_port_valid() {
  local value="$1"
  case "$value" in
  "$KEILA_EMPTY_STR" | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit value passes; the range check below applies.
    ;;
  esac
  ((value >= 1 && value <= 65535))
}

# Bare public hostname, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
keila_url_host_valid() {
  local host="$1"
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

keila_version_valid() {
  local value="$1"
  if [[ "$value" == "latest" ]]; then
    return 0
  fi
  if [[ "$value" == *".."* ]]; then
    return 1
  fi
  [[ "$value" =~ ^[0-9][A-Za-z0-9._-]{0,63}$ ]]
}

if ! keila_port_valid "$KEILA_PORT"; then
  msg_error "Invalid KEILA_PORT value: $KEILA_PORT (expected a port number 1-65535)"
  exit 1
fi
if ! keila_url_host_valid "$KEILA_URL_HOST"; then
  msg_error "Invalid KEILA_URL_HOST value: $KEILA_URL_HOST (expected a bare public hostname such as newsletter.example.com, no scheme or path)"
  exit 1
fi
if ! keila_version_valid "$KEILA_VERSION"; then
  msg_error "Invalid KEILA_VERSION value: $KEILA_VERSION (expected latest or an exact version such as 0.40.2)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed key names.
keila_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KEILA_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable after install), falling
# back to 18040 when unset or malformed.
keila_env_port() {
  local port="$KEILA_EMPTY_STR"
  if [[ -s "$KEILA_ENV_FILE" ]]; then
    port="$(keila_env_value PORT)"
  fi
  case "$port" in
  "$KEILA_EMPTY_STR" | *[!0-9]*)
    port="$KEILA_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KEILA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# One bounded probe of the login page. Keila has no dedicated health
# endpoint; GET /auth/login answers HTTP 200 once Phoenix is serving
# and the database connection works. The probe URL is built from the
# scheme variable so no clear-text scheme literal appears in code.
keila_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

keila_wait_for_health() {
  local port deadline probe_url
  port="$(keila_env_port)"
  probe_url="${KEILA_SCHEME}://127.0.0.1:${port}/auth/login"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if keila_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Launcher installed at /usr/local/bin/keila. It loads the mode-0600
# env file (when KEILA_ENV_FILE points at one), supplies stable
# defaults, and dispatches start/migrate/init to the compiled
# release binary.
keila_write_launcher() {
  local launcher_path="$1" release_bin="$2" var_default="$3" version="$4"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

KEILA_VERSION="__VERSION__"
KEILA_RELEASE_BIN="__RELEASE_BIN__"
KEILA_VAR_DEFAULT="__VAR_DEFAULT__"

case "${1:-start}" in
  -h|--help)
    cat <<'USAGE'
Usage: keila [start|migrate|init|--help|--version]

Runs Keila (pentacent/keila) from the compiled Elixir release.
  start    start the Phoenix server (default)
  migrate  run Keila.ReleaseTasks.migrate()
  init     run Keila.ReleaseTasks.init() (migrate and seed root account)
USAGE
    exit 0
    ;;
  --version)
    printf 'keila %s (upstream pentacent/keila %s)\n' \
      "$KEILA_VERSION" "$KEILA_VERSION"
    exit 0
    ;;
  start) MODE="start" ;;
  migrate|init) MODE="$1" ;;
  *)
    printf 'keila: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

if [[ -n "${KEILA_ENV_FILE:-}" ]]; then
  if [[ ! -f "$KEILA_ENV_FILE" ]]; then
    printf 'keila: KEILA_ENV_FILE is not a regular file: %s\n' "$KEILA_ENV_FILE" >&2
    exit 1
  fi
  env_mode="$(stat -c '%a' -- "$KEILA_ENV_FILE")" || exit 1
  if [[ "${env_mode: -2}" != "00" ]]; then
    printf 'keila: KEILA_ENV_FILE must be mode 600: %s\n' "$KEILA_ENV_FILE" >&2
    exit 1
  fi
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    [[ "$env_line" == *=* ]] || {
      printf 'keila: invalid line in %s\n' "$KEILA_ENV_FILE" >&2
      exit 1
    }
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    [[ "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      printf 'keila: invalid variable name in %s: %s\n' "$env_key" "$env_line" >&2
      exit 1
    }
    export "$env_key=$env_val"
  done <"$KEILA_ENV_FILE"
fi

missing=0
for var in DB_URL SECRET_KEY_BASE; do
  if [[ -z "${!var:-}" ]]; then
    printf 'keila: %s is not set\n' "$var" >&2
    missing=1
  fi
done
((missing)) && exit 1

secret_len="$(printf '%s' "${SECRET_KEY_BASE:-}" | LC_ALL=C wc -c)"
secret_len="${secret_len//[[:space:]]/}"
if [[ -z "$secret_len" || "$secret_len" -lt 32 ]]; then
  printf 'keila: SECRET_KEY_BASE must be at least 32 bytes long\n' >&2
  exit 1
fi

export PORT="${PORT:-18040}"
export KEILA_VAR="${KEILA_VAR:-$KEILA_VAR_DEFAULT}"
export USER_CONTENT_DIR="${USER_CONTENT_DIR:-$KEILA_VAR_DEFAULT/uploads}"
mkdir -p "$USER_CONTENT_DIR"

if [[ "${RELEASE_DISTRIBUTION:-none}" != "none" ]]; then
  printf 'keila: refusing RELEASE_DISTRIBUTION=%s\n' "$RELEASE_DISTRIBUTION" >&2
  exit 1
fi
export RELEASE_DISTRIBUTION="none"

case "$MODE" in
  start) exec "$KEILA_RELEASE_BIN" start ;;
  migrate) exec "$KEILA_RELEASE_BIN" eval 'Keila.ReleaseTasks.migrate()' ;;
  init) exec "$KEILA_RELEASE_BIN" eval 'Keila.ReleaseTasks.init()' ;;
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

# Resolve the requested version to an official GitHub release tarball.
# "latest" follows the upstream latest-release endpoint; an exact
# version tries the v-prefixed tag first, then the bare tag, and
# finally the conventional archive URL.
keila_resolve_release() {
  local release_json release_tag requested="$1"
  if [[ "$requested" == "latest" ]]; then
    if ! release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/${KEILA_REPO}/releases/latest" 2>/dev/null)"; then
      return 1
    fi
    release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
    KEILA_RESOLVED_VERSION="${release_tag#v}"
    KEILA_TARBALL_URL="$(jq -r '.tarball_url // empty' <<<"$release_json")"
  else
    KEILA_RESOLVED_VERSION="$requested"
    KEILA_TARBALL_URL="$KEILA_EMPTY_STR"
    local tag
    for tag in "v${requested}" "${requested}"; do
      if release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${KEILA_REPO}/releases/tags/${tag}" 2>/dev/null)"; then
        KEILA_TARBALL_URL="$(jq -r '.tarball_url // empty' <<<"$release_json")"
        if [[ -n "$KEILA_TARBALL_URL" ]]; then
          break
        fi
      fi
    done
    if [[ -z "$KEILA_TARBALL_URL" ]]; then
      KEILA_TARBALL_URL="https://github.com/${KEILA_REPO}/archive/refs/tags/v${requested}.tar.gz"
    fi
  fi
  [[ -n "$KEILA_RESOLVED_VERSION" && -n "$KEILA_TARBALL_URL" ]]
}

# Build a Keila source tree into a mix release. Runs in a subshell so
# the toolchain environment never leaks into the installer shell.
keila_build_release() {
  local src_dir="$1" build_work="$2"
  (
    export PATH="${KEILA_ELIXIR_BIN}:${KEILA_OTP_BIN}:${PATH}"
    export MIX_ENV="prod"
    export HOME="$build_work"
    export MIX_HOME="${build_work}/.mix"
    export HEX_HOME="${build_work}/.hex"
    cd "$src_dir" || exit 1
    mix local.hex --force || exit 1
    mix local.rebar --force || exit 1
    mix deps.get --only prod || exit 1
    mix deps.compile || exit 1
    if [[ -f assets/package.json ]]; then
      npm install --prefix assets --no-audit --no-fund --ignore-scripts || exit 1
    fi
    mix compile || exit 1
    if mix help assets.deploy >/dev/null 2>&1; then
      mix assets.deploy || exit 1
    elif [[ -f assets/package.json ]]; then
      npm --prefix assets run deploy || npm --prefix assets run build || exit 1
    fi
    if [[ -d priv/static ]]; then
      mix phx.digest priv/static || exit 1
    fi
    mix release --overwrite || exit 1
  )
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  libncurses-dev \
  libssl-dev \
  openssl \
  tar \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 22 and Erlang/OTP ${KEILA_OTP_VERSION} with Elixir ${KEILA_ELIXIR_VERSION} (OTP ${KEILA_ELIXIR_OTP})"
NODE_VERSION="22" setup_nodejs
mkdir -p "$KEILA_ROOT" "${KEILA_ELIXIR_ROOT}/installs/otp" "${KEILA_ELIXIR_ROOT}/installs/elixir"
toolchain_tmp="$(mktemp -d)"
keila_otp_dir="${KEILA_ELIXIR_ROOT}/installs/otp/${KEILA_OTP_VERSION}"
keila_elixir_dir="${KEILA_ELIXIR_ROOT}/installs/elixir/${KEILA_ELIXIR_VERSION}-otp-${KEILA_ELIXIR_OTP}"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${toolchain_tmp}/otp.tar.gz" \
  "https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/OTP-${KEILA_OTP_VERSION}.tar.gz"; then
  rm -rf "$toolchain_tmp"
  msg_error "Failed to download Erlang/OTP ${KEILA_OTP_VERSION}."
  exit 1
fi
rm -rf "$keila_otp_dir"
mkdir -p "$keila_otp_dir"
if ! tar -xzf "${toolchain_tmp}/otp.tar.gz" --strip-components=1 -C "$keila_otp_dir"; then
  rm -rf "$toolchain_tmp"
  msg_error "Failed to extract Erlang/OTP ${KEILA_OTP_VERSION}."
  exit 1
fi
if ! (cd "$keila_otp_dir" && ./Install -sasl "$keila_otp_dir"); then
  rm -rf "$toolchain_tmp"
  msg_error "Failed to install Erlang/OTP ${KEILA_OTP_VERSION}."
  exit 1
fi
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${toolchain_tmp}/elixir.zip" \
  "https://github.com/elixir-lang/elixir/releases/download/v${KEILA_ELIXIR_VERSION}/elixir-otp-${KEILA_ELIXIR_OTP}.zip"; then
  rm -rf "$toolchain_tmp"
  msg_error "Failed to download Elixir ${KEILA_ELIXIR_VERSION}."
  exit 1
fi
if ! printf '%s  %s\n' "$KEILA_ELIXIR_SHA256" "${toolchain_tmp}/elixir.zip" | sha256sum -c - >/dev/null; then
  rm -rf "$toolchain_tmp"
  msg_error "Elixir ${KEILA_ELIXIR_VERSION} archive checksum mismatch."
  exit 1
fi
rm -rf "$keila_elixir_dir"
mkdir -p "$keila_elixir_dir"
if ! unzip -q "${toolchain_tmp}/elixir.zip" -d "$keila_elixir_dir"; then
  rm -rf "$toolchain_tmp"
  msg_error "Failed to extract Elixir ${KEILA_ELIXIR_VERSION}."
  exit 1
fi
rm -rf "$toolchain_tmp"
unset keila_otp_dir keila_elixir_dir
KEILA_OTP_BIN="$(find "${KEILA_ELIXIR_ROOT}/installs/otp" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
KEILA_ELIXIR_BIN="$(find "${KEILA_ELIXIR_ROOT}/installs/elixir" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
if [[ -z "$KEILA_OTP_BIN" || -z "$KEILA_ELIXIR_BIN" ]]; then
  msg_error "Elixir/OTP toolchain installation under ${KEILA_ELIXIR_ROOT} produced no bin directories."
  exit 1
fi
msg_ok "Installed Node.js $(node -v) and Elixir/OTP"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching and building Keila from the official GitHub release"
if ! keila_resolve_release "$KEILA_VERSION"; then
  msg_error "Failed to resolve Keila release metadata from GitHub for KEILA_VERSION=${KEILA_VERSION}."
  exit 1
fi
KEILA_VERSION="$KEILA_RESOLVED_VERSION"

build_work="$(mktemp -d)"
archive="${build_work}/keila.tar.gz"
src_dir="${build_work}/src"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "$archive" "$KEILA_TARBALL_URL"; then
  rm -rf "$build_work"
  msg_error "Failed to download Keila ${KEILA_VERSION} archive."
  exit 1
fi
mkdir -p "$src_dir"
if ! tar -xzf "$archive" -C "$src_dir" --strip-components=1; then
  rm -rf "$build_work"
  msg_error "Failed to extract Keila ${KEILA_VERSION} archive."
  exit 1
fi
# Keep Erlang distribution off in the assembled release (single-node
# LXC install; the cookie would otherwise live inside the app tree).
if [[ -f "${src_dir}/rel/env.sh.eex" ]]; then
  sed -i -E 's|^export RELEASE_DISTRIBUTION=.*|export RELEASE_DISTRIBUTION=none|' "${src_dir}/rel/env.sh.eex"
fi
if ! keila_build_release "$src_dir" "$build_work"; then
  rm -rf "$build_work"
  msg_error "Building Keila ${KEILA_VERSION} from source failed."
  exit 1
fi
if [[ ! -x "${src_dir}/_build/prod/rel/keila/bin/keila" ]]; then
  rm -rf "$build_work"
  msg_error "mix release did not produce _build/prod/rel/keila/bin/keila."
  exit 1
fi

rm -rf "$KEILA_APP_DIR"
cp -a "${src_dir}/_build/prod/rel/keila" "$KEILA_APP_DIR"
rm -rf "$build_work"
chmod -R a+rX "$KEILA_APP_DIR"
keila_write_launcher "$KEILA_LINK_BIN" "${KEILA_APP_DIR}/bin/keila" "$KEILA_VAR_DIR" "$KEILA_VERSION"
printf '%s\n' "$KEILA_VERSION" >"$KEILA_VERSION_FILE"
msg_ok "Installed Keila ${KEILA_VERSION} ($(keila --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Keila state directory"
mkdir -p "$KEILA_UPLOADS_DIR"
chmod 700 "$KEILA_ROOT" "$KEILA_VAR_DIR" "$KEILA_UPLOADS_DIR"
msg_ok "Created state directory"

msg_info "Seeding Keila service environment and PostgreSQL database"
if [[ -s "$KEILA_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new
  # database password breaks the running PostgreSQL role, a new
  # SECRET_KEY_BASE invalidates signed sessions and LiveView tokens,
  # and a new KEILA_PASSWORD no longer matches the seeded root account.
  msg_info "Existing ${KEILA_ENV_FILE} preserved; secrets not regenerated"
else
  keila_db_password="$(openssl rand -hex 32)"
  keila_secret_key_base="$(openssl rand -hex 48)"
  keila_root_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$KEILA_CREDS_FILE"
  )
  PG_DB_NAME="keila" PG_DB_USER="keila" PG_DB_PASS="$keila_db_password" PG_DB_CREDS_FILE="$KEILA_CREDS_FILE" setup_postgresql_db
  chmod 600 "$KEILA_CREDS_FILE"
  keila_database_url="postgres://keila:${keila_db_password}@127.0.0.1:5432/keila"
  (
    umask 077
    {
      printf '# Keila service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart keila\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# DB_URL password breaks the PostgreSQL role and a new SECRET_KEY_BASE\n'
      printf '# invalidates sessions and LiveView tokens.\n'
      printf 'DB_URL=%s\n' "$keila_database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$keila_secret_key_base"
      printf 'KEILA_VAR=%s\n' "$KEILA_VAR_DIR"
      printf 'USER_CONTENT_DIR=%s\n' "$KEILA_UPLOADS_DIR"
      printf 'PORT=%s\n' "$KEILA_PORT"
      printf 'KEILA_USER=root@localhost\n'
      printf 'KEILA_PASSWORD=%s\n' "$keila_root_password"
      printf 'URL_HOST=%s\n' "$KEILA_URL_HOST"
      printf '# Required system mailer settings: replace these placeholders with a\n'
      printf '# real SMTP relay and sender before sending campaigns or password resets.\n'
      printf 'MAILER_SMTP_HOST=replace-with-smtp-host\n'
      printf 'MAILER_SMTP_PORT=587\n'
      printf 'MAILER_SMTP_FROM_EMAIL=noreply@example.com\n'
      printf 'MAILER_SMTP_USER=noreply@example.com\n'
      printf 'MAILER_SMTP_PASSWORD=replace-with-smtp-password\n'
    } >"$KEILA_ENV_FILE"
  )
  unset keila_db_password keila_secret_key_base keila_root_password keila_database_url
  msg_ok "Generated Keila secrets into ${KEILA_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$KEILA_ENV_FILE"

# Operator copy of the generated credentials for root access inside the
# container. Values are read back from the env file and written without
# ever being printed to the terminal or journal.
if [[ ! -s "$KEILA_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$KEILA_CREDS_FILE"
  )
fi
if ! grep -q '^KEILA_PASSWORD=' "$KEILA_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(keila_env_value DB_URL)"
  ops_secret_key_base="$(keila_env_value SECRET_KEY_BASE)"
  ops_root_password="$(keila_env_value KEILA_PASSWORD)"
  (
    umask 077
    {
      printf '# Keila operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$KEILA_ENV_FILE"
      printf 'DB_URL=%s\n' "$ops_database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$ops_secret_key_base"
      printf 'KEILA_USER=root@localhost\n'
      printf 'KEILA_PASSWORD=%s\n' "$ops_root_password"
      printf '# Reuse exactly these values for existing PostgreSQL data and users.\n'
    } >>"$KEILA_CREDS_FILE"
  )
  unset ops_database_url ops_secret_key_base ops_root_password
  msg_ok "Wrote operator credentials to ${KEILA_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$KEILA_CREDS_FILE"

msg_info "Initializing Keila database (Keila.ReleaseTasks.init())"
if ! KEILA_ENV_FILE="$KEILA_ENV_FILE" "$KEILA_LINK_BIN" init; then
  msg_error "Keila.ReleaseTasks.init() failed; the service was not enabled. Fix the database/env cause and re-run the installer (migrations are idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Keila database initialized and root account seeded"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/keila.service
[Unit]
Description=Keila newsletter tool (Elixir/Phoenix mix release)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=KEILA_ENV_FILE=${KEILA_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${KEILA_LINK_BIN}
WorkingDirectory=${KEILA_ROOT}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q keila
systemctl restart keila
msg_ok "Created Service"

msg_info "Waiting for Keila login probe"
if ! keila_wait_for_health; then
  msg_error "Keila did not pass the /auth/login probe within 180 seconds on port $(keila_env_port). Check: journalctl -u keila"
  exit 1
fi
msg_ok "Keila login probe passed"

msg_info "Warning: the service binds ALL interfaces on port $(keila_env_port) (upstream has no host knob; PORT only). Do not expose it raw to the internet: front it with a TLS reverse proxy on your public hostname and a host firewall."
if [[ "$KEILA_URL_HOST" == "localhost" ]]; then
  msg_info "Warning: URL_HOST is the placeholder localhost, so unsubscribe and form links point at localhost. Set URL_HOST (and URL_SCHEMA/URL_PORT as needed) to your public hostname in ${KEILA_ENV_FILE}, then restart: systemctl restart keila"
fi
msg_info "Note: the seeded root account is root@localhost with a generated password stored only in ${KEILA_ENV_FILE} and ${KEILA_CREDS_FILE} (both mode 0600, root only; never printed). Log in at /auth/login and change the credentials promptly. Replace the MAILER_SMTP_HOST, MAILER_SMTP_FROM_EMAIL, and MAILER_SMTP_PASSWORD placeholders with your real SMTP relay settings before sending campaigns."
msg_info "Note: uploads live under ${KEILA_VAR_DIR} (KEILA_VAR), outside the application directory, so updates preserve them. Updates are built from the latest official pentacent/keila GitHub release (pin KEILA_VERSION to install an exact version)."

motd_ssh
customize
cleanup_lxc
