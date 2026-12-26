#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jsknnr/enshrouded-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Enshrouded dedicated server (Keen Games, Steam app 2278520), via the
# upstream Docker packaging from jsknnr/enshrouded-server (MIT wrapper
# around a proprietary Windows server binary; the wrapper license does
# not cover the game payload, which SteamCMD downloads at container
# start). There is no native Linux server binary to install here:
# the only official upstream artifact is the Windows
# enshrouded_server.exe from the Steam depot, so this installer
# deploys upstream's own compose shape inside Docker in the LXC,
# exactly as upstream documents:
#
#   image sknnr/enshrouded-dedicated-server (Docker Hub name for the
#   jsknnr/enshrouded-server wrapper), UDP 15637 game + UDP 27015
#   Steam query published on all host interfaces, SERVER_NAME /
#   SERVER_PASSWORD / SERVER_SLOTS / SERVER_IP from the environment,
#   persistent volume for the savegame directory.
#
# Adaptations from upstream container/compose.yaml at v2.4.0, each
# deliberate:
#   1. every image is pinned by tag AND digest (upstream compose
#      floats latest); the pin lives in .env (ENSHROUDED_VERSION /
#      ENSHROUDED_DIGEST) so the updater in ct/enshrouded.sh can
#      re-resolve, bump and restore it without editing compose;
#   2. operator values move from hardcoded upstream compose
#      environment lines (including its PleaseChangeMe placeholder
#      password) into the mode-0600 env file seeded below, passed
#      via env_file and never printed;
#   3. state uses two named volumes: enshrouded-savegame at the
#      upstream savegame path /home/steam/enshrouded/savegame, and
#      enshrouded-steamapps over the whole Steam install dir
#      /home/steam/enshrouded (which holds the steamapps cache and
#      the depot files at its root, enshrouded_server.exe included)
#      so the roughly 8 GB depot persists across image updates and
#      container recreations instead of re-downloading from scratch.
#      Mounting only the steamapps subdirectory would lose the exe
#      at the install root on recreate. The savegame volume is
#      nested inside the install-dir volume so world saves stay a
#      separate, independently backed-up volume;
#   4. json-file logging capped at 10m (the game logs to container
#      stdout), and the service name/container_name stay upstream's
#      enshrouded / enshrouded-server.
#
# Upstream behaviour this installer does not hide: the entrypoint
# runs SteamCMD (anonymous login, Windows platform, app_update
# 2278520 validate) on EVERY container start, then generates
# enshrouded_server.json from the env file with jq and launches the
# Windows exe under GE-Proton. First start therefore downloads the
# roughly 8 GB depot; later starts re-validate (and download Keen
# Games server updates when Steam offers them) before the server
# listens. The image runs as the steam user (10000:10000) and is
# amd64-only - there is no arm64 image to pin.
#
# Reachability, honestly: the server binds 0.0.0.0 inside the
# container and compose publishes both UDP ports on all interfaces.
# A loopback-only bind would be unjoinable (players run the game
# client on other machines), so this installer creates no Proxmox
# firewall rule and no router NAT: allowing inbound UDP 15637/27015
# to this container in the Proxmox firewall (when enabled) and
# forwarding both UDP ports from the router to this container for
# internet play are documented operator steps.
#
# Docker runs inside this unprivileged LXC (nesting/keyctl are
# enabled by ct/enshrouded.sh); no host Docker socket is passed
# through and the nested container is not privileged.
ENSHROUDED_VERSION="2.4.0"
ENSHROUDED_DIGEST="sha256:ff808e4c00a78ef82c659798f3dfaced53e908f44b978e802b4f8cff02cf7bba"
[[ "${ENSHROUDED_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Invalid pinned Enshrouded image digest constant: ${ENSHROUDED_DIGEST}"
  exit 1
}
ENSHROUDED_DIR="/opt/enshrouded"
ENSHROUDED_ENV_FILE="${ENSHROUDED_DIR}/enshrouded.env"
ENSHROUDED_READY_TIMEOUT_SECONDS="1800"

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal all over this script.
ENSHROUDED_EMPTY=""

# Operator-supplied values, presettable before container creation via
# the exported var_enshrouded_* variables from ct/enshrouded.sh (or
# directly as SERVER_NAME / SERVER_PASSWORD / SERVER_SLOTS in the
# attach environment). The password is optional upstream (empty
# means a public server) and is never generated, printed or logged;
# the name and slots fall back to the upstream defaults.
SERVER_NAME="${SERVER_NAME:-${var_enshrouded_server_name:-Enshrouded Containerized}}"
SERVER_PASSWORD="${SERVER_PASSWORD:-${var_enshrouded_server_password:-$ENSHROUDED_EMPTY}}"
SERVER_SLOTS="${SERVER_SLOTS:-${var_enshrouded_server_slots:-16}}"

# The pinned image is amd64-only (the proton-v2.4.0 manifest carries
# a single amd64/linux image). Refuse to proceed on any other
# architecture instead of failing obscurely at image pull time.
case "$(uname -m)" in
x86_64 | amd64)
  # Supported: the only architecture the upstream image publishes.
  ;;
