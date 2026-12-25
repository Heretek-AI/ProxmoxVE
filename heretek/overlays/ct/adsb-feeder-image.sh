#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dirkhh/adsb-feeder-image

APP="ADS-B Feeder Image"
var_tags="${var_tags:-adsb;radio;feeder;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the service bind loopback 127.0.0.1:18103 (plain HTTP).
# Set var_adsb_feeder_image_host to a LAN address or 0.0.0.0 only behind a TLS
# reverse proxy.
export var_adsb_feeder_image_host="${var_adsb_feeder_image_host:-}"
export var_adsb_feeder_image_port="${var_adsb_feeder_image_port:-}"
export var_adsb_feeder_image_version="${var_adsb_feeder_image_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/adsb-feeder-image-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("ADS-B Feeder Image"
# would strip spaces only to miscase/miss the hyphenated slug).
NSAPP="adsb-feeder-image"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file (mode 0600).
ADSB_FEEDER_IMAGE_DIR="/opt/adsb-feeder-image"
ADSB_FEEDER_IMAGE_ENV_FILE="${ADSB_FEEDER_IMAGE_DIR}/adsb-feeder-image.env"
ADSB_FEEDER_IMAGE_SRC_DIR="${ADSB_FEEDER_IMAGE_DIR}/src"
ADSB_FEEDER_IMAGE_VENV="${ADSB_FEEDER_IMAGE_DIR}/venv"
ADSB_FEEDER_IMAGE_SAMPLE="${ADSB_FEEDER_IMAGE_DIR}/env.sample"
ADSB_FEEDER_IMAGE_BASE="/opt/adsb"

adsb_feeder_image_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ADSB_FEEDER_IMAGE_ENV_FILE" 2>/dev/null | tail -n 1
}

