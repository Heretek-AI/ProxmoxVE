#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenVoiceOS/ovos-docker | https://github.com/OpenVoiceOS/ovos-installer

# The VM build runs this script under virt-customize, whose /dev has no stdin
# or fd links, and the core helpers source through them.
[[ -e /dev/fd ]] || ln -s /proc/self/fd /dev/fd
[[ -e /dev/stdin ]] || ln -s /proc/self/fd/0 /dev/stdin
[[ -e /dev/stdout ]] || ln -s /proc/self/fd/1 /dev/stdout
[[ -e /dev/stderr ]] || ln -s /proc/self/fd/2 /dev/stderr
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

export DEBIAN_FRONTEND=noninteractive

# OpenVoiceOS, headless server profile only, inside a dedicated VM. Upstream
# ships the assistant as separate services (messagebus on the fixed port
# 8181, ovos-core, listener, audio, PHAL, one container per skill) through
# the interactive ovos-installer or the ovos-docker compose stack. The
# installer's own headless shape is its server scenario (containers method,
# profile server: messagebus + core + HiveMind hub + default skills, no
# listener/audio/PHAL/GUI services because a server has no audio hardware).
# This script reproduces exactly that fresh-install layout without the
# interactive wizard: Docker CE from the official apt repository (the same
# repository and package set upstream's Debian containers role uses), the
# pinned ovos-docker v2.2.0 compose files (server + skills), the installer's
# folder layout and .env shape, a minimal server mycroft.conf, and a
# first-boot systemd unit that runs the stack. Nothing here needs or claims
# a microphone, speaker, /dev/snd device or wake word; voice satellites with
# microphones connect to the HiveMind hub on port 5678.
#
# Why a first-boot unit: the VM image is customized offline under
# virt-customize, where no service manager or Docker daemon is running, so
# the stack cannot be pulled or started during the build. The unit is
# enabled here and pulls the pinned images on first boot, exactly like a
# package-installed service coming up on first boot.
if [[ "${ID:-}" == "" ]]; then
  . /etc/os-release
fi
if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != "12" ]]; then
  msg_error "OpenVoiceOS VM requires Debian 12 (bookworm); found ${ID:-unknown} ${VERSION_ID:-unknown}"
  exit 1
fi
case "$(dpkg --print-architecture)" in
amd64 | arm64) ;;
*)
  msg_error "OpenVoiceOS images are published for amd64 and arm64 only"
  exit 1
  ;;
esac

OVOS_DIR="/opt/openvoiceos"
COMPOSE_DIR="${OVOS_DIR}/compose"
# Pinned upstream release pieces. The compose files come from the
# ovos-docker v2.2.0 source tarball, verified against this SHA-256 (resolved
# live from the GitHub release archive when this script was written), and
# every image is pinned by stable-channel digest in the compose override
# below (digests resolved live from Docker Hub stable tags, 2026-12-15).
OVOS_DOCKER_VERSION="2.2.0"
OVOS_DOCKER_TARBALL_URL="https://github.com/OpenVoiceOS/ovos-docker/archive/refs/tags/v${OVOS_DOCKER_VERSION}.tar.gz"
OVOS_DOCKER_SHA256="90418f8bae3d4e38b703b08068c5830ab3e1023d647618dbfec6c9462948f5da"

msg_info "Installing Docker CE (official apt repository, as upstream's containers role does)"
$STD apt-get install -y ca-certificates curl gnupg tar
install -d /etc/apt/keyrings
DOCKER_GPG_KEY="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg -o "$DOCKER_GPG_KEY"
gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg "$DOCKER_GPG_KEY"
rm -f "$DOCKER_GPG_KEY"
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian bookworm stable\n' "$(dpkg --print-architecture)" >/etc/apt/sources.list.d/docker.list
$STD apt-get update
$STD apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
# Offline under virt-customize there is no service manager to start Docker;
# enabling is an offline filesystem operation and the daemon starts on
# first boot (the openvoiceos unit also Requires it).
systemctl enable docker 2>/dev/null || true
msg_ok "Installed Docker CE"

msg_info "Laying out the OVOS server folders under ${OVOS_DIR}"
# The containers run as uid/gid 1000 (the ovos and hivemind users inside the
# upstream images, and the installer's container runtime uid), so the bind
# mounted folders are owned by 1000:1000, mirroring the installer's layout.
mkdir -p \
  "${OVOS_DIR}/config/persona" \
  "${OVOS_DIR}/share" \
  "${OVOS_DIR}/tmp" \
  "${OVOS_DIR}/hivemind/config" \
  "${OVOS_DIR}/hivemind/share" \
  "${COMPOSE_DIR}"
chown -R 1000:1000 "${OVOS_DIR}/config" "${OVOS_DIR}/share" "${OVOS_DIR}/tmp" "${OVOS_DIR}/hivemind"
chmod 0755 "${OVOS_DIR}" "${COMPOSE_DIR}"
msg_ok "Created OVOS folders"

