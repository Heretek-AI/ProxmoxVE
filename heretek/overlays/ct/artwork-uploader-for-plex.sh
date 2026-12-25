#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mscodemonkey/artwork-uploader-plex

APP="Artwork Uploader for Plex"
var_tags="${var_tags:-media;plex;artwork;automation}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_artwork_uploader_host / var_artwork_uploader_port before
# creating the container to change the bind; empty keeps loopback
# 127.0.0.1:18151 (plain HTTP).
export var_artwork_uploader_host="${var_artwork_uploader_host:-}"
export var_artwork_uploader_port="${var_artwork_uploader_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/artwork-uploader-for-plex-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Artwork Uploader for Plex" would strip spaces to artworkuploaderforplex).
NSAPP="artwork-uploader-for-plex"
var_install="${NSAPP}-install"
color
catch_errors

AU_SLUG="artwork-uploader-for-plex"
AU_DIR="/opt/artwork-uploader-for-plex"
AU_APP_DIR="${AU_DIR}/app"
AU_VENV_DIR="${AU_DIR}/.venv"
AU_VAR_DIR="${AU_DIR}/var/artwork-uploader-for-plex"
AU_ENV_FILE="${AU_DIR}/artwork-uploader-for-plex.env"
AU_VERSION_FILE="${AU_DIR}/.installed-version"
AU_BIN="/usr/local/bin/artwork-uploader-for-plex"
AU_DEFAULT_HOST="127.0.0.1"
AU_DEFAULT_PORT="18151"

au_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$AU_ENV_FILE" 2>/dev/null | tail -n 1
}

au_config_host() {
  local host=""
  if [[ -s "$AU_ENV_FILE" ]]; then
    host="$(au_env_value ARTWORK_UPLOADER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9_.:-]*)
    host="$AU_DEFAULT_HOST"
    ;;
  *)
    # Valid bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

au_config_port() {
  local port=""
  if [[ -s "$AU_ENV_FILE" ]]; then
    port="$(au_env_value ARTWORK_UPLOADER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$AU_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; range check applies below.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$AU_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

au_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$AU_DEFAULT_HOST"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

au_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"healthy"'* ]]
}

au_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(au_probe_host "$(au_config_host)")"
  port="$(au_config_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if au_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

au_patch_sources() {
  local app_dir="$1"
  python3 - "$app_dir" <<'PY'
import pathlib, sys

app_dir = pathlib.Path(sys.argv[1])
main_py = app_dir / "artwork_uploader.py"
text = main_py.read_text(encoding="utf-8")
old_bind = "web_routes.start_web_server(web_app, DEFAULT_WEB_HOST, port or DEFAULT_WEB_PORT, globals.debug)"
new_bind = (
    'web_routes.start_web_server(web_app, os.environ.get("ARTWORK_UPLOADER_HOST", "127.0.0.1"), '
    "port or DEFAULT_WEB_PORT, globals.debug)"
)
if old_bind in text:
    main_py.write_text(text.replace(old_bind, new_bind, 1), encoding="utf-8")

util_py = app_dir / "services" / "utility_service.py"
utext = util_py.read_text(encoding="utf-8")
old_dir = "return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))"
if old_dir in utext:
    util_py.write_text(utext.replace(old_dir, "return os.getcwd()", 1), encoding="utf-8")
PY
}

