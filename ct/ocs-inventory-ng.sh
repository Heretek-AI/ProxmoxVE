#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OCSInventory-NG/OCSInventory-Server-Backend-Rework

APP="OCS Inventory NG"
var_tags="${var_tags:-inventory;asset-management;python}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_ocs_inventory_ng_host="${var_ocs_inventory_ng_host:-}"
export var_ocs_inventory_ng_port="${var_ocs_inventory_ng_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ocs-inventory-ng-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="ocs-inventory-ng"
var_install="${NSAPP}-install"
color
catch_errors

OCS_INVENTORY_NG_ENV_FILE="/opt/ocs-inventory-ng/ocs-inventory-ng.env"
OCS_INVENTORY_NG_VAR_DIR="/opt/ocs-inventory-ng/var"
OCS_INVENTORY_NG_APP_DIR="/opt/ocs-inventory-ng/app"
OCS_INVENTORY_NG_VERSION_FILE="/opt/ocs-inventory-ng/version"
OCS_INVENTORY_NG_BACKEND_REPO="OCSInventory-NG/OCSInventory-Server-Backend-Rework"
OCS_INVENTORY_NG_FRONTEND_REPO="OCSInventory-NG/OCSInventory-Server-Frontend-Rework"
OCS_INVENTORY_NG_HOST="127.0.0.1"
OCS_INVENTORY_NG_PORT="18120"

ocs_inventory_ng_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OCS_INVENTORY_NG_ENV_FILE" 2>/dev/null | tail -n 1
}

ocs_inventory_ng_config_host() {
  local host=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    host="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OCS_INVENTORY_NG_HOST" ;;
  *)
    if [[ ! "$host" =~ ^(0\.0\.0\.0|localhost|::1|([0-9]{1,3}\.){3}[0-9]{1,3})$ ]]; then
      host="$OCS_INVENTORY_NG_HOST"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

ocs_inventory_ng_config_port() {
  local port=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    port="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OCS_INVENTORY_NG_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OCS_INVENTORY_NG_PORT"
  fi
  printf '%s\n' "$port"
}

ocs_inventory_ng_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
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

ocs_inventory_ng_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"API is online!"* ]]
}

ocs_inventory_ng_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(ocs_inventory_ng_probe_host "$(ocs_inventory_ng_config_host)")"
  port="$(ocs_inventory_ng_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api-check/"
    ;;
  *)
    probe_url="${probe_host}:${port}/api-check/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if ocs_inventory_ng_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

ocs_inventory_ng_patch_backend() {
  local backend_dir="$1"
  python3 - "$backend_dir" <<'PY'
import sys
from pathlib import Path

backend = Path(sys.argv[1])
settings_path = backend / "ocsinventory_backend" / "settings.py"
settings = settings_path.read_text(encoding="utf-8")
old_base = "BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))"
new_base = (
    old_base
    + "\nDATA_DIR = os.getenv(\"OCS_INVENTORY_NG_DATA_DIR\", BASE_DIR)"
)
if old_base in settings and "OCS_INVENTORY_NG_DATA_DIR" not in settings:
    settings = settings.replace(old_base, new_base, 1)
settings = settings.replace('f"{BASE_DIR}/logs/', 'f"{DATA_DIR}/logs/')
settings = settings.replace(
    'MEDIA_ROOT = os.path.join(BASE_DIR, "media")',
    'MEDIA_ROOT = os.path.join(DATA_DIR, "media")',
)
settings = settings.replace(
    'EXTENSIONS_DIR = Path(BASE_DIR) / "extensions"',
    'EXTENSIONS_DIR = Path(DATA_DIR) / "extensions"',
)
settings_path.write_text(settings, encoding="utf-8")

sync_path = backend / "extension" / "sync.py"
if sync_path.exists():
    sync = sync_path.read_text(encoding="utf-8")
    sync = sync.replace(
        'root = Path(settings.BASE_DIR) / "extensions"',
        "root = Path(settings.EXTENSIONS_DIR)",
    )
    sync_path.write_text(sync, encoding="utf-8")
PY
}

