#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ClaperCo/Claper

APP="Claper"
var_tags="${var_tags:-presentations;polls;elixir}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_claper_host="${var_claper_host:-}"
export var_claper_port="${var_claper_port:-}"
export var_claper_base_url="${var_claper_base_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/claper-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="claper"
var_install="${NSAPP}-install"
color
catch_errors

CLAPER_ENV_FILE="/opt/claper/claper.env"
CLAPER_VAR_DIR="/opt/claper/var/claper"
CLAPER_APP_DIR="/opt/claper/app"
CLAPER_ELIXIR_ROOT="/opt/claper/.elixir-install"
CLAPER_VERSION_FILE="/opt/claper/version"
CLAPER_HOST="127.0.0.1"
CLAPER_PORT="18041"
CLAPER_REPO="ClaperCo/Claper"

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

claper_run_migrate() {
  local claper_bin="${CLAPER_BIN:-/usr/local/bin/claper}"
  CLAPER_ENV_FILE="$CLAPER_ENV_FILE" "$claper_bin" migrate
}

claper_toolchain_path() {
  local otp_bin elx_bin
  otp_bin="$(find "${CLAPER_ELIXIR_ROOT}/installs/otp" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
  elx_bin="$(find "${CLAPER_ELIXIR_ROOT}/installs/elixir" -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -n 1)"
  [[ -n "$otp_bin" && -n "$elx_bin" ]] || return 1
  printf '%s:%s\n' "$elx_bin" "$otp_bin"
}

claper_patch_source() {
  local src_dir="$1"
  if [[ -f "${src_dir}/rel/env.sh.eex" ]]; then
    sed -i -E 's|^export RELEASE_DISTRIBUTION=.*|export RELEASE_DISTRIBUTION=none|' "${src_dir}/rel/env.sh.eex"
  fi
}

claper_rollback_and_probe() {
  local backup_dir="${CLAPER_APP_DIR}.bak"
  rm -rf "${CLAPER_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$CLAPER_APP_DIR"
    mv "$backup_dir" "$CLAPER_APP_DIR" || true
  fi
  systemctl restart claper || true
  if claper_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the HTTP root probe; check journalctl -u claper"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/claper || ! -x "$CLAPER_APP_DIR/bin/claper" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$CLAPER_ENV_FILE" ]]; then
    msg_error "Claper env file ${CLAPER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local tc_path=""
  if ! tc_path="$(claper_toolchain_path)"; then
    msg_error "Elixir/OTP toolchain missing under ${CLAPER_ELIXIR_ROOT}; reinstall ${APP}."
    exit 1
  fi

  local release_json release_tag version tarball_url current_version
  msg_info "Checking latest ${APP} release on GitHub"
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${CLAPER_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  version="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
  if [[ -z "$version" || -z "$tarball_url" ]]; then
    msg_error "Failed to resolve latest ${APP} release metadata from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$CLAPER_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$CLAPER_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir src_dir stage_dir archive
  work_dir="$(mktemp -d)"
  archive="${work_dir}/claper.tar.gz"
  src_dir="${work_dir}/src"
  stage_dir="${CLAPER_APP_DIR}.stage"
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
  claper_patch_source "$src_dir"

  if ! (
    export PATH="${tc_path}:${PATH}"
    export MIX_ENV="prod"
    export PRESENTATION_STORAGE_DIR="$CLAPER_VAR_DIR"
    export HOME="$work_dir"
    export MIX_HOME="${work_dir}/.mix"
    export HEX_HOME="${work_dir}/.hex"
    cd "$src_dir"
    mix local.hex --force || exit 1
    mix local.rebar --force || exit 1
    mix deps.get --only prod || exit 1
    mix compile || exit 1
    mix assets.deploy || exit 1
    mix release --overwrite || exit 1
  ); then
    rm -rf "$work_dir"
    msg_error "Building ${APP} ${version} failed in staging."
    exit 1
  fi

  if [[ ! -x "${src_dir}/_build/prod/rel/claper/bin/claper" ]]; then
    rm -rf "$work_dir"
    msg_error "mix release did not produce bin/claper for ${APP} ${version}."
    exit 1
  fi
  cp -a "${src_dir}/_build/prod/rel/claper" "$stage_dir"
  rm -rf "$work_dir"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP}, swapping release, and running migrations"
  systemctl stop claper || true
  rm -rf "${CLAPER_APP_DIR}.bak"
  mv "$CLAPER_APP_DIR" "${CLAPER_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    claper_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$CLAPER_APP_DIR" || {
    claper_rollback_and_probe
    exit 1
  }
  if ! claper_run_migrate; then
    msg_error "claper migrate failed on ${version}; rolling back"
    claper_rollback_and_probe
    exit 1
  fi
  msg_ok "Claper database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart claper; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    claper_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if claper_wait_for_health; then
    if [[ -x /usr/local/bin/claper ]]; then
      sed -i -E "s|^CLAPER_VERSION=\"[^\"]*\"|CLAPER_VERSION=\"${version}\"|" /usr/local/bin/claper
    fi
    printf '%s\n' "$version" >"$CLAPER_VERSION_FILE"
    rm -rf "${CLAPER_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the HTTP root probe on ${version}; rolling back"
  claper_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Claper web UI (plain HTTP on the container address; no TLS listener configured):%s\n%s%s%s%s:18041%s\n%s%s Service secrets and settings: /opt/claper/claper.env (mode 0600); operator copy with the generated credentials: /root/claper-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Seeded admin: admin@claper.co with password claper (created once by claper seed); log in and change it immediately.%s\n%s%s PostgreSQL 16 (database claper) runs in this container. Set BASE_URL in /opt/claper/claper.env to your public origin (https://... behind your TLS reverse proxy) before first use and restart claper.%s\n%s%s Slide conversion tools installed: Ghostscript, ImageMagick, and LibreOffice Impress; uploaded presentations live under /opt/claper/var/claper/uploads.%s\n%s%s Licence: AGPL-3.0-only.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
