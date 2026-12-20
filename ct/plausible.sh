#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/plausible/analytics

APP="Plausible"
var_tags="${var_tags:-analytics;elixir;clickhouse}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_plausible_base_url="${var_plausible_base_url:-}"
export var_plausible_host="${var_plausible_host:-}"
export var_plausible_port="${var_plausible_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/plausible-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="plausible"
var_install="${NSAPP}-install"
color
catch_errors

PLAUSIBLE_ENV_FILE="/opt/plausible/plausible.env"
PLAUSIBLE_VAR_DIR="/opt/plausible/var/plausible"
PLAUSIBLE_APP_DIR="/opt/plausible/app"
PLAUSIBLE_ELIXIR_DIR="/opt/plausible/elixir"
PLAUSIBLE_VERSION_FILE="/opt/plausible/version"
PLAUSIBLE_HOST="127.0.0.1"
PLAUSIBLE_PORT="18131"
PLAUSIBLE_REPO="plausible/analytics"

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

plausible_rollback_and_probe() {
  local backup_dir="${PLAUSIBLE_APP_DIR}.bak"
  rm -rf "${PLAUSIBLE_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$PLAUSIBLE_APP_DIR"
    mv "$backup_dir" "$PLAUSIBLE_APP_DIR" || true
  fi
  systemctl restart plausible || true
  if plausible_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /api/system/health/live probe; check journalctl -u plausible"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/plausible || ! -x "$PLAUSIBLE_APP_DIR/bin/plausible" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$PLAUSIBLE_ENV_FILE" ]]; then
    msg_error "Plausible env file ${PLAUSIBLE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "${PLAUSIBLE_ELIXIR_DIR}/bin/mix" ]]; then
    msg_error "Elixir toolchain missing under ${PLAUSIBLE_ELIXIR_DIR}; reinstall ${APP}."
    exit 1
  fi

  local release_json release_tag version tarball_url current_version
  msg_info "Checking latest ${APP} release on GitHub"
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${PLAUSIBLE_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  version="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
  if [[ -z "$version" || -z "$tarball_url" ]]; then
    msg_error "Failed to resolve latest ${APP} release metadata from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$PLAUSIBLE_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$PLAUSIBLE_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir src_dir stage_dir archive
  work_dir="$(mktemp -d)"
  archive="${work_dir}/plausible.tar.gz"
  src_dir="${work_dir}/src"
  stage_dir="${PLAUSIBLE_APP_DIR}.stage"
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

  if ! (
    export PATH="${PLAUSIBLE_ELIXIR_DIR}/bin:${PATH}"
    export MIX_ENV="ce"
    export HOME="$work_dir"
    export MIX_HOME="${work_dir}/.mix"
    export HEX_HOME="${work_dir}/.hex"
    cd "$src_dir"
    mix local.hex --force || exit 1
    mix local.rebar --force || exit 1
    mix deps.get --only ce || exit 1
    mix deps.compile || exit 1
    npm install --prefix assets --no-audit --no-fund || exit 1
    npm install --prefix tracker --no-audit --no-fund || exit 1
    npm run deploy --prefix tracker || exit 1
    mix compile || exit 1
    mix assets.deploy || exit 1
    mix phx.digest priv/static || exit 1
    mix download_country_database || exit 1
    [[ -s priv/geodb/dbip-country.mmdb.gz ]] || exit 1
    mix release --overwrite || exit 1
  ); then
    rm -rf "$work_dir"
    msg_error "Building ${APP} ${version} failed in staging."
    exit 1
  fi

  if [[ ! -x "${src_dir}/_build/ce/rel/plausible/bin/plausible" ]]; then
    rm -rf "$work_dir"
    msg_error "mix release did not produce bin/plausible for ${APP} ${version}."
    exit 1
  fi
  cp -a "${src_dir}/_build/ce/rel/plausible" "$stage_dir"
  rm -rf "$work_dir"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP}, swapping release, and running migrations"
  systemctl stop plausible || true
  rm -rf "${PLAUSIBLE_APP_DIR}.bak"
  mv "$PLAUSIBLE_APP_DIR" "${PLAUSIBLE_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    plausible_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$PLAUSIBLE_APP_DIR" || {
    plausible_rollback_and_probe
    exit 1
  }
  if ! PLAUSIBLE_ENV_FILE="$PLAUSIBLE_ENV_FILE" /usr/local/bin/plausible migrate; then
    msg_error "plausible migrate failed on ${version}; rolling back"
    plausible_rollback_and_probe
    exit 1
  fi
  msg_ok "Plausible database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart plausible; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    plausible_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if plausible_wait_for_health; then
    if [[ -x /usr/local/bin/plausible ]]; then
      sed -i -E "s|^PLAUSIBLE_VERSION=\"[^\"]*\"|PLAUSIBLE_VERSION=\"${version}\"|" /usr/local/bin/plausible
    fi
    printf '%s\n' "$version" >"$PLAUSIBLE_VERSION_FILE"
    rm -rf "${PLAUSIBLE_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/system/health/live probe on ${version}; rolling back"
  plausible_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Plausible dashboard (plain HTTP on the container address; no TLS listener is configured):%s\n%s%s%s%s:18131%s\n%s%s Service secrets and settings: /opt/plausible/plausible.env (mode 0600); operator copy with the generated credentials: /root/plausible-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 16 (plausible_db) and ClickHouse 24.12 (plausible_events_db) run in this container; generated passwords live only in the files above. Set BASE_URL in /opt/plausible/plausible.env to your public origin (https://... behind your TLS reverse proxy) before first use and restart the service.%s\n%s%s The service binds loopback 127.0.0.1:18131 by default. Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose plain HTTP raw to the internet.%s\n%s%s Open BASE_URL and create the first account: on first launch with no users registration is allowed even though DISABLE_REGISTRATION defaults to invite_only.%s\n%s%s Licence: Plausible Community Edition is AGPL-3.0-or-later (tracker script MIT).%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
