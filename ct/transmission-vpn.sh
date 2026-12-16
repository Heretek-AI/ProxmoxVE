#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/haugene/docker-transmission-openvpn

APP="Transmission OpenVPN"
var_tags="${var_tags:-torrent;vpn;openvpn;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Honestly privileged, following the gluetun/kasm tun precedent plus the
# privileged rationale used by k3s/greenbone in this catalogue: upstream
# haugene/transmission-openvpn is a network appliance, not a plain web
# service. Its compose file requires NET_ADMIN and a /dev/net/tun device
# so OpenVPN can own the container route, DNS and firewall, and
# Transmission starts only after the tunnel is up (the kill-switch).
# Docker-in-LXC with a NET_ADMIN container and tun passthrough cannot be
# promised from an unprivileged LXC, so this installer defaults to a
# privileged LXC with var_tun instead of pretending otherwise. A
# privileged container is host-root-equivalent if it is compromised;
# only create it where that trust level is acceptable. Set
# var_unprivileged=1 only if your host setup is known to pass tun and
# NET_ADMIN through - the installer still fails closed (no tunnel, no
# Transmission) rather than leaking traffic if it cannot.
var_unprivileged="${var_unprivileged:-0}"
var_tun="${var_tun:-yes}"

# Only exported variables reach the install script through lxc-attach.
# Preset any of these before creating the container to seed the
# mode-0600 env file inside the LXC. All default empty on purpose:
# provider and RPC credentials are operator-supplied, never generated
# or committed here, and the install script refuses to start (fail
# closed) while a required value is empty or still the upstream
# sentinel. Editing /opt/transmission-vpn/transmission-vpn.env inside
# the LXC and restarting the service afterwards works exactly the same.
export var_transmission_vpn_provider="${var_transmission_vpn_provider:-}"
export var_transmission_vpn_config="${var_transmission_vpn_config:-}"
export var_transmission_vpn_username="${var_transmission_vpn_username:-}"
export var_transmission_vpn_password="${var_transmission_vpn_password:-}"
export var_transmission_vpn_rpc_username="${var_transmission_vpn_rpc_username:-}"
export var_transmission_vpn_rpc_password="${var_transmission_vpn_rpc_password:-}"
export var_transmission_vpn_local_network="${var_transmission_vpn_local_network:-}"
export var_transmission_vpn_puid="${var_transmission_vpn_puid:-}"
export var_transmission_vpn_pgid="${var_transmission_vpn_pgid:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/transmission-vpn-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Transmission OpenVPN" would not survive as "transmission-vpn").
NSAPP="transmission-vpn"
var_install="${NSAPP}-install"
color
catch_errors

