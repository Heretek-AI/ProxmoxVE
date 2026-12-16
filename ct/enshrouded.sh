#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jsknnr/enshrouded-server

APP="Enshrouded Server"
var_tags="${var_tags:-games;game-server;docker}"
# Honest sizing: the upstream image is amd64-only and roughly 774 MB
# compressed; on first start its entrypoint downloads the roughly
# 8 GB Windows dedicated-server depot via SteamCMD and runs it under
# GE-Proton/Wine, so the disk must hold the image, the persisted
# depot/Steam cache and the Proton prefix with headroom. 2 CPU /
# 4096 MiB / 32 GB is the floor this script provisions; an ARM64
# host or template cannot run the amd64-only image at all.
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-no}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and
# keyctl. No host Docker socket, device passthrough or privileged
# container is requested: the nested container runs upstream's own
# image as its steam user. If a future Proxmox update breaks nested
# Docker, move the stack (compose tree plus both volumes) to a VM.
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Preset any of these before creating the container to seed the
# mode-0600 operator env file inside the LXC. All default empty on
# purpose: the install script falls back to the upstream defaults
# (server name Enshrouded Containerized, 16 slots, no password).
# The password is optional upstream - empty means a public server -
# so it is operator-supplied, never generated, printed or committed.
export var_enshrouded_server_name="${var_enshrouded_server_name:-}"
export var_enshrouded_server_password="${var_enshrouded_server_password:-}"
export var_enshrouded_server_slots="${var_enshrouded_server_slots:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/enshrouded-install.sh regardless
# of how variables() derives NSAPP/var_install from APP
# ("Enshrouded Server" would not survive as "enshrouded").
NSAPP="enshrouded"
var_install="${NSAPP}-install"
color
catch_errors

# Bounded readiness probe shared by the update and rollback paths:
# the container is running and upstream's own entrypoint log shows
# the server up and listening on UDP port 15637 (the entrypoint
# itself only prints that line after its /proc/net/udp poll sees
# the game port). This proves the server process reached the
# listening state; it does not prove a player can join - that needs
# the game client, the Proxmox firewall and any router NAT forward,
# all documented operator steps, never faked here.
enshrouded_ready() {
  [[ "$(docker inspect -f '{{.State.Running}}' enshrouded-server 2>/dev/null)" == "true" ]] || return 1
  docker logs enshrouded-server 2>/dev/null | grep -q "Server is up and listening on UDP port 15637" || return 1
  return 0
}

