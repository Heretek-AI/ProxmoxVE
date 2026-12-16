#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/haugene/docker-transmission-openvpn

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. haugene/transmission-openvpn is a
# Docker appliance (latest release v5.5.2 carries zero host assets):
# OpenVPN owns the container network namespace and Transmission starts
# only after the tunnel is up. A host-native or loopback packaging
# cannot provide that kill-switch and would leak peer traffic, so this
# installer deploys upstream's own compose shape inside Docker in the
# LXC, following upstream's quick-start at v5.5.2:
#
#   cap_add NET_ADMIN, devices /dev/net/tun, publish 9091, volumes for
#   /data and /config, OPENVPN_PROVIDER/OPENVPN_CONFIG credentials and
#   LOCAL_NETWORK from the environment, json-file logging max-size 10m.
#
# Verified against upstream at v5.5.2: its shipped docker-compose.yml
# deploys exactly one image (haugene/transmission-openvpn); the
# haugene/transmission-base:4.1.3-ubuntu26.04 pin is a Dockerfile
# build-time base already baked into the published image, not a second
# compose service, so no second pin is needed or recorded here.
#
# LXC privilege, honestly: the ct script defaults to a privileged LXC
# with tun passthrough (var_tun, the gluetun precedent) because
# Docker-in-LXC plus a NET_ADMIN/tun container cannot be promised from
# an unprivileged LXC. A privileged container is host-root-equivalent
# if compromised - see the catalogue notes. Inside this LXC the nested
# container itself gets only NET_ADMIN and /dev/net/tun (upstream's
# requirement), never a privileged container or the host Docker socket.
#
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the Docker Hub manifest digest for tag 5.5.2 (Docker Hub
# tags carry no leading v; re-verify against
# https://hub.docker.com/v2/repositories/haugene/transmission-openvpn/tags/5.5.2
# before bumping).
TRANSMISSION_VPN_VERSION="5.5.2"
TRANSMISSION_VPN_DIGEST="sha256:845fe4f75bb723919dd72363fae3bb7a2a89b6cb6f807c3b0c4073ebfdd42293"
TRANSMISSION_VPN_DIR="/opt/transmission-vpn"
TRANSMISSION_VPN_ENV_FILE="${TRANSMISSION_VPN_DIR}/transmission-vpn.env"

# Operator-supplied values, presettable before container creation via
# the exported var_transmission_vpn_* variables from ct/transmission-vpn.sh
# (or directly as OPENVPN_*/TRANSMISSION_RPC_*/LOCAL_NETWORK/PUID/PGID/TZ
# in the attach environment). Credentials are never generated here and
# never printed; empty required values are refused below (fail closed).
OPENVPN_PROVIDER="${OPENVPN_PROVIDER:-${var_transmission_vpn_provider:-}}"
OPENVPN_CONFIG="${OPENVPN_CONFIG:-${var_transmission_vpn_config:-}}"
OPENVPN_USERNAME="${OPENVPN_USERNAME:-${var_transmission_vpn_username:-}}"
OPENVPN_PASSWORD="${OPENVPN_PASSWORD:-${var_transmission_vpn_password:-}}"
TRANSMISSION_RPC_USERNAME="${TRANSMISSION_RPC_USERNAME:-${var_transmission_vpn_rpc_username:-}}"
TRANSMISSION_RPC_PASSWORD="${TRANSMISSION_RPC_PASSWORD:-${var_transmission_vpn_rpc_password:-}}"
LOCAL_NETWORK="${LOCAL_NETWORK:-${var_transmission_vpn_local_network:-}}"
PUID="${PUID:-${var_transmission_vpn_puid:-1000}}"
PGID="${PGID:-${var_transmission_vpn_pgid:-1000}}"
TZ="${TZ:-${var_timezone:-UTC}}"

# Reject CR/LF in any value destined for the env file: a newline would
# split one setting into a forged second line. Passwords may contain
# spaces and shell metacharacters; they are written with printf %s and
# compared from the file, never echoed, logged or interpolated.
transmission_vpn_reject_newline() {
  local name="$1" value="$2"
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    msg_error "Invalid ${name} value: contains a newline or carriage return; refusing to write the env file."
    return 1
  fi
  return 0
}

transmission_vpn_validate_preset() {
  local octet
  transmission_vpn_reject_newline OPENVPN_PROVIDER "$OPENVPN_PROVIDER" || return 1
  transmission_vpn_reject_newline OPENVPN_CONFIG "$OPENVPN_CONFIG" || return 1
  transmission_vpn_reject_newline OPENVPN_USERNAME "$OPENVPN_USERNAME" || return 1
  transmission_vpn_reject_newline OPENVPN_PASSWORD "$OPENVPN_PASSWORD" || return 1
  transmission_vpn_reject_newline TRANSMISSION_RPC_USERNAME "$TRANSMISSION_RPC_USERNAME" || return 1
  transmission_vpn_reject_newline TRANSMISSION_RPC_PASSWORD "$TRANSMISSION_RPC_PASSWORD" || return 1
  transmission_vpn_reject_newline LOCAL_NETWORK "$LOCAL_NETWORK" || return 1
  transmission_vpn_reject_newline TZ "$TZ" || return 1
  if [[ -n "$OPENVPN_PROVIDER" && ! "$OPENVPN_PROVIDER" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
    msg_error "Invalid OPENVPN_PROVIDER value (expected a provider name such as PIA or ProtonVPN)."
    return 1
  fi
  if [[ -n "$OPENVPN_CONFIG" && (! "$OPENVPN_CONFIG" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ || "$OPENVPN_CONFIG" == *".."*) ]]; then
    msg_error "Invalid OPENVPN_CONFIG value (expected a plain config name inside the provider folder)."
    return 1
  fi
  if [[ "$OPENVPN_USERNAME" =~ [[:space:]] || "$TRANSMISSION_RPC_USERNAME" =~ [[:space:]] ]]; then
    msg_error "Usernames must not contain whitespace."
    return 1
  fi
  if [[ -n "$LOCAL_NETWORK" ]]; then
    if [[ ! "$LOCAL_NETWORK" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; then
      msg_error "Invalid LOCAL_NETWORK value (expected an IPv4 CIDR such as 192.168.1.0/24)."
      return 1
    fi
    local ip_part="${LOCAL_NETWORK%%/*}"
    local -a octets=()
    local old_ifs="$IFS"
    IFS='.'
    read -r -a octets <<<"$ip_part"
    IFS="$old_ifs"
    for octet in "${octets[@]}"; do
      if ((10#$octet > 255)); then
        msg_error "Invalid LOCAL_NETWORK value (expected an IPv4 CIDR such as 192.168.1.0/24)."
        return 1
      fi
    done
  fi
  if [[ ! "$PUID" =~ ^[0-9]+$ ]] || ((10#$PUID > 65535)); then
    msg_error "Invalid PUID value (expected a number 0-65535)."
    return 1
  fi
  if [[ ! "$PGID" =~ ^[0-9]+$ ]] || ((10#$PGID > 65535)); then
    msg_error "Invalid PGID value (expected a number 0-65535)."
    return 1
  fi
  if [[ ! "$TZ" =~ ^[A-Za-z0-9_./+-]+$ || "$TZ" == *".."* ]]; then
    msg_error "Invalid TZ value."
    return 1
  fi
  return 0
}

# Read one KEY from the operator env file. Callers pass only the fixed
# key names below; the returned value is compared, never printed.
transmission_vpn_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$TRANSMISSION_VPN_ENV_FILE" 2>/dev/null | tail -n 1
}

# Kill-switch ready probe: container running, upstream's own log shows
# Transmission starting (its start script runs only from the OpenVPN
# route-up hook, i.e. after the tunnel exists), DNS resolves from
# inside the container, and RPC answers on 9091 (2xx/3xx, or 401 when
# RPC auth rejected the unauthenticated probe). This proves the tunnel
# path serves; it does not prove the exit IP is the provider's - that
# leak check needs the operator's live VPN account and is documented
# as an operator step, never faked here.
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

if ! transmission_vpn_validate_preset; then
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Transmission OpenVPN ${TRANSMISSION_VPN_VERSION}"
install -d -m 0755 "$TRANSMISSION_VPN_DIR"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/transmission-vpn.sh. It holds no secrets; the VPN
# and RPC credentials live in the separate mode-0600 env file below.
{
  printf 'TRANSMISSION_VPN_VERSION=%s\n' "$TRANSMISSION_VPN_VERSION"
  printf 'TRANSMISSION_VPN_DIGEST=%s\n' "$TRANSMISSION_VPN_DIGEST"
} >"${TRANSMISSION_VPN_DIR}/.env"
chmod 0644 "${TRANSMISSION_VPN_DIR}/.env"

# Only port 9091 is published (Transmission RPC/web UI on the LAN).
# Privoxy (8118 upstream) stays disabled and unpublished: publishing a
# proxy other hosts route through the tunnel is a separate operator
# decision, not part of this installer's surface. Named volumes keep
# downloads (/data) and Transmission home (/config) persistent across
# image updates and compose recreations; never use compose down -v.
cat >"${TRANSMISSION_VPN_DIR}/docker-compose.yml" <<'EOF'
services:
  transmission-vpn:
    image: haugene/transmission-openvpn:${TRANSMISSION_VPN_VERSION}@${TRANSMISSION_VPN_DIGEST}
    container_name: transmission-vpn
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun
    env_file:
      - ./transmission-vpn.env
    ports:
      - "9091:9091"
    volumes:
      - transmission-data:/data
      - transmission-config:/config
    logging:
      driver: json-file
      options:
        max-size: "10m"

volumes:
  transmission-data:
  transmission-config:
EOF
chmod 0644 "${TRANSMISSION_VPN_DIR}/docker-compose.yml"
msg_ok "Installed Transmission OpenVPN ${TRANSMISSION_VPN_VERSION}"

# Seed the operator env file once, at mode 0600 before any content is
# written, from the preset environment above (empty where the operator
# supplied nothing). An existing file is never overwritten: reinstalls
# and updates keep the operator's credentials and settings. Values are
# written with printf %s so passwords keep their literal bytes.
if [[ ! -f "${TRANSMISSION_VPN_ENV_FILE}" ]]; then
  msg_info "Seeding Transmission OpenVPN configuration"
  install -m 0600 /dev/null "${TRANSMISSION_VPN_ENV_FILE}"
  {
    printf '# Transmission OpenVPN configuration (mode 0600). Holds VPN and\n'
    printf '# RPC credentials: never commit, print or share this file. Edit\n'
    printf '# it inside the container, then restart the service:\n'
    printf '#   systemctl restart transmission-vpn\n'
    printf '# Required before the first successful start (the installer\n'
    printf '# refuses empty values and fails closed - no tunnel means\n'
    printf '# Transmission never starts, so nothing can leak):\n'
    printf 'OPENVPN_PROVIDER=%s\n' "$OPENVPN_PROVIDER"
    printf '# Optional for providers that need a named config, e.g. PIA:\n'
    printf 'OPENVPN_CONFIG=%s\n' "$OPENVPN_CONFIG"
    printf 'OPENVPN_USERNAME=%s\n' "$OPENVPN_USERNAME"
    printf 'OPENVPN_PASSWORD=%s\n' "$OPENVPN_PASSWORD"
    printf '# Transmission RPC credentials (required pair; RPC on the LAN\n'
    printf '# port 9091 is plain HTTP, so this pair is the only gate):\n'
    printf 'TRANSMISSION_RPC_USERNAME=%s\n' "$TRANSMISSION_RPC_USERNAME"
    printf 'TRANSMISSION_RPC_PASSWORD=%s\n' "$TRANSMISSION_RPC_PASSWORD"
    printf '# Your LAN CIDR, e.g. 192.168.1.0/24, so LAN clients can reach\n'
    printf '# RPC alongside the tunnel. Empty leaves upstream behaviour.\n'
    printf 'LOCAL_NETWORK=%s\n' "$LOCAL_NETWORK"
    printf 'PUID=%s\n' "$PUID"
    printf 'PGID=%s\n' "$PGID"
    printf 'TZ=%s\n' "$TZ"
    printf '# Optional, left unset by default (upstream stock web UI):\n'
    printf '# TRANSMISSION_WEB_UI=combustion\n'
    printf '# Other bundled choices: kettu, transmission-web-control,\n'
    printf '# flood-for-transmission, shift, transmissionic. Setting\n'
    printf '# TRANSMISSION_WEB_UI overrides TRANSMISSION_WEB_HOME upstream.\n'
    printf '# OPENVPN_OPTS=--inactive 3600 --ping 10 --ping-exit 60\n'
    printf '# WEBPROXY_ENABLED=false (default; Privoxy 8118 is not published)\n'
  } >"${TRANSMISSION_VPN_ENV_FILE}"
  chmod 0600 "${TRANSMISSION_VPN_ENV_FILE}"
  msg_ok "Seeded ${TRANSMISSION_VPN_ENV_FILE} (mode 0600)"
else
  chmod 0600 "${TRANSMISSION_VPN_ENV_FILE}"
  msg_info "Existing ${TRANSMISSION_VPN_ENV_FILE} preserved"
fi

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/transmission-vpn.service <<'EOF'
[Unit]
Description=Transmission OpenVPN (Docker Compose stack, VPN kill-switch appliance)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/transmission-vpn
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/transmission-vpn.service
systemctl daemon-reload
systemctl enable -q transmission-vpn
msg_ok "Created Service"

# Fail closed on missing operator credentials: upstream defaults the
# provider identity to its sentinel and will never bring the tunnel
# up, and this installer refuses to declare success (or to fake a
# probe) without them. The service unit is already created and
# enabled above, so setting the values in the env file and running
# systemctl restart transmission-vpn is all that remains; if the
# container does start with empty credentials it stays tunnel-less and
# Transmission never starts (no leak). Values are never printed.
missing_required=""
for required_key in OPENVPN_PROVIDER OPENVPN_USERNAME OPENVPN_PASSWORD TRANSMISSION_RPC_USERNAME TRANSMISSION_RPC_PASSWORD; do
  required_value="$(transmission_vpn_env_value "$required_key")"
  if [[ -z "$required_value" || "$required_value" == "**None**" ]]; then
    missing_required="${missing_required} ${required_key}"
  fi
done
if [[ -n "$missing_required" ]]; then
  msg_error "Refusing to start: required operator value(s) missing in ${TRANSMISSION_VPN_ENV_FILE}:${missing_required}. Set them inside the container (mode 0600 file; credentials are operator-supplied, never generated), then run: systemctl restart transmission-vpn"
  exit 1
fi

# Render check before first pull: a compose file that does not render
# must fail here with the compose error, not as a mysterious runtime
# failure after the service was enabled.
msg_info "Rendering Docker Compose configuration"
cd "$TRANSMISSION_VPN_DIR" || exit 1
if ! $STD docker compose config --quiet; then
  msg_error "The generated ${TRANSMISSION_VPN_DIR}/docker-compose.yml does not render (docker compose config failed); refusing to pull or start."
  exit 1
fi
msg_ok "Docker Compose configuration renders"

msg_info "Pulling Transmission OpenVPN Docker Image"
$STD docker compose pull
msg_ok "Pulled Transmission OpenVPN Docker Image"

msg_info "Starting Transmission OpenVPN Service"
$STD systemctl restart transmission-vpn
msg_ok "Started Transmission OpenVPN Service"

msg_info "Waiting for Transmission OpenVPN kill-switch probe"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if transmission_vpn_ready; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Transmission OpenVPN did not pass the kill-switch probe within 180 seconds (container running, tunnel-up log, in-container DNS, RPC on 9091). Check: journalctl -u transmission-vpn -n 50 and docker logs transmission-vpn. Verify the exit IP yourself with your VPN account before trusting downloads."
  exit 1
fi

# Version marker: written only after the verified probe above, so the
# /usr/bin/update path never mistakes a failed install for a working
# one. The update path advances it the same way, only after its own
# verified start.
printf '%s\n' "${TRANSMISSION_VPN_VERSION}" >"${TRANSMISSION_VPN_DIR}/VERSION"
chmod 0644 "${TRANSMISSION_VPN_DIR}/VERSION"
msg_ok "Transmission OpenVPN is ready (tunnel up, RPC answering on 9091)"

motd_ssh
customize
cleanup_lxc