msg_info "Fetching pinned ovos-docker v${OVOS_DOCKER_VERSION} compose files"
OVOS_TARBALL="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$OVOS_DOCKER_TARBALL_URL" -o "$OVOS_TARBALL"
if ! printf '%s  %s\n' "$OVOS_DOCKER_SHA256" "$OVOS_TARBALL" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "ovos-docker v${OVOS_DOCKER_VERSION} tarball SHA-256 mismatch; refusing to use it"
  rm -f "$OVOS_TARBALL"
  exit 1
fi
tar -xzf "$OVOS_TARBALL" -C "$COMPOSE_DIR" --strip-components=2 \
  "ovos-docker-${OVOS_DOCKER_VERSION}/compose/docker-compose.server.yml" \
  "ovos-docker-${OVOS_DOCKER_VERSION}/compose/docker-compose.skills.yml"
rm -f "$OVOS_TARBALL"
if [[ ! -f "${COMPOSE_DIR}/docker-compose.server.yml" || ! -f "${COMPOSE_DIR}/docker-compose.skills.yml" ]]; then
  msg_error "Pinned tarball did not contain the expected server/skills compose files"
  exit 1
fi
msg_ok "Verified pinned ovos-docker v${OVOS_DOCKER_VERSION} compose files (SHA-256 checked)"

msg_info "Writing the image digest pins and compose environment"
# Every service in the server + skills files, pinned to the stable channel
# digest resolved live at authoring time. Bump deliberately: replace a
# digest only with the matching stable digest from Docker Hub, then restart
# openvoiceos inside the guest.
cat >"${COMPOSE_DIR}/docker-compose.override.yml" <<'EOF'
services:
  ovos_messagebus:
    image: docker.io/smartgic/ovos-messagebus:stable@sha256:eb3d16ace0fcaffcd815f1322f246d6332c8e68fa78cbd2c319f4ab7d5788983
  ovos_core:
    image: docker.io/smartgic/ovos-core:stable@sha256:f926df9cc3ea8255ccc8f1b2c045e8564038782619d15cfb986abeb7d2fb799c
  hivemind_listener:
    image: docker.io/smartgic/hivemind-listener:stable@sha256:71d86f8b8c36dd9d18281ea8e8f4064a1a7d8096188a7db529b330d34ee67d4e
  hivemind_cli:
    image: docker.io/smartgic/hivemind-cli:stable@sha256:cd6fb9bdb357b4473021a1be17a83565acdc3570d0a9dc40e64aeb60b82ee338
  ovos_skill_wikipedia:
    image: docker.io/smartgic/ovos-skill-wikipedia:stable@sha256:e0ba43538347bab9417dce7e438443e03ac73c5d043ca56e67f742f9beacc3f0
  ovos_skill_weather:
    image: docker.io/smartgic/ovos-skill-weather:stable@sha256:328ccbc0c98dc44ee08757175e386c01e0aa3a7ba8ebd1978dbb39e9a93765c8
  ovos_skill_volume:
    image: docker.io/smartgic/ovos-skill-volume:stable@sha256:858fee2f7331c645198d64b1bbff1e84887caa15367e59a8c1ac4a7cb3aba06c
  ovos_skill_date_time:
    image: docker.io/smartgic/ovos-skill-date-time:stable@sha256:5af9e7283533263372307b241dfb21057aedafd3455fb91346117adab4b80b98
  ovos_skill_personal:
    image: docker.io/smartgic/ovos-skill-personal:stable@sha256:494f73528c1bfcb299d02a59ef95b011fbbab5bcc6a1e18eefb4b57306a92e7c
  ovos_skill_fallback_unknown:
    image: docker.io/smartgic/ovos-skill-fallback-unknown:stable@sha256:b685c0d0b07e8d28d838e2505eecf5b5e457e7bd01646dfb12a31de96921c1c6
  ovos_skill_hello_world:
    image: docker.io/smartgic/ovos-skill-hello-world:stable@sha256:ef129c9df3a1eede3446572ca6dedca3b3f8250c305aba90bc43a690177d8239
  ovos_skill_alerts:
    image: docker.io/smartgic/ovos-skill-alerts:stable@sha256:4d0e6236c757cc813e8112fa9448286314dd4e69b093bb2aee9a0638e6135640
  ovos_skill_ggwave:
    image: docker.io/smartgic/ovos-skill-ggwave:stable@sha256:5bc9f5bde6f20dac123995a0ba40fcbf1a7ddc3a9996b667b43365e57ec9daa5
  ovos_skill_duckduckgo:
    image: docker.io/smartgic/ovos-skill-duckduckgo:stable@sha256:d378246e7089b779efa4fe7fa9f5eb68a11e58919d25c452f1c394a2ee203d87
  ovos_skill_wordnet:
    image: docker.io/smartgic/ovos-skill-wordnet:stable@sha256:2534a438670d25b56d63c75c76fc329b6813f238bb5c38c40599bcacd9415192