enshrouded_wait_for_ready() {
  local deadline=$((SECONDS + 1200))
  while ((SECONDS < deadline)); do
    if enshrouded_ready; then
      return 0
    fi
    sleep 5
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/enshrouded/docker-compose.yml || ! -f /opt/enshrouded/VERSION || ! -s /opt/enshrouded/enshrouded.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_tag latest_version latest_digest
  current_version="$(cat /opt/enshrouded/VERSION)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/enshrouded/VERSION; refusing to update blind."
    exit 1
  }

  # Upstream publishes the wrapper image on Docker Hub as
  # sknnr/enshrouded-dedicated-server with proton-vX.Y.Z tags (the
  # GitHub repository is jsknnr/enshrouded-server; its v2.4.0 release
  # publishes the proton-v2.4.0 image tag). Resolve the newest such
  # tag together with its digest before touching the running
  # service; anything unparseable fails closed and leaves the
  # installed version running. The game payload itself is not part
  # of this pin: upstream's entrypoint re-runs SteamCMD app_update
  # 2278520 validate on every container start, so Keen Games server
  # updates land at container start inside the upstream image, not
  # silently through this updater.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/sknnr/enshrouded-dedicated-server/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^proton-v[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  latest_tag="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  latest_version="${latest_tag#proton-v}"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} (image proton-v${latest_version}) already installed; nothing to do. Note the upstream entrypoint still re-validates the game server via SteamCMD on every container start."
    exit 0
  fi

  # Never move to an older tag than the one installed (e.g. after a
  # manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin (the mode-0600 operator env file and
  # the named Docker volumes enshrouded-steamapps and
  # enshrouded-savegame are never touched by an update), then
  # recreates the previous deployment. Every start in the update
  # path is guarded through here: catch_errors sets errexit, so a
  # bare systemctl start failure would exit before any rollback ran
  # and leave the new pin recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/enshrouded/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/enshrouded/.env.pre-update is missing; it is kept for manual recovery - restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/enshrouded/.env.pre-update /opt/enshrouded/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/enshrouded/.env.pre-update failed; the backup is kept - restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose -p enshrouded --project-directory /opt/enshrouded -f /opt/enshrouded/docker-compose.yml up -d --remove-orphans; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/enshrouded/.env.pre-update - recreate it manually (docker compose up -d in /opt/enshrouded), then remove the backup."
      exit 1
    fi
    if ! systemctl start enshrouded >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/enshrouded/.env.pre-update - check journalctl -u enshrouded, then remove the backup once running."
      exit 1
    fi
    if ! enshrouded_wait_for_ready; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready; the pin backup is kept in /opt/enshrouded/.env.pre-update - check journalctl -u enshrouded -n 50 and docker logs enshrouded-server, verify the deployment, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/enshrouded/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did
  # not complete. Refuse to start a new update BEFORE backing up
  # .env, pulling or stopping anything: overwriting it would
  # destroy the retained previous pin. The operator resolves
  # recovery manually, verifies the deployment, removes the backup,
  # then re-runs this updater; the service state is left untouched.
  if [[ -f /opt/enshrouded/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery backup /opt/enshrouded/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the ${current_version} pin manually, verify the deployment is serving, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Push the new pin aside first, then pull the new image while the
  # old container is still running: a pull failure restores the pin
  # and leaves the live deployment untouched (nothing was stopped).
  cp /opt/enshrouded/.env /opt/enshrouded/.env.pre-update || {
    msg_error "Failed to back up /opt/enshrouded/.env; leaving the service unchanged."
    rm -f /opt/enshrouded/.env.pre-update
    exit 1
  }

  {
    printf 'ENSHROUDED_VERSION=%s\n' "$latest_version"
    printf 'ENSHROUDED_DIGEST=%s\n' "$latest_digest"
  } >/opt/enshrouded/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose -p enshrouded --project-directory /opt/enshrouded -f /opt/enshrouded/docker-compose.yml pull; then
    msg_error "Pull of ${APP} ${latest_version} failed; restoring the ${current_version} pin. The running deployment was never stopped."
    if cp /opt/enshrouded/.env.pre-update /opt/enshrouded/.env 2>/dev/null; then
      rm -f /opt/enshrouded/.env.pre-update
    else
      msg_error "Restoring the ${current_version} pin failed; the backup is kept in /opt/enshrouded/.env.pre-update - restore it manually."
    fi
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Stopping ${APP} Service"
  systemctl stop enshrouded
  msg_ok "Stopped ${APP} Service"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead
  # of exiting through catch_errors (errexit) with the new pin
  # recorded and the service stopped.
  systemctl start enshrouded || rollback

  if ! enshrouded_wait_for_ready; then
    msg_error "${APP} ${latest_version} did not pass the readiness probe (container running plus the upstream UDP-port log line; note the first start on a new image still re-validates the game server via SteamCMD inside the container)."
    rollback
  fi

  # Advance the version marker only now, after the verified start:
  # a failed update (rolled back above) must never leave VERSION
  # claiming the new version is installed.
  printf '%s\n' "${latest_version}" >/opt/enshrouded/VERSION
  rm -f /opt/enshrouded/.env.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/enshrouded/enshrouded.env (holds SERVER_PASSWORD when set, mode 0600) plus the enshrouded-savegame and enshrouded-steamapps Docker volumes before manual pin changes; see the Enshrouded Server catalogue entry."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
# Scheme-less on purpose (Sonar S5332): this is a UDP game server,
# not a web page, and a bare host:port keeps this banner free of any
# clear-text scheme literal. There is no HTTP UI to open.
echo -e "${INFO}${YW} Enshrouded game server - players connect to this container address on UDP port 15637 (plus Steam query UDP 27015) with the server password if one is set:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:15637/udp${CL}"
echo -e "${INFO}${YW} Reachability is an operator step, and loopback would be unjoinable: the server binds 0.0.0.0 inside the container (a 127.0.0.1 bind could never be joined by a player on another machine), so allow inbound UDP 15637 and 27015 to this container in the Proxmox firewall if one is enabled, and for internet play forward both UDP ports on your router to this container address. No firewall or NAT rule is created for you.${CL}"
echo -e "${INFO}${YW} Config (server name, optional password, max players; mode 0600, never printed): /opt/enshrouded/enshrouded.env - edit it inside the container and restart with systemctl restart enshrouded. An empty SERVER_PASSWORD means a public server (upstream behaviour), so set a strong password before any internet exposure.${CL}"
echo -e "${INFO}${YW} First start downloads the roughly 8 GB game server via SteamCMD inside the container (upstream re-validates it on every start), under GE-Proton/Wine; the image is amd64-only. The probe proves container-running plus the upstream listening log line - a real join needs the game client and the firewall/NAT steps above.${CL}"
echo -e "${INFO}${YW} Data: named volumes enshrouded-savegame (world saves) and enshrouded-steamapps (Steam install dir incl. steamapps cache and the depot files) survive image updates; never run docker compose down -v. Back up both volumes and the env file.${CL}"