*)
  msg_error "Enshrouded Server requires an amd64 (x86_64) host and container template: the upstream image sknnr/enshrouded-dedicated-server publishes no arm64 variant (found arch: $(uname -m))."
  exit 1
  ;;
esac

# Reject CR/LF in any value destined for the env file: a newline
# would split one setting into a forged second line. The password
# may contain spaces and shell metacharacters; it is written with
# printf %s and never echoed, logged or interpolated into a command.
enshrouded_reject_newline() {
  local name="$1" value="$2"
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    msg_error "Invalid ${name} value: contains a newline or carriage return; refusing to write the env file."
    return 1
  fi
  return 0
}

enshrouded_validate_preset() {
  enshrouded_reject_newline SERVER_NAME "$SERVER_NAME" || return 1
  enshrouded_reject_newline SERVER_PASSWORD "$SERVER_PASSWORD" || return 1
  if [[ "$SERVER_NAME" =~ ^[[:space:]]*$ ]]; then
    msg_error "Invalid SERVER_NAME value: must not be empty."
    return 1
  fi
  case "$SERVER_SLOTS" in
  *[!0-9]*)
    msg_error "Invalid SERVER_SLOTS value (expected a number 1-16 per upstream)."
    return 1
    ;;
  *)
    # All-digit slot count passes through; the range checks below
    # apply (empty string is caught by the -z test after the case,
    # since *[!0-9]* does not match an empty string).
    ;;
  esac
  if [[ -z "$SERVER_SLOTS" ]]; then
    msg_error "Invalid SERVER_SLOTS value (expected a number 1-16 per upstream)."
    return 1
  fi
  if ((10#$SERVER_SLOTS < 1 || 10#$SERVER_SLOTS > 16)); then
    msg_error "Invalid SERVER_SLOTS value (expected a number 1-16 per upstream)."
    return 1
  fi
  return 0
}

# Read one KEY from the operator env file. Callers pass only the
# fixed key names below; the returned value is compared, never printed.
enshrouded_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ENSHROUDED_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bounded readiness probe: container running AND the server reached
# its listening state - either upstream's own entrypoint log line
# (printed only after its /proc/net/udp poll sees UDP port 15637)
# or a live UDP socket for 15637/27015 inside this container. This
# proves the server process reached the listening state; it does
# not prove a player can join - that needs the game client plus the
# Proxmox firewall and router NAT steps documented above, never
# faked here.
enshrouded_ready() {
  [[ "$(docker inspect -f '{{.State.Running}}' enshrouded-server 2>/dev/null)" == "true" ]] || return 1
  if docker logs enshrouded-server 2>/dev/null | grep -q "Server is up and listening on UDP port 15637"; then
    return 0
  fi
  ss -H -uln 2>/dev/null | awk '{print $4}' | grep -qE ':(15637|27015)$'
}

if ! enshrouded_validate_preset; then
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Enshrouded Server ${ENSHROUDED_VERSION} (image proton-v${ENSHROUDED_VERSION})"
install -d -m 0755 "$ENSHROUDED_DIR"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/enshrouded.sh. It holds no secrets; the server
# password (when set) lives only in the separate mode-0600 env file.
{
  printf 'ENSHROUDED_VERSION=%s\n' "$ENSHROUDED_VERSION"
  printf 'ENSHROUDED_DIGEST=%s\n' "$ENSHROUDED_DIGEST"
} >"${ENSHROUDED_DIR}/.env"
chmod 0644 "${ENSHROUDED_DIR}/.env"

# Upstream compose shape with the documented adaptations (see the
# header): digest-pinned image, env_file for the operator values,
# both UDP ports published, and the two named volumes. Ports stay
# literal here on purpose - they are the ports the entrypoint and
# the published mapping must agree on (15637 game, 27015 Steam).
cat >"${ENSHROUDED_DIR}/docker-compose.yml" <<'EOF'
# Enshrouded dedicated server (upstream jsknnr/enshrouded-server
# v2.4.0 compose shape, with every image digest-pinned and the
# operator values moved to the mode-0600 env file - see the install
# script header). The image is amd64-only.
services:
  enshrouded:
    image: sknnr/enshrouded-dedicated-server:proton-v${ENSHROUDED_VERSION}@${ENSHROUDED_DIGEST}
    container_name: enshrouded-server
    restart: unless-stopped
    env_file:
      - ./enshrouded.env
    ports:
      # Game port and Steam query port, UDP only, published on all
      # interfaces: remote game clients are the product here, so a
      # loopback-only publish would be unjoinable. Allow inbound
      # UDP 15637/27015 in the Proxmox firewall and forward both on
      # the router for internet play (operator steps).
      - "15637:15637/udp"
      - "27015:27015/udp"
    volumes:
      # Steam install dir over /home/steam/enshrouded: holds the
      # steamapps cache and the depot files at its root, so the
      # roughly 8 GB game server persists across image updates
      # (the entrypoint still re-validates it via SteamCMD on every
      # start). The savegame volume nested inside it keeps world
      # saves as a separate, independently backed-up volume.
      - enshrouded-steamapps:/home/steam/enshrouded
      - enshrouded-savegame:/home/steam/enshrouded/savegame
    logging:
      driver: json-file
      options:
        max-size: "10m"

volumes:
  enshrouded-steamapps:
  enshrouded-savegame:
EOF
chmod 0644 "${ENSHROUDED_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing
# the embedded compose file above: an unpinned upstream latest tag
# must never be deployed by this installer. A line is pinned when
# it carries a literal sha256 digest or an interpolated DIGEST
# reference (that variable is written into .env from the validated
# constant above and by the updater in ct/enshrouded.sh).
unpinned_images="$(grep -E '^[[:space:]]+image:' "${ENSHROUDED_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Enshrouded Server ${ENSHROUDED_VERSION} configuration"

# Seed the operator env file once, at mode 0600 before any content
# is written, from the preset environment above. An existing file
# is never overwritten: reinstalls and updates keep the operator's
# server name, password and slot count. Values are written with
# printf %s so a password keeps its literal bytes, and are never
# printed here or in any log line.
if [[ ! -f "${ENSHROUDED_ENV_FILE}" ]]; then
  msg_info "Seeding Enshrouded Server configuration"
  install -m 0600 /dev/null "${ENSHROUDED_ENV_FILE}"
  {
    printf '# Enshrouded Server configuration (mode 0600). Holds\n'
    printf '# SERVER_PASSWORD when one is set: never commit, print\n'
    printf '# or share this file. Edit it inside the container,\n'
    printf '# then restart the service:\n'
    printf '#   systemctl restart enshrouded\n'
    printf '# Server display name (upstream default shown):\n'
    printf 'SERVER_NAME=%s\n' "$SERVER_NAME"
    printf '# Optional. Empty means a PUBLIC server anyone can join\n'
    printf '# (upstream behaviour and warning). Set a strong\n'
    printf '# password before any internet exposure. Note: the\n'
    printf '# entrypoint writes a non-empty password into the\n'
    printf '# persisted enshrouded_server.json in the steamapps\n'
    printf '# volume, so clearing this line later does not by\n'
    printf '# itself clear a password already written there.\n'
    printf 'SERVER_PASSWORD=%s\n' "$SERVER_PASSWORD"
    printf '# Max players, upstream allows 1-16:\n'
    printf 'SERVER_SLOTS=%s\n' "$SERVER_SLOTS"
    printf '# Fixed by the published compose ports below; changing\n'
    printf '# PORT also requires changing the compose mapping:\n'
    printf 'PORT=15637\n'
    printf 'STEAM_PORT=27015\n'
    printf '# Must stay 0.0.0.0: a loopback bind here is unjoinable\n'
    printf '# by any player on another machine.\n'
    printf 'SERVER_IP=0.0.0.0\n'
    printf '# Leave 0: this installer does not mount an external\n'
    printf '# config file, and external-config mode would fail.\n'
    printf 'EXTERNAL_CONFIG=0\n'
  } >"${ENSHROUDED_ENV_FILE}"
  chmod 0600 "${ENSHROUDED_ENV_FILE}"
  msg_ok "Seeded ${ENSHROUDED_ENV_FILE} (mode 0600)"
else
  chmod 0600 "${ENSHROUDED_ENV_FILE}"
  msg_info "Existing ${ENSHROUDED_ENV_FILE} preserved"
fi

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/enshrouded.service <<'EOF'
[Unit]
Description=Enshrouded dedicated server (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/enshrouded
ExecStart=/usr/bin/docker compose -p enshrouded --project-directory /opt/enshrouded -f /opt/enshrouded/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p enshrouded --project-directory /opt/enshrouded -f /opt/enshrouded/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/enshrouded.service
systemctl daemon-reload
systemctl enable -q enshrouded
msg_ok "Created Service"

# Render check before first pull: a compose file that does not
# render must fail here with the compose error, not as a mysterious
# runtime failure after the service was enabled.
msg_info "Rendering Docker Compose configuration"
cd "$ENSHROUDED_DIR" || exit 1
if ! $STD docker compose -p enshrouded --project-directory "$ENSHROUDED_DIR" -f "${ENSHROUDED_DIR}/docker-compose.yml" config --quiet; then
  msg_error "The generated ${ENSHROUDED_DIR}/docker-compose.yml does not render (docker compose config failed); refusing to pull or start."
  exit 1
fi
msg_ok "Docker Compose configuration renders"

msg_info "Pulling Enshrouded Server Docker Image"
$STD docker compose -p enshrouded --project-directory "$ENSHROUDED_DIR" -f "${ENSHROUDED_DIR}/docker-compose.yml" pull
msg_ok "Pulled Enshrouded Server Docker Image"

msg_info "Starting Enshrouded Server Service"
$STD systemctl restart enshrouded
msg_ok "Started Enshrouded Server Service"

# Bounded readiness probe: first start downloads the roughly 8 GB
# depot via SteamCMD inside the container before the server can
# listen, so the bound is generous (1800 seconds) and still finite.
msg_info "Waiting for Enshrouded Server readiness probe (first start downloads the game server via SteamCMD inside the container and can take a while)"
api_ready=0
deadline=$(($(date +%s) + ENSHROUDED_READY_TIMEOUT_SECONDS))
while (($(date +%s) < deadline)); do
  if enshrouded_ready; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Enshrouded Server did not pass the readiness probe within ${ENSHROUDED_READY_TIMEOUT_SECONDS} seconds (container running plus the upstream UDP-port log line or a live UDP socket). The container entrypoint downloads and validates the roughly 8 GB game server via SteamCMD on every start, so check whether that is still progressing: journalctl -u enshrouded -n 50 and docker logs enshrouded-server"
  exit 1
fi

# Version marker: written only after the verified probe above, so
# the /usr/bin/update path never mistakes a failed install for a
# working one. The update path advances it the same way, only
# after its own verified start.
printf '%s\n' "${ENSHROUDED_VERSION}" >"${ENSHROUDED_DIR}/VERSION"
chmod 0644 "${ENSHROUDED_DIR}/VERSION"
msg_ok "Enshrouded Server is ready (container running, listening on UDP 15637)"

# Operator-facing honesty, all without printing any secret: the
# password posture, the externally-owned firewall/NAT steps, and
# the SteamCMD-on-every-start behaviour of the upstream entrypoint.
if [[ -z "$(enshrouded_env_value SERVER_PASSWORD)" ]]; then
  msg_warn "SERVER_PASSWORD is empty in ${ENSHROUDED_ENV_FILE}: upstream treats this as a PUBLIC server anyone can join. Set a strong SERVER_PASSWORD in that file (mode 0600, never printed here) and run: systemctl restart enshrouded - before any internet exposure."
fi
msg_info "Next step for players: connect to this container address on UDP 15637 (Steam query UDP 27015) with the server password if one is set. Allow inbound UDP 15637/27015 to this container in the Proxmox firewall if one is enabled and forward both UDP ports on your router to this container for internet play; this installer creates no firewall or NAT rule. A loopback bind (SERVER_IP in the env file) would be unjoinable by any player on another machine."
msg_info "Note: upstream's entrypoint re-runs SteamCMD app_update 2278520 validate on every container start, so game server updates from Keen Games land at start inside the container (first start downloads roughly 8 GB) - the enshrouded-steamapps volume persists the depot and steamapps cache across image updates, and enshrouded-savegame holds world saves. Never use docker compose down -v; back up both volumes and ${ENSHROUDED_ENV_FILE} together."

motd_ssh
customize
cleanup_lxc
