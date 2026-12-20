#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/farmOS/farmOS

APP="farmOS"
var_tags="${var_tags:-agriculture;farming;drupal}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_farmos_host="${var_farmos_host:-}"
export var_farmos_port="${var_farmos_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/farmos-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="farmos"
var_install="${NSAPP}-install"
color
catch_errors

FARMOS_ENV_FILE="/opt/farmos/farmos.env"
FARMOS_APP_SRC="/opt/farmos/app-src"
FARMOS_VERSION_FILE="/opt/farmos/.version"
FARMOS_REPO="farmOS/farmOS"

farmos_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FARMOS_ENV_FILE" 2>/dev/null | tail -n 1
}

farmos_env_host() {
  local host=""
  if [[ -s "$FARMOS_ENV_FILE" ]]; then
    host="$(farmos_env_value FARMOS_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

farmos_env_port() {
  local port=""
  if [[ -s "$FARMOS_ENV_FILE" ]]; then
    port="$(farmos_env_value FARMOS_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18130"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18130"
  fi
  printf '%s\n' "$port"
}

farmos_probe_host() {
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

# Bounded readiness probe: GET /user/login answers HTTP 200 once farmOS
# (Drupal) is installed and serving.
farmos_wait_for_health() {
  local probe_host port deadline code probe_url probe_scheme
  probe_host="$(farmos_probe_host "$(farmos_env_host)")"
  port="$(farmos_env_port)"
  probe_scheme="${FARMOS_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid FARMOS_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/user/login"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

farmos_run_updatedb() {
  runuser -u farmos -- env PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin FARMOS_ENV_FILE="$FARMOS_ENV_FILE" /usr/local/bin/farmos drush updatedb -y
}

farmos_rollback_and_probe() {
  local backup_dir="$1"
  if [[ -d "$backup_dir" ]]; then
    rm -rf -- "$FARMOS_APP_SRC"
    mv -f -- "$backup_dir" "$FARMOS_APP_SRC"
    systemctl restart farmos || true
    if farmos_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /user/login probe; check journalctl -u farmos"
    fi
  else
    msg_error "Rollback backup missing; check journalctl -u farmos"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d "$FARMOS_APP_SRC" || ! -x /usr/local/bin/farmos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$FARMOS_ENV_FILE" ]]; then
    msg_error "farmOS env file ${FARMOS_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local api_url="https://api.github.com/repos/${FARMOS_REPO}/releases/latest"
  local release_json="" tag="" target_ver="" asset_url="" asset_sha256="" current_ver=""
  if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$api_url")"; then
    msg_error "Failed to query latest ${APP} release from GitHub"
    exit 1
  fi
  tag="$(printf '%s' "$release_json" | jq -r '.tag_name // empty')"
  target_ver="${tag#v}"
  asset_url="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | test("^farmOS-.*\\.tar\\.gz$")) | .browser_download_url' | head -n 1)"
  asset_sha256="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | test("^farmOS-.*\\.tar\\.gz$")) | .digest // empty' | head -n 1)"
  if [[ -z "$target_ver" || -z "$asset_url" ]]; then
    msg_error "Could not resolve farmOS release tarball URL from latest GitHub release"
    exit 1
  fi
  current_ver="$(cat "$FARMOS_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at v${current_ver}"
    exit 0
  fi

  local backup_dir="${FARMOS_APP_SRC}.bak"
  if [[ -d "$backup_dir" || -f /opt/farmos/.target-version ]]; then
    msg_info "Recovering previous ${APP} installation from an interrupted update"
    if [[ -d "$backup_dir" ]]; then
      rm -rf -- "$FARMOS_APP_SRC"
      mv -f -- "$backup_dir" "$FARMOS_APP_SRC"
    fi
    rm -f "/opt/farmos/.target-version"
    systemctl restart farmos || true
    if ! farmos_wait_for_health; then
      msg_error "Recovered previous ${APP} version failed the /user/login probe; refusing to update"
      exit 1
    fi
  fi

  local tmp_dir="" tarball="" extract_dir="" src_root="" staged_src=""
  tmp_dir="$(mktemp -d /tmp/farmos-update.XXXXXX)"
  tarball="${tmp_dir}/farmos.tar.gz"
  extract_dir="${tmp_dir}/extract"
  staged_src="${tmp_dir}/app-src"
  mkdir -p "$extract_dir" "$staged_src"

  msg_info "Downloading ${APP} v${target_ver}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$tarball" "$asset_url"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to download ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  if [[ "$asset_sha256" == sha256:* ]]; then
    local expected_hex="${asset_sha256#sha256:}"
    if ! printf '%s  %s\n' "$expected_hex" "$tarball" | sha256sum -c --status; then
      rm -rf "$tmp_dir"
      msg_error "SHA-256 verification failed for ${APP} v${target_ver}; current version unchanged"
      exit 1
    fi
  fi
  if ! tar -xzf "$tarball" -C "$extract_dir"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to extract ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  if [[ -f "${extract_dir}/web/index.php" ]]; then
    src_root="$extract_dir"
  elif [[ -f "${extract_dir}/farmOS/web/index.php" ]]; then
    src_root="${extract_dir}/farmOS"
  elif [[ -f "${extract_dir}/farmos/web/index.php" ]]; then
    src_root="${extract_dir}/farmos"
  else
    src_root="$(find "$extract_dir" -maxdepth 2 -name index.php -path '*/web/index.php' -exec dirname {} \; | head -n 1)"
    [[ -n "$src_root" ]] && src_root="$(dirname "$src_root")"
  fi
  if [[ -z "$src_root" || ! -f "${src_root}/web/index.php" || ! -f "${src_root}/vendor/autoload.php" ]]; then
    rm -rf "$tmp_dir"
    msg_error "Extracted archive missing web/index.php or vendor/autoload.php; current version unchanged"
    exit 1
  fi
  for entry in web vendor composer.json composer.lock; do
    [[ -e "${src_root}/${entry}" ]] && cp -a "${src_root}/${entry}" "${staged_src}/"
  done
  msg_ok "Downloaded and staged ${APP} v${target_ver}"

  msg_info "Stopping Service"
  systemctl stop farmos || true
  msg_ok "Stopped Service"

  rm -rf -- "$backup_dir"
  mv -f -- "$FARMOS_APP_SRC" "$backup_dir"
  mv -f -- "$staged_src" "$FARMOS_APP_SRC"
  chown -R farmos:farmos "$FARMOS_APP_SRC"
  printf '%s\n' "$target_ver" >"/opt/farmos/.target-version"
  rm -rf "$tmp_dir"

  msg_info "Running farmOS database updates (drush updatedb)"
  if ! farmos_run_updatedb; then
    msg_error "drush updatedb failed on v${target_ver}; rolling back"
    rm -f "/opt/farmos/.target-version"
    farmos_rollback_and_probe "$backup_dir"
    exit 1
  fi
  msg_ok "farmOS database updates applied"

  msg_info "Starting Service"
  if ! systemctl start farmos; then
    msg_error "Failed to start ${APP} v${target_ver}; rolling back"
    rm -f "/opt/farmos/.target-version"
    farmos_rollback_and_probe "$backup_dir"
    exit 1
  fi
  msg_ok "Started Service"

  if farmos_wait_for_health; then
    printf '%s\n' "$target_ver" >"$FARMOS_VERSION_FILE"
    rm -f "/opt/farmos/.target-version"
    rm -rf -- "$backup_dir"
    msg_ok "Updated ${APP} to v${target_ver} successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /user/login probe on v${target_ver}; rolling back"
  rm -f "/opt/farmos/.target-version"
  farmos_rollback_and_probe "$backup_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} farmOS web UI (plain HTTP on its bind/port inside the container; nginx has no TLS listener configured):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:$(farmos_env_port)/user/login${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18130 by default. For LAN or public use set FARMOS_HOST/FARMOS_PORT in ${FARMOS_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart farmos.${CL}"
echo -e "${INFO}${YW} Log in as admin with the generated password stored only in /root/farmos-credentials.txt (mode 0600, root only; never printed here). PostgreSQL 16 runs in this container (database/user farmos); the generated database password and Drupal hash_salt live in ${FARMOS_ENV_FILE} (mode 0600, parsed by the launcher without shell evaluation).${CL}"
echo -e "${INFO}${YW} Drupal settings.php and uploads live under /opt/farmos/var/farmos/sites outside the app tree so updates preserve them. farmOS cron does not run automatically: schedule runuser -u farmos -- env FARMOS_ENV_FILE=${FARMOS_ENV_FILE} /usr/local/bin/farmos drush cron weekly.${CL}"
echo -e "${INFO}${YW} The GEOS PHP extension from the upstream Docker image is not included; farmOS runs without it but geometry calculations are less accurate.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update fetch the latest prebuilt farmOS release from GitHub, back up the app tree, run drush updatedb, re-probe /user/login, and roll back automatically on failure.${CL}"