adsb_feeder_image_env_host() {
  local host=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    host="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

adsb_feeder_image_env_port() {
  local port=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    port="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18103" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18103"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
adsb_feeder_image_probe_host() {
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

# One bounded probe of the upstream liveness route. GET /running answers HTTP
# 200 with plain body OK once the Flask setup UI is serving (or 302 if web auth
# is enabled).
adsb_feeder_image_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  if [[ "$code" == "302" ]]; then
    return 0
  fi
  [[ "$code" == "200" && "$body" == "OK" ]]
}

adsb_feeder_image_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(adsb_feeder_image_probe_host "$(adsb_feeder_image_env_host)")"
  port="$(adsb_feeder_image_env_port)"
  probe_url="http://${probe_host}:${port}/running"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if adsb_feeder_image_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

adsb_feeder_image_restore_marker() {
  local backup_dir="$1" marker="${HOME:-/root}/.adsb-feeder-image"
  if [[ -f "${backup_dir}/version" ]]; then
    cp -a "${backup_dir}/version" "$marker"
  elif [[ -f "${backup_dir}/version.absent" ]]; then
    rm -f "$marker"
  fi
}

adsb_feeder_image_rollback_and_probe() {
  local backup_dir="$1" rc=0
  if [[ -d "${backup_dir}/src" ]]; then
    rm -rf "$ADSB_FEEDER_IMAGE_SRC_DIR"
    cp -a "${backup_dir}/src" "$ADSB_FEEDER_IMAGE_SRC_DIR" || rc=1
  fi
  if [[ -d "${backup_dir}/adsb" ]]; then
    local preserve_dir="" entry
    preserve_dir="$(mktemp -d "${backup_dir}/preserve.XXXXXX")" || rc=1
    if [[ -n "$preserve_dir" && -d "$preserve_dir" ]]; then
      for entry in config state logs data rb; do
        if [[ -e "${ADSB_FEEDER_IMAGE_BASE}/${entry}" ]]; then
          cp -a "${ADSB_FEEDER_IMAGE_BASE}/${entry}" "${preserve_dir}/" || rc=1
        fi
      done
      for entry in adsb.im.hotspot_disabled adsb.im.passwd.and.keys adsb.im.previous-version adsb.im.secure_image adsb.im.version app.adsb.feeder.image feeder-image.name finish-update.done verbose; do
        if [[ -f "${ADSB_FEEDER_IMAGE_BASE}/${entry}" ]]; then
          cp -a "${ADSB_FEEDER_IMAGE_BASE}/${entry}" "${preserve_dir}/" || rc=1
        fi
      done
    fi
    if ! rm -rf "$ADSB_FEEDER_IMAGE_BASE"; then
      rc=1
    fi
    if ((rc == 0)); then
      cp -a "${backup_dir}/adsb" "$ADSB_FEEDER_IMAGE_BASE" || rc=1
    fi
    if ((rc == 0)) && [[ -n "$preserve_dir" && -d "$preserve_dir" ]]; then
      cp -a "${preserve_dir}/." "$ADSB_FEEDER_IMAGE_BASE/" || rc=1
    fi
    if [[ -n "$preserve_dir" ]]; then
      rm -rf "$preserve_dir"
    fi
  fi
  if [[ -f "${backup_dir}/env.sample" ]]; then
    cp -a "${backup_dir}/env.sample" "$ADSB_FEEDER_IMAGE_SAMPLE" || rc=1
  fi
  adsb_feeder_image_restore_marker "$backup_dir" || rc=1
  if ((rc != 0)); then
    msg_error "Failed to restore ${APP} files from backup; backup retained at ${backup_dir}"
    return 1
  fi
  systemctl restart adsb-feeder-image || true
  if adsb_feeder_image_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the ADSB Feeder Image /running probe; check journalctl -u adsb-feeder-image"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${ADSB_FEEDER_IMAGE_BASE}/adsb-setup/app.py" || ! -x /usr/local/bin/adsb-feeder-image ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    msg_error "ADS-B Feeder Image env file ${ADSB_FEEDER_IMAGE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "${ADSB_FEEDER_IMAGE_VENV}/bin/python" ]]; then
    msg_error "${APP} Python 3.12 virtualenv missing at ${ADSB_FEEDER_IMAGE_VENV}; reinstall ${APP}."
    exit 1
  fi

  if check_for_gh_release "adsb-feeder-image" "dirkhh/adsb-feeder-image"; then
    local stage_dir backup_dir new_version app_src port
    stage_dir="$(mktemp -d /opt/adsb-feeder-image/.stage.XXXXXX)"
    backup_dir="$(mktemp -d /opt/adsb-feeder-image/.backup.XXXXXX)"
    if [[ -f "${HOME:-/root}/.adsb-feeder-image" ]]; then
      cp -a "${HOME:-/root}/.adsb-feeder-image" "${backup_dir}/version"
    else
      touch "${backup_dir}/version.absent"
    fi

    msg_info "Downloading ${APP} update"
    if ! fetch_and_deploy_gh_release "adsb-feeder-image" "dirkhh/adsb-feeder-image" "tarball" "latest" "$stage_dir"; then
      if ! adsb_feeder_image_restore_marker "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} release marker; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Failed to download ${APP} release; running installation untouched"
      exit 1
    fi
    app_src="${stage_dir}/src/modules/adsb-feeder/filesystem/root/opt/adsb"
    if [[ ! -f "${app_src}/adsb-setup/app.py" || ! -s "${app_src}/docker.image.versions" ]]; then
      if ! adsb_feeder_image_restore_marker "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} release marker; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Upstream adsb-setup tree missing in downloaded release; running installation untouched"
      exit 1
    fi

    msg_info "Creating Backup"
    [[ -d "$ADSB_FEEDER_IMAGE_SRC_DIR" ]] && cp -a "$ADSB_FEEDER_IMAGE_SRC_DIR" "${backup_dir}/src"
    [[ -d "$ADSB_FEEDER_IMAGE_BASE" ]] && cp -a "$ADSB_FEEDER_IMAGE_BASE" "${backup_dir}/adsb"
    [[ -f "$ADSB_FEEDER_IMAGE_SAMPLE" ]] && cp -a "$ADSB_FEEDER_IMAGE_SAMPLE" "${backup_dir}/env.sample"
    msg_ok "Backup Created"

    if ! "${ADSB_FEEDER_IMAGE_VENV}/bin/python" - "${app_src}/adsb-setup/app.py" <<'PY'; then
import sys
from pathlib import Path

app_py = Path(sys.argv[1])
text = app_py.read_text(encoding="utf-8")
old_host = 'host="0.0.0.0",'
new_host = 'host=os.environ.get("ADSBIM_HOST", "127.0.0.1"),'
old_port = 'port=self._d.env_by_tags("webport").valueint,'
new_port = 'port=int(os.environ.get("ADSBIM_PORT") or self._d.env_by_tags("webport").valueint),'
if old_host not in text or old_port not in text:
    raise RuntimeError("unexpected upstream app.py Flask bind shape")
text = text.replace(old_host, new_host, 1).replace(old_port, new_port, 1)
app_py.write_text(text, encoding="utf-8")
PY
      if ! adsb_feeder_image_restore_marker "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} release marker; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Failed to patch Flask bind in updated release; running installation untouched"
      exit 1
    fi

    new_version="$(cat "${HOME:-/root}/.adsb-feeder-image" 2>/dev/null || printf 'latest')"
    port="$(adsb_feeder_image_env_port)"
    {
      cat <<'EOF'
# ADS-B Feeder Image setup app environment seed (mode 0600 once copied).
# Apply edits with: systemctl restart adsb-feeder-image
EOF
      cat "${app_src}/docker.image.versions"
      printf '\n_ADSBIM_BASE_VERSION=%s\n' "$new_version"
      printf '_ADSBIM_CONTAINER_VERSION=%s\n' "$new_version"
      printf 'AF_WEBPORT=%s\n' "$port"
      printf 'AF_APP_INIT_DONE=True\n'
    } >"$ADSB_FEEDER_IMAGE_SAMPLE"

    rm -rf "$ADSB_FEEDER_IMAGE_SRC_DIR"
    mv "$stage_dir" "$ADSB_FEEDER_IMAGE_SRC_DIR"
    if ! ADSB_FEEDER_IMAGE_PORT="$port" ADSB_FEEDER_IMAGE_BASE="$ADSB_FEEDER_IMAGE_BASE" /usr/local/bin/adsb-feeder-image --prepare >/dev/null; then
      msg_error "Failed to sync updated ${APP} tree; rolling back"
      if ! adsb_feeder_image_rollback_and_probe "$backup_dir"; then
        msg_error "Backup retained at ${backup_dir} for recovery"
        exit 1
      fi
      rm -rf "$backup_dir"
      exit 1
    fi
    msg_ok "Updated ${APP} files"

    msg_info "Restarting Service"
    if ! systemctl restart adsb-feeder-image; then
      msg_error "Failed to restart ${APP}; rolling back"
      if ! adsb_feeder_image_rollback_and_probe "$backup_dir"; then
        msg_error "Backup retained at ${backup_dir} for recovery"
        exit 1
      fi
      rm -rf "$backup_dir"
      exit 1
    fi
    msg_ok "Restarted Service"

    if adsb_feeder_image_wait_for_health; then
      rm -rf "$backup_dir"
      msg_ok "Updated successfully!"
      exit 0
    fi
    msg_error "${APP} did not pass the /running probe after update; rolling back"
    if ! adsb_feeder_image_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no empty
# string literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s ADS-B Feeder Image setup UI (plain HTTP on the container address; the Flask setup UI has no TLS listener configured):%s\n%s%s%s%s:18103%s\n%s%s Service environment: /opt/adsb-feeder-image/adsb-feeder-image.env (mode 0600); editable app config: /opt/adsb/config/.env (mode 0600) and /opt/adsb/config/config.json. Both are preserved across updates.%s\n%s%s Upstream setup app: the Flask UI configures upstream Docker Compose feeder containers from ghcr.io (not bundled); Docker is installed in this container, but actual ADS-B reception needs USB/network SDR hardware passed through (LXC USB passthrough is not standard in Proxmox VE; upstream recommends a VM for USB SDRs). The setup app generates its own web-auth secret and login credentials on first use; no default credentials are installed.%s\n%s%s The service binds loopback 127.0.0.1:18103 by default. For LAN or public use change ADSB_FEEDER_IMAGE_HOST/PORT in the env file, front it with your own TLS reverse proxy, and restart: systemctl restart adsb-feeder-image. Never expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update check dirkhh/adsb-feeder-image GitHub releases natively, stage and sync the updated app tree while preserving /opt/adsb/config and state, restart the service, and gate on the bounded /running probe with backup-and-restore rollback on failure.%s\n%s%s Licence: GPL-3.0-only (upstream dirkhh/adsb-feeder-image); the setup stack is provided as-is and feeder aggregator/feed services have their own terms.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
