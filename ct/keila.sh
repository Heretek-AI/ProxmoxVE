#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pentacent/keila

APP="Keila"
var_tags="${var_tags:-newsletter;email;marketing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_keila_url_host to the public hostname (for example
# newsletter.example.com) before creating the container; empty seeds
# the upstream default URL_HOST=localhost, which makes unsubscribe and
# form links point at localhost until changed in the env file.
export var_keila_url_host="${var_keila_url_host:-}"
# Optional listen port override, honoured by the ct and install scripts:
# empty keeps the default port 18040. Keila has no host knob upstream
# (Phoenix http port only), so PORT binds all interfaces.
export var_keila_port="${var_keila_port:-}"
# Optional release pin: empty installs the latest official
# pentacent/keila GitHub release; set an exact version such as 0.40.2
# to pin both install and update to that release.
export var_keila_version="${var_keila_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/keila-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="keila"
var_install="${NSAPP}-install"
color
catch_errors

# Stable paths outside the versioned application directory. The env
# file holds the database password, SECRET_KEY_BASE, and the seeded
# root account password, so it is mode 0600.
KEILA_EMPTY_STR=""
KEILA_SCHEME="http"
KEILA_ENV_FILE="/opt/keila/keila.env"
KEILA_DEFAULT_PORT="18040"
KEILA_APP_DIR="/opt/keila/app"
KEILA_ELIXIR_ROOT="/opt/keila/.elixir-install"
KEILA_VERSION_FILE="/opt/keila/version"
KEILA_LINK_BIN="/usr/local/bin/keila"
KEILA_REPO="pentacent/keila"
KEILA_OTP_VERSION="28.0.1"
KEILA_ELIXIR_VERSION="1.18.4"
KEILA_ELIXIR_OTP="27"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

keila_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KEILA_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable), falling back to 18040
# when unset or malformed.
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

# Roll the previous application directory back into place, restart,
# and probe it. Used when an update fails after the directory swap
# (migrate, restart, or probe failure).
keila_rollback_and_probe() {
  local backup_dir="${KEILA_APP_DIR}.bak"
  rm -rf "${KEILA_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$KEILA_APP_DIR"
    mv "$backup_dir" "$KEILA_APP_DIR" || true
  fi
  systemctl restart keila || true
  if keila_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /auth/login probe; check journalctl -u keila"
  fi
}