ocs_inventory_ng_run_migrate() {
  if [[ ! -x /usr/local/bin/ocs-inventory-ng ]]; then
    msg_error "OCS Inventory NG launcher not found at /usr/local/bin/ocs-inventory-ng."
    return 1
  fi
  if [[ ! -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    msg_error "OCS Inventory NG env file ${OCS_INVENTORY_NG_ENV_FILE} not found; reinstall the container."
    return 1
  fi
  OCS_INVENTORY_NG_VAR="$OCS_INVENTORY_NG_VAR_DIR" \
    OCS_INVENTORY_NG_ENV_FILE="$OCS_INVENTORY_NG_ENV_FILE" \
    /usr/local/bin/ocs-inventory-ng migrate
}

ocs_inventory_ng_rollback_and_probe() {
  local backup_dir="${OCS_INVENTORY_NG_APP_DIR}.bak"
  rm -rf "${OCS_INVENTORY_NG_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$OCS_INVENTORY_NG_APP_DIR"
    mv "$backup_dir" "$OCS_INVENTORY_NG_APP_DIR" || true
  fi
  systemctl restart ocs-inventory-ng || true
  if ocs_inventory_ng_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /api-check/ probe; check journalctl -u ocs-inventory-ng"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/ocs-inventory-ng || ! -f "$OCS_INVENTORY_NG_APP_DIR/backend/manage.py" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    msg_error "OCS Inventory NG env file ${OCS_INVENTORY_NG_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v python3.13 >/dev/null 2>&1 || ! command -v nginx >/dev/null 2>&1; then
    msg_error "${APP} requires python3.13 and nginx on PATH; reinstall ${APP}."
    exit 1
  fi

  local be_json fe_json be_ver fe_ver be_url fe_url version current_version
  msg_info "Checking latest ${APP} releases on GitHub"
  be_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${OCS_INVENTORY_NG_BACKEND_REPO}/releases/latest")"
  fe_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${OCS_INVENTORY_NG_FRONTEND_REPO}/releases/latest")"
  be_ver="$(jq -r '.tag_name // empty' <<<"$be_json")"
  fe_ver="$(jq -r '.tag_name // empty' <<<"$fe_json")"
  be_ver="${be_ver#v}"
  fe_ver="${fe_ver#v}"
  be_url="$(jq -r '(.assets[]? | select(.name | test("backend.*\\.tar\\.gz$")) | .browser_download_url) // .tarball_url // empty' <<<"$be_json" | head -n 1)"
  fe_url="$(jq -r '(.assets[]? | select(.name | test("frontend.*\\.tar\\.gz$")) | .browser_download_url) // .tarball_url // empty' <<<"$fe_json" | head -n 1)"
  if [[ -z "$be_ver" || -z "$fe_ver" || -z "$be_url" || -z "$fe_url" ]]; then
    msg_error "Failed to resolve latest ${APP} backend/frontend releases from GitHub."
    exit 1
  fi
  version="${be_ver}+${fe_ver}"
  current_version=""
  [[ -s "$OCS_INVENTORY_NG_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$OCS_INVENTORY_NG_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir stage_dir
  work_dir="$(mktemp -d)"
  stage_dir="${OCS_INVENTORY_NG_APP_DIR}.stage"
  rm -rf "$stage_dir"
  mkdir -p "${stage_dir}/backend" "${stage_dir}/frontend"

  msg_info "Downloading and building ${APP} (${version}) in staging"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${work_dir}/backend.tar.gz" "$be_url" \
    || ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${work_dir}/frontend.tar.gz" "$fe_url"; then
    rm -rf "$work_dir" "$stage_dir"
    msg_error "Failed to download ${APP} archives."
    exit 1
  fi
  if ! tar -xzf "${work_dir}/backend.tar.gz" -C "${stage_dir}/backend" --strip-components=1 \
    || ! tar -xzf "${work_dir}/frontend.tar.gz" -C "${stage_dir}/frontend" --strip-components=1; then
    rm -rf "$work_dir" "$stage_dir"
    msg_error "Failed to extract ${APP} archives."
    exit 1
  fi
  rm -rf "$work_dir"

  if [[ ! -f "${stage_dir}/backend/manage.py" || ! -f "${stage_dir}/frontend/index.html" ]]; then
    rm -rf "$stage_dir"
    msg_error "Staged ${APP} archives are incomplete."
    exit 1
  fi

  ocs_inventory_ng_patch_backend "${stage_dir}/backend"
  python3.13 -m venv --clear "${stage_dir}/venv"
  if ! "${stage_dir}/venv/bin/pip" install --no-cache-dir \
    -r "${stage_dir}/backend/requirements.txt" \
    -r "${stage_dir}/backend/requirements_psql.txt" \
    "python-nmap==0.7.1" gunicorn; then
    rm -rf "$stage_dir"
    msg_error "Python dependency installation failed for ${APP} ${version}."
    exit 1
  fi
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping service, swapping application tree, and running migrations"
  systemctl stop ocs-inventory-ng || true
  rm -rf "${OCS_INVENTORY_NG_APP_DIR}.bak"
  mv "$OCS_INVENTORY_NG_APP_DIR" "${OCS_INVENTORY_NG_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    ocs_inventory_ng_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$OCS_INVENTORY_NG_APP_DIR" || {
    ocs_inventory_ng_rollback_and_probe
    exit 1
  }
  if ! ocs_inventory_ng_run_migrate; then
    msg_error "Django migration failed on ${version}; rolling back"
    ocs_inventory_ng_rollback_and_probe
    exit 1
  fi
  msg_ok "OCS Inventory NG database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart ocs-inventory-ng; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    ocs_inventory_ng_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if ocs_inventory_ng_wait_for_health; then
    if [[ -x /usr/local/bin/ocs-inventory-ng ]]; then
      sed -i -E \
        -e "s|^OCS_INVENTORY_NG_VERSION=\"[^\"]*\"|OCS_INVENTORY_NG_VERSION=\"${be_ver}\"|" \
        -e "s|^OCS_INVENTORY_NG_BACKEND_VERSION=\"[^\"]*\"|OCS_INVENTORY_NG_BACKEND_VERSION=\"${be_ver}\"|" \
        -e "s|^OCS_INVENTORY_NG_FRONTEND_VERSION=\"[^\"]*\"|OCS_INVENTORY_NG_FRONTEND_VERSION=\"${fe_ver}\"|" \
        /usr/local/bin/ocs-inventory-ng
    fi
    printf '%s\n' "$version" >"$OCS_INVENTORY_NG_VERSION_FILE"
    rm -rf "${OCS_INVENTORY_NG_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api-check/ probe on ${version}; rolling back"
  ocs_inventory_ng_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OCS Inventory NG console (plain HTTP on the container address; nginx/gunicorn has no TLS listener configured):%s\n%s%s%shttp://127.0.0.1:18120/ocsreports/%s\n%s%s Service env file: /opt/ocs-inventory-ng/ocs-inventory-ng.env (mode 0600); operator credential copy: /root/ocs-inventory-ng-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 15 runs in this container (database ocsdb, user ocsuser); the generated password lives only in the files above and is preserved across reinstalls.%s\n%s%s The Django migrations were applied and the default migration admin/admin password was replaced with the generated password recorded in the credential copy (login user admin).%s\n%s%s The service binds loopback 127.0.0.1:18120 by default. Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose plain HTTP raw to the internet.%s\n%s%s Automation jobs run every minute via ocs-inventory-ng-automation.timer (ocs-inventory-ng automation).%s\n%s%s Licence: GPL-3.0-only.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