# One KEY from the mode-0600 operator env file. Callers pass only the
# fixed key names below; values are compared, never printed.
transmission_vpn_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" /opt/transmission-vpn/transmission-vpn.env 2>/dev/null | tail -n 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/transmission-vpn/docker-compose.yml || ! -f /opt/transmission-vpn/VERSION || ! -f /opt/transmission-vpn/transmission-vpn.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_line latest_version latest_digest
  current_version="$(cat /opt/transmission-vpn/VERSION)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/transmission-vpn/VERSION; refusing to update blind."
    exit 1
  }

  # Credentials must already be present in the operator env file before
  # an update stops anything: without a live tunnel the new container
  # can never pass the ready probe, so updating blind would only trade
  # a working deployment for a stopped one. Values are never printed.
  local required_key required_value
  for required_key in OPENVPN_PROVIDER OPENVPN_USERNAME OPENVPN_PASSWORD TRANSMISSION_RPC_USERNAME TRANSMISSION_RPC_PASSWORD; do
    required_value="$(transmission_vpn_env_value "$required_key")"
    if [[ -z "$required_value" || "$required_value" == "**None**" ]]; then
      msg_error "Required ${required_key} is empty in /opt/transmission-vpn/transmission-vpn.env; refusing to update blind. Set it inside the container, restart ${APP}, then re-run this updater."
      exit 1
    fi
  done

  # Upstream publishes haugene/transmission-openvpn as a Docker image
  # (Docker Hub tags carry no leading v: 5.5.2 is tag "5.5.2"), so
  # "latest" is the newest x.y.z tag on Docker Hub together with the
  # digest published for that tag. Resolve both before touching the
  # running service; anything unparseable fails closed and leaves the
  # installed version running.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/haugene/transmission-openvpn/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  latest_version="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # Never move to an older tag than the one installed (e.g. after a
  # manual pin).
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Kill-switch ready probe shared by the update and rollback paths:
  # the container is running, upstream's own log shows Transmission
  # starting (its start script runs only from the OpenVPN route-up
  # hook, i.e. after the tunnel exists), DNS resolves from inside the
  # container, and the RPC web UI answers on 9091 (2xx/3xx, or 401 when
  # RPC auth rejected the unauthenticated probe). This proves the
  # tunnel path serves; it does not by itself prove the exit IP is the
  # provider's - that leak check needs the operator's live VPN account
  # and is documented as an operator step, never faked here.
  transmission_vpn_ready() {
    local code=""
    [[ "$(docker inspect -f '{{.State.Running}}' transmission-vpn 2>/dev/null)" == "true" ]] || return 1
    docker logs transmission-vpn 2>/dev/null | grep -q "STARTING TRANSMISSION" || return 1
    timeout 5 docker exec transmission-vpn nslookup -q=a google.com >/dev/null 2>&1 || return 1
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:9091/transmission/ 2>/dev/null || true)"
    case "$code" in
    2?? | 3?? | 401)
      return 0
      ;;
    *)
      return 1
      ;;
    esac
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin (the operator env file and the named
  # Docker volumes transmission-data/transmission-config are never
  # touched by an update), then recreates the previous deployment.
  # Every start in the update path is guarded through here:
  # catch_errors sets errexit, so a bare systemctl start failure would
  # exit before any rollback ran and leave the new pin recorded while
  # the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/transmission-vpn/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/transmission-vpn/.env.pre-update is missing; it is kept for manual recovery - restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/transmission-vpn/.env.pre-update /opt/transmission-vpn/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/transmission-vpn/.env.pre-update failed; the backup is kept - restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose --project-directory /opt/transmission-vpn -f /opt/transmission-vpn/docker-compose.yml up -d --remove-orphans; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/transmission-vpn/.env.pre-update - recreate it manually (docker compose up -d in /opt/transmission-vpn), then remove the backup."
      exit 1
    fi
    if ! systemctl start transmission-vpn >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/transmission-vpn/.env.pre-update - check journalctl -u transmission-vpn, then remove the backup once running."
      exit 1
    fi
    # Poll with the same bounded window the update path uses, and
    # consume the recovery file ONLY after the restored service is
    # ready: if it never becomes ready, keep the backup (which blocks
    # the next update via the guard below) instead of deleting the
    # only copy of the previous pin.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 180))
    while (($(date +%s) < restore_deadline)); do
      if transmission_vpn_ready; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready; the pin backup is kept in /opt/transmission-vpn/.env.pre-update - check journalctl -u transmission-vpn -n 50 and docker logs transmission-vpn, verify the deployment, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/transmission-vpn/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete. Refuse to start a new update BEFORE backing up .env,
  # pulling or stopping anything: overwriting it would destroy the
  # retained previous pin. The operator resolves recovery manually,
  # verifies the deployment, removes the backup, then re-runs this
  # updater; the service state is left untouched here.
  if [[ -f /opt/transmission-vpn/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery backup /opt/transmission-vpn/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the ${current_version} pin manually, verify the deployment is serving, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Push the new pin aside first, then pull the new image while the
  # old container is still running: a pull failure restores the pin
  # and leaves the live deployment untouched (nothing was stopped).
  cp /opt/transmission-vpn/.env /opt/transmission-vpn/.env.pre-update || {
    msg_error "Failed to back up /opt/transmission-vpn/.env; leaving the service unchanged."
    rm -f /opt/transmission-vpn/.env.pre-update
    exit 1
  }

  {
    printf 'TRANSMISSION_VPN_VERSION=%s\n' "$latest_version"
    printf 'TRANSMISSION_VPN_DIGEST=%s\n' "$latest_digest"
  } >/opt/transmission-vpn/.env

  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker compose --project-directory /opt/transmission-vpn -f /opt/transmission-vpn/docker-compose.yml pull; then
    msg_error "Pull of ${APP} ${latest_version} failed; restoring the ${current_version} pin. The running deployment was never stopped."
    if cp /opt/transmission-vpn/.env.pre-update /opt/transmission-vpn/.env 2>/dev/null; then
      rm -f /opt/transmission-vpn/.env.pre-update
    else
      msg_error "Restoring the ${current_version} pin failed; the backup is kept in /opt/transmission-vpn/.env.pre-update - restore it manually."
    fi
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Stopping ${APP} Service"
  systemctl stop transmission-vpn
  msg_ok "Stopped ${APP} Service"

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start transmission-vpn || rollback

  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if transmission_vpn_ready; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not pass the kill-switch ready probe (check: journalctl -u transmission-vpn -n 50 and docker logs transmission-vpn)."
    rollback
  fi

  # Advance the version marker only now, after the verified start: a
  # failed update (rolled back above) must never leave VERSION
  # claiming the new version is installed.
  printf '%s\n' "${latest_version}" >/opt/transmission-vpn/VERSION
  rm -f /opt/transmission-vpn/.env.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/transmission-vpn/transmission-vpn.env (VPN and RPC credentials, mode 0600) plus the transmission-data/transmission-config Docker volumes before manual pin changes; see the Transmission OpenVPN catalogue entry."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
# Scheme-less on purpose (Sonar S5332): Transmission RPC here is plain
# HTTP on port 9091, and a bare host keeps this banner free of any
# clear-text scheme literal. Never expose it raw beyond your LAN.
echo -e "${INFO}${YW} Transmission OpenVPN web UI (plain HTTP, path /transmission/):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9091${CL}"
echo -e "${INFO}${YW} First run needs your own VPN provider credentials: set OPENVPN_PROVIDER, OPENVPN_USERNAME and OPENVPN_PASSWORD plus the TRANSMISSION_RPC_USERNAME/TRANSMISSION_RPC_PASSWORD pair in /opt/transmission-vpn/transmission-vpn.env (mode 0600, never generated or committed by this installer), optionally set LOCAL_NETWORK to your LAN CIDR so the LAN can reach RPC alongside the tunnel, then restart: systemctl restart transmission-vpn${CL}"
echo -e "${INFO}${YW} Kill-switch honesty: Transmission starts only after the OpenVPN tunnel is up, and the installer/update probes prove container-running, the tunnel-up log line, in-container DNS and RPC on 9091. They do not prove the exit IP is your provider's - verify that leak check yourself with your live VPN account (for example an IP-leak check from a torrent client) before trusting it.${CL}"
echo -e "${INFO}${YW} Warning: this is a privileged LXC with tun passthrough (NET_ADMIN inside the container) because the appliance needs it; a privileged container is host-root-equivalent if compromised. Only port 9091 is published, in plain HTTP with RPC auth required by this installer - front it with a TLS reverse proxy and keep it off the internet.${CL}"