au_rollback_and_probe() {
  local backup_dir="$1"
  rm -rf "$AU_APP_DIR" "$AU_VENV_DIR"
  if [[ -d "${AU_APP_DIR}.previous" ]]; then
    mv "${AU_APP_DIR}.previous" "$AU_APP_DIR" || true
  fi
  if [[ -d "${AU_VENV_DIR}.previous" ]]; then
    mv "${AU_VENV_DIR}.previous" "$AU_VENV_DIR" || true
  fi
  if [[ -n "$backup_dir" && -d "$backup_dir" ]]; then
    if [[ -f "${backup_dir}/config.json" ]]; then
      cp -a "${backup_dir}/config.json" "${AU_VAR_DIR}/config/config.json" || true
      chmod 600 "${AU_VAR_DIR}/config/config.json" || true
    fi
    if [[ -f "${backup_dir}/artwork-uploader-for-plex.env" ]]; then
      cp -a "${backup_dir}/artwork-uploader-for-plex.env" "$AU_ENV_FILE" || true
      chmod 600 "$AU_ENV_FILE" || true
    fi
  fi
  systemctl restart "$AU_SLUG" || true
  if au_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /api/health probe; check journalctl -u ${AU_SLUG}"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d "$AU_APP_DIR" || ! -x "${AU_VENV_DIR}/bin/python" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$AU_ENV_FILE" || ! -x "$AU_BIN" ]]; then
    msg_error "Artwork Uploader env file or launcher missing; reinstall ${APP}."
    exit 1
  fi

  local python_minor=""
  if command -v python3.14 >/dev/null 2>&1; then
    python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    msg_error "uv is required on PATH to update ${APP}; reinstall ${APP}."
    exit 1
  fi

  local target_tag="${ARTWORK_UPLOADER_VERSION:-latest}"
  if [[ "$target_tag" == "latest" ]]; then
    msg_info "Checking GitHub for the latest ${APP} release"
    target_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
      "https://api.github.com/repos/mscodemonkey/artwork-uploader-plex/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  else
    target_tag="v${target_tag#v}"
  fi
  if [[ -z "$target_tag" || ! "$target_tag" =~ ^v?[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_tag" == *".."* ]]; then
    msg_error "Could not resolve a valid target release tag for ${APP} (got: ${target_tag:-empty})."
    exit 1
  fi

  local installed_version=""
  installed_version="$(cat "$AU_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$installed_version" == "$target_tag" ]]; then
    msg_ok "Already on ${APP} ${target_tag}"
    exit 0
  fi

  msg_info "Downloading and staging ${APP} ${target_tag} (service stays running)"
  local staging_app="${AU_APP_DIR}.next"
  local staging_venv="${AU_VENV_DIR}.next"
  local tarball="/tmp/${AU_SLUG}-${target_tag}.tar.gz"
  rm -rf "$staging_app" "$staging_venv" "$tarball"
  mkdir -p "$staging_app"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 \
    "https://github.com/mscodemonkey/artwork-uploader-plex/archive/refs/tags/${target_tag}.tar.gz" -o "$tarball"; then
    rm -rf "$staging_app" "$tarball"
    msg_error "Failed to download ${APP} ${target_tag}; current version unchanged"
    exit 1
  fi
  if ! tar -xzf "$tarball" -C "$staging_app" --strip-components=1 || [[ ! -f "${staging_app}/requirements.txt" ]]; then
    rm -rf "$staging_app" "$tarball"
    msg_error "Failed to extract ${APP} ${target_tag} archive; current version unchanged"
    exit 1
  fi
  rm -f "$tarball"
  au_patch_sources "$staging_app"

  if ! $STD uv venv "$staging_venv" --python 3.14 ||
    ! $STD uv pip install --python "${staging_venv}/bin/python" --no-cache -r "${staging_app}/requirements.txt"; then
    rm -rf "$staging_app" "$staging_venv"
    msg_error "Failed to build staging virtualenv for ${APP} ${target_tag}; current version unchanged"
    exit 1
  fi
  msg_ok "Staged ${APP} ${target_tag}"

  local backup_dir="${AU_DIR}/.update-backup-$$"
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir"
  if ! cp -a "$AU_ENV_FILE" "${backup_dir}/artwork-uploader-for-plex.env"; then
    rm -rf "$backup_dir" "$staging_app" "$staging_venv"
    msg_error "Failed to back up ${AU_ENV_FILE}; aborting before stopping service"
    exit 1
  fi
  if [[ -f "${AU_VAR_DIR}/config/config.json" ]]; then
    if ! cp -a "${AU_VAR_DIR}/config/config.json" "${backup_dir}/config.json"; then
      rm -rf "$backup_dir" "$staging_app" "$staging_venv"
      msg_error "Failed to back up config.json; aborting before stopping service"
      exit 1
    fi
  fi

  msg_info "Stopping Service"
  systemctl stop "$AU_SLUG" || true
  msg_ok "Stopped Service"

  rm -rf "${AU_APP_DIR}.previous" "${AU_VENV_DIR}.previous"
  if [[ -d "$AU_APP_DIR" ]]; then
    mv "$AU_APP_DIR" "${AU_APP_DIR}.previous" || {
      rm -rf "$staging_app" "$staging_venv" "$backup_dir"
      systemctl start "$AU_SLUG" || true
      exit 1
    }
  fi
  if [[ -d "$AU_VENV_DIR" ]]; then
    mv "$AU_VENV_DIR" "${AU_VENV_DIR}.previous" || {
      mv "${AU_APP_DIR}.previous" "$AU_APP_DIR" || true
      rm -rf "$staging_app" "$staging_venv" "$backup_dir"
      systemctl start "$AU_SLUG" || true
      exit 1
    }
  fi
  if ! mv "$staging_app" "$AU_APP_DIR" || ! mv "$staging_venv" "$AU_VENV_DIR"; then
    au_rollback_and_probe "$backup_dir"
    rm -rf "$backup_dir"
    exit 1
  fi

  mkdir -p "${AU_VAR_DIR}/config" "${AU_VAR_DIR}/bulk_imports" "${AU_VAR_DIR}/logs"
  chmod 700 "$AU_DIR" "$AU_VAR_DIR"
  [[ -f "${AU_VAR_DIR}/config/config.json" ]] && chmod 600 "${AU_VAR_DIR}/config/config.json"
  chmod 600 "$AU_ENV_FILE"

  msg_info "Restarting Service"
  if ! systemctl restart "$AU_SLUG"; then
    msg_error "Failed to restart ${APP} on ${target_tag}; rolling back"
    au_rollback_and_probe "$backup_dir"
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if au_wait_for_health; then
    printf '%s\n' "$target_tag" >"$AU_VERSION_FILE"
    rm -rf "${AU_APP_DIR}.previous" "${AU_VENV_DIR}.previous" "$backup_dir"
    msg_ok "Updated successfully to ${target_tag}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on ${target_tag}; rolling back"
  au_rollback_and_probe "$backup_dir"
  rm -rf "$backup_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Artwork Uploader for Plex web UI (plain HTTP on the container address; the service has no TLS listener):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18151${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18151 by default. Open the web UI, go to Settings, and enter your external Plex base URL and token plus the TV/movie libraries; the server starts and /api/health answers before Plex is configured. Authentication is OFF upstream by default: enable Basic Auth or OIDC in Settings before exposing the service beyond loopback, and front public/LAN use with your own TLS reverse proxy.${CL}"
echo -e "${INFO}${YW} State lives under /opt/artwork-uploader-for-plex/var/artwork-uploader-for-plex (config/config.json mode 0600 holds the Plex token, OIDC secret, webhook token, auth hash and schedules; bulk_imports/ and logs/ live beside it). The service env file /opt/artwork-uploader-for-plex/artwork-uploader-for-plex.env (mode 0600) holds ARTWORK_UPLOADER_HOST/PORT and ARTWORK_UPLOADER_VAR; apply edits with: systemctl restart artwork-uploader-for-plex${CL}"
echo -e "${INFO}${YW} Kometa: saving to the Kometa asset directory works with an operator path; Kometa auto-run needs the Docker CLI and a Docker daemon/socket running a Kometa container, which this LXC does not bundle. Plex local media assets mode needs filesystem access to the media folders; no Plex server or database is bundled.${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u artwork-uploader-for-plex. Updates via /usr/bin/update stage the upstream GitHub release and uv CPython 3.14 virtualenv before stopping the service, back up config/env, and gate on /api/health with automatic rollback.${CL}"