EOF
chmod 0644 "${COMPOSE_DIR}/docker-compose.override.yml"

# Timezone taken from the guest /etc/timezone and validated before it is
# written to .env; anything unexpected falls back to UTC rather than
# writing an arbitrary value.
OVOS_TZ="$(cat /etc/timezone 2>/dev/null || echo UTC)"
[[ "$OVOS_TZ" =~ ^[A-Za-z0-9_+\-/]+$ ]] || OVOS_TZ="UTC"

# The environment the upstream compose files interpolate. No secret belongs
# in this file: HiveMind satellite credentials are generated later by the
# hub container itself (add-client prints them inside the guest), and the
# hub identity/keys are generated by the hivemind containers on first start
# into the hivemind folders below. The installer's generated .env carries
# the same non-secret shape; pull policy stays at the pinned digests instead
# of re-pulling a moving channel tag on every start.
cat >"${COMPOSE_DIR}/.env" <<EOF
OVOS_USER=ovos
HIVEMIND_USER=hivemind
OVOS_CONFIG_FOLDER=${OVOS_DIR}/config
OVOS_PERSONA_FOLDER=${OVOS_DIR}/config/persona
OVOS_SHARE_FOLDER=${OVOS_DIR}/share
TMP_FOLDER=${OVOS_DIR}/tmp
HIVEMIND_CONFIG_FOLDER=${OVOS_DIR}/hivemind/config
HIVEMIND_SHARE_FOLDER=${OVOS_DIR}/hivemind/share
VERSION=stable
PULL_POLICY=if_not_present
TZ=${OVOS_TZ}
EOF
chmod 0644 "${COMPOSE_DIR}/.env"
msg_ok "Wrote digest pins and compose environment"

msg_info "Writing the server mycroft.conf"
# Minimal server-profile configuration equivalent to what the installer's
# containers method writes for this profile: stdout logging, the en-us
# language defaults everything else merges over, and the message bus
# websocket binding the containers method uses. Upstream writes this file
# with mode 0600 (it may later hold operator credentials such as LLM keys);
# keep that mode and the container runtime ownership. An existing file is
# never overwritten.
if [[ ! -e "${OVOS_DIR}/config/mycroft.conf" ]]; then
  cat >"${OVOS_DIR}/config/mycroft.conf" <<'EOF'
{
  "lang": "en-us",
  "logs": {
    "path": "stdout"
  },
  "websocket": {
    "host": "0.0.0.0",
    "max_msg_size": 25
  }
}
EOF
fi
chown 1000:1000 "${OVOS_DIR}/config/mycroft.conf"
chmod 0600 "${OVOS_DIR}/config/mycroft.conf"
msg_ok "Wrote mycroft.conf (mode 0600, uid/gid 1000)"

msg_info "Validating the pinned compose stack renders"
if ! $STD docker compose -p openvoiceos --project-directory "$COMPOSE_DIR" \
  -f "${COMPOSE_DIR}/docker-compose.server.yml" \
  -f "${COMPOSE_DIR}/docker-compose.skills.yml" \
  -f "${COMPOSE_DIR}/docker-compose.override.yml" config -q; then
  msg_error "The pinned compose stack does not render (docker compose config failed); refusing to enable it"
  exit 1
fi
msg_ok "Compose stack renders"

msg_info "Installing the first-boot openvoiceos systemd unit"
cat >/etc/systemd/system/openvoiceos.service <<'EOF'
[Unit]
Description=OpenVoiceOS headless server (pinned ovos-docker compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/openvoiceos/compose
ExecStart=/usr/bin/docker compose -p openvoiceos -f docker-compose.server.yml -f docker-compose.skills.yml -f docker-compose.override.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p openvoiceos -f docker-compose.server.yml -f docker-compose.skills.yml -f docker-compose.override.yml down
TimeoutStartSec=1800

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/openvoiceos.service
# Offline under virt-customize: enabling records the first-boot start
# without a running service manager.
systemctl enable openvoiceos.service 2>/dev/null || true
msg_ok "Installed openvoiceos.service (starts on first boot; first pull of the pinned images can take several minutes)"

if [[ "${DEPLOY_TARGET:-}" == "vm" ]]; then
  msg_info "Installing QEMU Guest Agent"
  $STD apt-get install -y qemu-guest-agent
  systemctl enable qemu-guest-agent 2>/dev/null || true
  msg_ok "Installed QEMU Guest Agent"
fi

# No service manager runs offline, so nothing is started here; docker and
# openvoiceos are enabled above and come up on first boot.
systemctl daemon-reload 2>/dev/null || true

motd_ssh
customize
cleanup_lxc
