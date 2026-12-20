#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Combodo/iTop

APP="iTop"
var_tags="${var_tags:-itsm;cmdb;business}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps loopback 127.0.0.1:18050 (plain HTTP).
export var_itop_host="${var_itop_host:-}"
export var_itop_port="${var_itop_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/itop-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="itop"
var_install="${NSAPP}-install"
color
catch_errors

ITOP_ENV_FILE="/opt/itop/itop.env"
ITOP_APP_WEB="/opt/itop/app/web"
ITOP_VERSION_FILE="/opt/itop/.version"
ITOP_REPO="Combodo/iTop"
ITOP_DEFAULT_HOST="127.0.0.1"
ITOP_DEFAULT_PORT="18050"

itop_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ITOP_ENV_FILE" 2>/dev/null | tail -n 1
}

itop_config_host() {
  local host=""
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    host="$(itop_env_value ITOP_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9._-]*)
    host="$ITOP_DEFAULT_HOST"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

itop_config_port() {
  local port=""
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    port="$(itop_env_value ITOP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$ITOP_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ITOP_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

itop_probe_host() {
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

# Bounded root probe: iTop answers GET / with a 2xx or 3xx status once
# nginx and php-fpm are serving (before setup the root redirects to /setup/).
itop_wait_for_health() {
  local probe_host port deadline code probe_url
  probe_host="$(itop_probe_host "$(itop_config_host)")"
  port="$(itop_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl --proto '=http' --proto-redir '=http' -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 3
  done
  return 1
}

itop_rollback_and_probe() {
  local backup_dir="$1"
  if [[ -d "$backup_dir" ]]; then
    rm -rf -- "$ITOP_APP_WEB"
    mv -f -- "$backup_dir" "$ITOP_APP_WEB"
    systemctl restart itop || true
    if itop_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the loopback probe; check journalctl -u itop"
    fi
  else
    msg_error "Rollback backup missing; check journalctl -u itop"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d "$ITOP_APP_WEB" && ! -x /usr/local/bin/itop ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ITOP_ENV_FILE" ]]; then
    msg_error "iTop env file ${ITOP_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local api_url="https://api.github.com/repos/${ITOP_REPO}/releases/latest"
  local release_json="" tag="" target_ver="" asset_url="" asset_sha256="" current_ver=""
  if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$api_url")"; then
    msg_error "Failed to query latest ${APP} release from GitHub"
    exit 1
  fi
  tag="$(printf '%s' "$release_json" | jq -r '.tag_name // empty')"
  target_ver="${tag#v}"
  asset_url="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | test("^iTop-.*\\.zip$")) | .browser_download_url' | head -n 1)"
  asset_sha256="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | test("^iTop-.*\\.zip$")) | .digest // empty' | head -n 1)"
  if [[ -z "$target_ver" || -z "$asset_url" ]]; then
    msg_error "Could not resolve iTop release zip URL from latest GitHub release"
    exit 1
  fi
  current_ver="$(cat "$ITOP_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at ${current_ver}"
    exit 0
  fi

  local tmp_dir="" zip_path="" extract_dir="" staged_web="" backup_dir="${ITOP_APP_WEB}.bak"
  tmp_dir="$(mktemp -d /tmp/itop-update.XXXXXX)"
  zip_path="${tmp_dir}/itop.zip"
  extract_dir="${tmp_dir}/extract"
  mkdir -p "$extract_dir"

  msg_info "Downloading ${APP} ${target_ver}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$zip_path" "$asset_url"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to download ${APP} ${target_ver}; current version unchanged"
    exit 1
  fi
  if [[ "$asset_sha256" == sha256:* ]]; then
    local expected_hex="${asset_sha256#sha256:}"
    if ! printf '%s  %s\n' "$expected_hex" "$zip_path" | sha256sum -c --status; then
      rm -rf "$tmp_dir"
      msg_error "SHA-256 verification failed for ${APP} ${target_ver}; current version unchanged"
      exit 1
    fi
  fi
  if ! unzip -q "$zip_path" -d "$extract_dir"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to extract ${APP} ${target_ver} zip; current version unchanged"
    exit 1
  fi
  staged_web="${extract_dir}/web"
  if [[ ! -f "${staged_web}/index.php" || ! -f "${staged_web}/setup/index.php" ]]; then
    rm -rf "$tmp_dir"
    msg_error "Extracted iTop zip missing web/index.php or web/setup/index.php; current version unchanged"
    exit 1
  fi
  msg_ok "Downloaded and staged ${APP} ${target_ver}"

  msg_info "Stopping Service"
  systemctl stop itop || true
  msg_ok "Stopped Service"

  rm -rf -- "$backup_dir"
  mv -f -- "$ITOP_APP_WEB" "$backup_dir"
  mv -f -- "$staged_web" "$ITOP_APP_WEB"
  chown -R itop:itop "$ITOP_APP_WEB"
  rm -rf "$tmp_dir"

  msg_info "Starting Service"
  if ! systemctl start itop; then
    msg_error "Failed to start ${APP} ${target_ver}; rolling back"
    itop_rollback_and_probe "$backup_dir"
    exit 1
  fi
  msg_ok "Started Service"

  if itop_wait_for_health; then
    printf '%s\n' "$target_ver" >"$ITOP_VERSION_FILE"
    rm -rf -- "$backup_dir"
    msg_ok "Updated ${APP} to ${target_ver} successfully!"
    msg_info "Note: /opt/itop/app/web is updated; the live web tree at /opt/itop/var/itop/web is preserved by design. To apply new iTop code to an already configured instance, back up /opt/itop/var/itop/web, replace its code preserving conf/, data/, log/, extensions/, env-*/ and .itop-tree-complete, chmod u+w conf/production/config-itop.php, restart, run the upgrade wizard at /setup/, then chmod 400 the config."
    exit 0
  fi
  msg_error "${APP} did not pass the loopback probe on ${target_ver}; rolling back"
  itop_rollback_and_probe "$backup_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s iTop web UI (plain HTTP on loopback inside the container; the launcher serves nginx + php-fpm):%s\n%s%s%shttp://127.0.0.1:%s/%s\n%s%s Complete the setup wizard at /setup/ (the root redirects there on first start): enter 127.0.0.1 (not localhost) as the database server with database/user itop and the generated password from /opt/itop/itop.env (mode 0600) or /root/itop-db-credentials.txt (mode 0600, root only; secrets are never printed here), the administrator account, and the Graphviz dot path /usr/bin/dot.%s\n%s%s MariaDB runs in this container and the generated iTop database password lives only in the mode-0600 files above; the wizard writes /opt/itop/var/itop/web/conf/production/config-itop.php (chmod 400 it after setup; make it writable again only for a setup/upgrade run). The pristine tree at /opt/itop/app/web stays untouched and /opt/itop/var/itop/web is the live tree.%s\n%s%s The service binds loopback 127.0.0.1:18050 by default (ITOP_HOST/ITOP_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname before LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s iTop 3.3 supports PHP 8.2-8.4 only and needs the provisioned php8.4 packages, nginx and graphviz.%s\n%s%s Updates via /usr/bin/update fetch the latest Combodo/iTop release zip from GitHub, stage it before stopping, back up /opt/itop/app/web, re-probe /, and roll back automatically on failure (preserving /opt/itop/var/itop/web).%s\n%s%s Licensing: AGPL-3.0-only (Combodo/iTop).%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${ITOP_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"