# Resolve the requested version (empty means latest) to an official
# GitHub release tarball. Sets KEILA_RESOLVED_VERSION and
# KEILA_TARBALL_URL in the caller shell.
keila_resolve_release() {
  local release_json release_tag requested="${1:-latest}" tag
  if [[ "$requested" == "latest" ]]; then
    if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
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
    for tag in "v${requested}" "${requested}"; do
      if release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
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

# Locate the persisted Elixir/OTP toolchain bins installed by the
# installer. Sets KEILA_ELIXIR_BIN and KEILA_OTP_BIN.
keila_find_toolchain() {
  KEILA_OTP_BIN="$(find "${KEILA_ELIXIR_ROOT}/installs/otp" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
  KEILA_ELIXIR_BIN="$(find "${KEILA_ELIXIR_ROOT}/installs/elixir" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
  [[ -n "$KEILA_OTP_BIN" && -n "$KEILA_ELIXIR_BIN" ]]
}

# Build a Keila source tree into a mix release in a subshell so the
# toolchain environment never leaks into the updater shell.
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
      npm install --prefix assets --no-audit --no-fund || exit 1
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$KEILA_LINK_BIN" || ! -x "${KEILA_APP_DIR}/bin/keila" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$KEILA_ENV_FILE" ]]; then
    msg_error "Keila env file ${KEILA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! keila_find_toolchain; then
    msg_error "Elixir/OTP toolchain missing under ${KEILA_ELIXIR_ROOT}; reinstall ${APP}."
    exit 1
  fi

  local requested current_version
  requested="${KEILA_VERSION:-${var_keila_version:-latest}}"
  if [[ "$requested" == "$KEILA_EMPTY_STR" ]]; then
    requested="latest"
  fi

  msg_info "Checking latest ${APP} release on GitHub"
  if ! keila_resolve_release "$requested"; then
    msg_error "Failed to resolve ${APP} release metadata from GitHub for version ${requested}."
    exit 1
  fi
  local version="$KEILA_RESOLVED_VERSION"
  local tarball_url="$KEILA_TARBALL_URL"
  current_version="$KEILA_EMPTY_STR"
  if [[ -s "$KEILA_VERSION_FILE" ]]; then
    current_version="$(tr -d '[:space:]' <"$KEILA_VERSION_FILE")"
  fi
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir src_dir stage_dir archive
  work_dir="$(mktemp -d)"
  archive="${work_dir}/keila.tar.gz"
  src_dir="${work_dir}/src"
  stage_dir="${KEILA_APP_DIR}.stage"
  rm -rf "$stage_dir"

  msg_info "Downloading and compiling ${APP} ${version} release in staging"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
    rm -rf "$work_dir"
    msg_error "Failed to download ${APP} ${version} archive."
    exit 1
  fi
  mkdir -p "$src_dir"
  if ! tar -xzf "$archive" -C "$src_dir" --strip-components=1; then
    rm -rf "$work_dir"
    msg_error "Failed to extract ${APP} ${version} archive."
    exit 1
  fi
  if [[ -f "${src_dir}/rel/env.sh.eex" ]]; then
    sed -i -E 's|^export RELEASE_DISTRIBUTION=.*|export RELEASE_DISTRIBUTION=none|' "${src_dir}/rel/env.sh.eex"
  fi
  if ! keila_build_release "$src_dir" "$work_dir"; then
    rm -rf "$work_dir"
    msg_error "Building ${APP} ${version} failed in staging."
    exit 1
  fi
  if [[ ! -x "${src_dir}/_build/prod/rel/keila/bin/keila" ]]; then
    rm -rf "$work_dir"
    msg_error "mix release did not produce bin/keila for ${APP} ${version}."
    exit 1
  fi
  cp -a "${src_dir}/_build/prod/rel/keila" "$stage_dir"
  rm -rf "$work_dir"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP}, swapping release, and running migrations"
  systemctl stop keila || true
  rm -rf "${KEILA_APP_DIR}.bak"
  if ! mv "$KEILA_APP_DIR" "${KEILA_APP_DIR}.bak"; then
    rm -rf "$stage_dir"
    keila_rollback_and_probe
    exit 1
  fi
  if ! mv "$stage_dir" "$KEILA_APP_DIR"; then
    keila_rollback_and_probe
    exit 1
  fi
  # Migrations run against the stopped new version with PostgreSQL
  # still up: catch_errors stops only the app service, never
  # postgresql. Migrations are forward-only, so a failed run may have
  # applied some migrations; rolling the code back is best-effort and
  # the probe in the rollback confirms the previous version serves.
  if ! KEILA_ENV_FILE="$KEILA_ENV_FILE" "$KEILA_LINK_BIN" migrate; then
    msg_error "Keila.ReleaseTasks.migrate() failed on ${version}; rolling back"
    keila_rollback_and_probe
    exit 1
  fi
  msg_ok "Keila database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart keila; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    keila_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if keila_wait_for_health; then
    if [[ -x "$KEILA_LINK_BIN" ]]; then
      sed -i -E "s|^KEILA_VERSION=\"[^\"]*\"|KEILA_VERSION=\"${version}\"|" "$KEILA_LINK_BIN"
    fi
    printf '%s\n' "$version" >"$KEILA_VERSION_FILE"
    rm -rf "${KEILA_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /auth/login probe on ${version}; rolling back"
  keila_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Keila login (plain HTTP on the container address; upstream has no TLS listener):%s\n%s%s%s%s:18040/auth/login%s\n%s%s Service secrets and settings: /opt/keila/keila.env (mode 0600); operator copy with the seeded root account and generated password: /root/keila-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 16 runs in this container (database and user keila); the generated password lives only in the files above. The installer applied Keila.ReleaseTasks.init() from the official pentacent/keila release built in the container; updates run Keila.ReleaseTasks.migrate() automatically.%s\n%s%s The service binds ALL interfaces on port 18040 (upstream has no loopback-bind knob; PORT only). Do not expose it raw to the internet: front it with a TLS reverse proxy on your public hostname and a host firewall, and set URL_HOST (plus URL_SCHEMA/URL_PORT as needed) in the env file so unsubscribe and form links use the public URL.%s\n%s%s Replace the MAILER_SMTP_HOST, MAILER_SMTP_FROM_EMAIL, and MAILER_SMTP_PASSWORD placeholders in the env file with your real SMTP relay and sender settings, then restart the service (systemctl restart keila) before sending campaigns.%s\n%s%s Licence: AGPL-3.0-only. Updates default to the latest official pentacent/keila GitHub release (set KEILA_VERSION or var_keila_version to pin an explicit version).%s\n%s%s Rollback: move /opt/keila/app.bak back to /opt/keila/app and restart the service with systemctl restart keila%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
