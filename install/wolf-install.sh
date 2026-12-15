#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/games-on-whales/wolf

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Wolf is published by upstream only as the
# ghcr.io/games-on-whales/wolf container image, deployed through
# Docker with network_mode: host. The container in turn creates one
# further container per launched app (Steam, Firefox, emulators)
# through the Docker socket it is given, binds /dev and /run/udev so
# it can use GPU render nodes and create virtual gamepads through
# /dev/uinput and /dev/uhid, and keeps all state (config.toml, the
# generated TLS key/cert, pairing data and per-app profile_data) in
# the host /etc/wolf tree it is mounted at (re-verified 2026-12-15
# against the upstream quickstart Docker and Proxmox LXC sections
# and by inspecting the pinned image: it exposes exactly the
# Moonlight ports 47984/tcp, 47989/tcp, 47999/udp, 48010/tcp,
# 48100/udp and 48200/udp). This installer deploys that same single
# service with Docker Compose inside a privileged LXC — network_mode:
# host then means the LXC's own network namespace, not the Proxmox
# host's — with the image pinned by digest, persistent state under
# /etc/wolf, the Compose project under /opt/wolf, and the pin in a
# mode-0600 .env. Upstream states Wolf inside an LXC is only
# possible in a privileged container, which is what ct/wolf.sh
# provisions (plus nesting and keyctl for the nested Docker daemon).
WOLF_DIR="/opt/wolf"
WOLF_STATE_DIR="/etc/wolf"
# Pinned to the current upstream stable image digest (the stable tag
# index digest, re-verified live against GHCR when this installer was
# written). Upstream GHCR carries only the floating stable and beta
# tags: the monthly GH release tags (v2026.12 at the time of writing)
# publish no release assets and resolve to no GHCR manifest, so the
# stable tag's digest is the only pinnable release artifact.
# Re-verify the digest against
# https://ghcr.io/v2/games-on-whales/wolf/manifests/stable before
# bumping.
WOLF_PINNED_TAG="stable"
WOLF_PINNED_DIGEST="sha256:1e90e85a0527ea399e239efc9a1331d7fd702045c8540ec8cf0c816fdf090aa8"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq
msg_ok "Installed Dependencies"

# --- Wolf image channel ------------------------------------------------------
# Empty var_wolf_version installs the pinned stable digest above.
# The only other live upstream channel is beta; any other value is
# refused because its digest cannot be resolved (the monthly
# vYYYY.MM release tags have no GHCR manifest, verified live). A
# beta override resolves its GHCR digest live at install time; it
# cannot be pre-verified against a recorded digest the way the pin
# is, and says so.
WOLF_TAG="${var_wolf_version:-${WOLF_PINNED_TAG}}"
if [[ "${WOLF_TAG}" != "stable" && "${WOLF_TAG}" != "beta" ]]; then
  msg_error "Invalid var_wolf_version: ${WOLF_TAG} (expected the stable or beta channel; monthly vYYYY.MM release tags carry no GHCR image)"
  exit 1
fi

resolve_wolf_digest() {
  local tag="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:games-on-whales/wolf:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/games-on-whales/wolf/manifests/${tag}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${WOLF_TAG}" == "beta" ]]; then
  msg_warn "var_wolf_version=beta overrides the pinned stable Wolf image; resolving the beta digest live from GHCR (no recorded digest exists for it)"
  WOLF_DIGEST="$(resolve_wolf_digest beta)" || {
    msg_error "Could not resolve the GHCR digest for Wolf beta; refusing to install unpinned"
    exit 1
  }
else
  WOLF_DIGEST="${WOLF_PINNED_DIGEST}"
fi

# --- Wolf render node --------------------------------------------------------
# Wolf's startup defaults WOLF_RENDER_NODE to /dev/dri/renderD128
# when the variable is unset. Override at create time with
# var_wolf_render_node=/dev/dri/renderD<n> on multi-GPU hosts where
# the encoding GPU is not the first render node. An empty value
# leaves the line out of .env entirely so Wolf's own default applies
# instead of an empty string being passed to the container.
WOLF_RENDER_NODE="${var_wolf_render_node:-}"
if [[ -n "${WOLF_RENDER_NODE}" && ! "${WOLF_RENDER_NODE}" =~ ^/dev/dri/renderD[0-9]+$ ]]; then
  msg_error "Invalid var_wolf_render_node: ${WOLF_RENDER_NODE} (expected a render node path such as /dev/dri/renderD128)"
  exit 1
fi

# GPU/input passthrough is configured on the Proxmox host, not here:
# this script runs inside the just-created LXC and cannot edit the
# host's /etc/pve/lxc/<ctid>.conf before the container exists. The
# operator adds the device mappings (see the frontend notes) and
# reboots; the wolf service below is enabled either way and starts
# on boot once the devices are present. Missing devices therefore
# produce a loud warning and a pending start, not a silent success —
# but devices genuinely present with a failing container is a hard
# install error further below.
wolf_devices_missing=0
for wolf_device in /dev/dri /dev/uinput /dev/uhid; do
  if [[ ! -e "${wolf_device}" ]]; then
    wolf_devices_missing=1
  fi
done
if [[ "${wolf_devices_missing}" == "1" ]]; then
  msg_warn "GPU/input devices are not visible inside this container yet (/dev/dri, /dev/uinput and/or /dev/uhid missing). Wolf needs them passed through from the Proxmox host: add the mappings listed in the Wolf frontend notes to this container's /etc/pve/lxc/<ctid>.conf on the host, install upstream's 85-wolf.rules on the host (a copy this installer saves to /opt/wolf/85-wolf.rules), then pct reboot <ctid>. The wolf service is enabled and will start on boot once the devices exist."
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Wolf ${WOLF_TAG}"

install -d -m 0755 "${WOLF_DIR}" "${WOLF_STATE_DIR}" "${WOLF_STATE_DIR}/cfg"

# The image pin (and the optional render node), consumed by Compose
# interpolation and moved by the update path (wolf-update). This
# file is mode 0600 root:root like every generated .env in this
# repository. Wolf's own generated TLS private key
# (/etc/wolf/cfg/key.pem, created by Wolf on first start when
# absent) is tightened to 0600 after first start below; losing it
# invalidates already-paired Moonlight clients.
{
  printf 'WOLF_TAG=%s\n' "${WOLF_TAG}"
  printf 'WOLF_DIGEST=%s\n' "${WOLF_DIGEST}"
  if [[ -n "${WOLF_RENDER_NODE}" ]]; then
    printf 'WOLF_RENDER_NODE=%s\n' "${WOLF_RENDER_NODE}"
  fi
} >"${WOLF_DIR}/.env"
chmod 0600 "${WOLF_DIR}/.env"

# Upstream's Docker Compose service (quickstart, Intel/AMD tab),
# with the image tag replaced by the .env pin: the Docker socket of
# the daemon running inside this LXC (never the Proxmox host's)
# passed rw so Wolf can create app containers, /dev and /run/udev
# bind-mounted rw, the input device cgroup rule upstream requires,
# and host networking so Wolf binds the Moonlight ports directly in
# this container's network namespace (no port publishing; the LXC
# address is the streaming address). Two interpolation points let
# the operator follow upstream's Proxmox LXC variant without editing
# this file: WOLF_DEV_DIR and WOLF_UDEV_DIR default to /dev and
# /run/udev and can be pointed at /mnt/dev and /mnt/udev in .env when
# the host mounts those trees there per upstream's LXC instructions.
# The wolf container itself is deliberately not privileged in
# Compose: upstream runs it with device access and the socket, and
# the socket mount already grants control of the in-LXC Docker
# daemon — note that plainly before exposing this LXC to anyone.
cat >"${WOLF_DIR}/docker-compose.yml" <<'EOF'
services:
  wolf:
    image: ghcr.io/games-on-whales/wolf:${WOLF_TAG}@${WOLF_DIGEST}
    container_name: wolf
    network_mode: host
    restart: unless-stopped
    environment:
      WOLF_RENDER_NODE: ${WOLF_RENDER_NODE:-/dev/dri/renderD128}
    volumes:
      - /etc/wolf:/etc/wolf:rw
      - /var/run/docker.sock:/var/run/docker.sock:rw
      - ${WOLF_DEV_DIR:-/dev}:/dev:rw
      - ${WOLF_UDEV_DIR:-/run/udev}:/run/udev:rw
    devices:
      - /dev/dri:/dev/dri
      - /dev/uinput:/dev/uinput
      - /dev/uhid:/dev/uhid
    device_cgroup_rules:
      - 'c 13:* rmw'
    # NVIDIA (manual upstream variant): uncommenting alone is not
    # enough — also follow upstream's Nvidia manual steps (build the
    # gow/nvidia-driver image for the host driver version, populate
    # the nvidia-driver-vol volume, load nvidia_drm with modeset=1,
    # and pass the /dev/nvidia* nodes through the LXC config), then
    # add the devices and the driver volume, e.g.:
    # devices:
    #   - /dev/nvidia-uvm
    #   - /dev/nvidia-uvm-tools
    #   - /dev/nvidia-caps/nvidia-cap1
    #   - /dev/nvidia-caps/nvidia-cap2
    #   - /dev/nvidiactl
    #   - /dev/nvidia0
    #   - /dev/nvidia-modeset
    # volumes (extra): nvidia-driver-vol:/usr/nvidia:rw, with a
    # top-level "volumes: nvidia-driver-vol: external: true" and the
    # environment NVIDIA_DRIVER_VOLUME_NAME=nvidia-driver-vol. The
    # /dev bind above already carries the nodes inside the LXC.
EOF
chmod 0644 "${WOLF_DIR}/docker-compose.yml"
msg_ok "Installed Wolf ${WOLF_TAG} configuration"

# Upstream's host udev rules, saved verbatim (source: the
# 85-wolf.rules file in games-on-whales/wolf) as a reference copy.
# They belong on the Proxmox HOST, not here: the virtual gamepads
# Wolf creates through /dev/uinput appear as devices in the host
# kernel, and the rules grant the input group access to
# /dev/uinput and /dev/uhid while keeping Wolf's virtual
# controllers off the host's active seat. This installer cannot and
# does not apply host rules from inside the LXC.
cat >"${WOLF_DIR}/85-wolf.rules" <<'EOF'
# Allows Wolf to access /dev/uinput (needed to create the virtual gamepad)
KERNEL=="uinput", SUBSYSTEM=="misc", MODE="0660", GROUP="input", OPTIONS+="static_node=uinput", TAG+="uaccess"

# Allows Wolf to access /dev/uhid (needed for DualSense emulation)
KERNEL=="uhid", MODE="0660", GROUP="input", TAG+="uaccess"

# Wolf virtual controllers: the gamepads (Xbox / DualSense / Nintendo), the
# DualSense's "Touchpad" and "Motion Sensors" child input devices, and the
# DualSense /dev/hidraw* node. Without these rules on the host, logind
# grants the host's active-seat desktop user an ACL (uaccess) on them, so
# the streamed controller also drives the host desktop.
SUBSYSTEM=="input",  ATTR{name}=="Wolf *virtual*",  MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
SUBSYSTEMS=="input", ATTRS{name}=="Wolf *virtual*", MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
KERNEL=="hidraw*",   ATTRS{uevent}=="*HID_NAME=Wolf *virtual*", MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
EOF
chmod 0644 "${WOLF_DIR}/85-wolf.rules"

msg_info "Creating Wolf Updater"
# wolf-update is the one path install and /usr/bin/update share: it
# resolves the target Wolf channel digest, pulls the new image
# before stopping anything, moves only the WOLF_TAG/WOLF_DIGEST pin
# in /opt/wolf/.env, restarts the stack and verifies the
# web/pairing port (47989) answers. A failed pull leaves the running
# image and pin untouched; a failed restart or readiness check
# restores the previous pin from backup and starts the old image
# again. /etc/wolf is never rewritten by the updater.
cat <<'EOF' >/usr/local/bin/wolf-update
#!/usr/bin/env bash
# Usage: wolf-update [latest | stable | beta]
set -euo pipefail

requested="${1:-latest}"
tag="${requested}"
if [[ "${requested}" == "latest" ]]; then
  tag="stable"
fi
if [[ "${tag}" != "stable" && "${tag}" != "beta" ]]; then
  echo "ERROR: invalid Wolf channel '${requested}' (expected latest, stable or beta; monthly vYYYY.MM release tags carry no GHCR image)" >&2
  exit 1
fi
compose_file="/opt/wolf/docker-compose.yml"
env_file="/opt/wolf/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Wolf Compose installation found under /opt/wolf" >&2
  exit 1
}
current_tag="$(sed -n 's/^WOLF_TAG=//p' "${env_file}" | head -n 1)"
current_digest="$(sed -n 's/^WOLF_DIGEST=//p' "${env_file}" | head -n 1)"
[[ "${current_tag}" == "stable" || "${current_tag}" == "beta" ]] || {
  echo "ERROR: cannot read the installed Wolf channel from ${env_file}; refusing to update blind" >&2
  exit 1
}
[[ "${current_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed Wolf digest from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p wolf --project-directory /opt/wolf -f "${compose_file}" "$@"
}

wait_for_web() {
  local _attempt
  for _attempt in {1..60}; do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:47989/ 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  return 1
}

resolve_wolf_digest() {
  local channel="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:games-on-whales/wolf:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/games-on-whales/wolf/manifests/${channel}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

# Resolve the new digest before touching the running stack; anything
# unparseable fails closed and leaves the installed image running.
digest="$(resolve_wolf_digest "${tag}")" || {
  echo "ERROR: could not resolve the GHCR digest for Wolf ${tag}; leaving ${current_tag} unchanged" >&2
  exit 1
}

if [[ "${tag}" == "${current_tag}" && "${digest}" == "${current_digest}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path restores the pin, so this is the normal
  # no-op case). A deliberately stopped service must stay stopped,
  # so only an active-but-unhealthy stack is restarted once here.
  if systemctl is-active --quiet wolf 2>/dev/null; then
    if ! wait_for_web; then
      echo "Wolf ${tag} is installed but the web/pairing port is not answering; restarting once"
      systemctl restart wolf || {
        echo "ERROR: restarting the wolf service failed; see journalctl -u wolf" >&2
        exit 1
      }
      wait_for_web || {
        echo "ERROR: Wolf ${tag} did not become ready after restart; see journalctl -u wolf" >&2
        exit 1
      }
    fi
    echo "Wolf ${tag} is already installed and ready"
  else
    echo "Wolf ${tag} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Wolf ${current_tag} pin in ${env_file}" >&2
}

restart_stack() {
  if [[ "${was_active}" == "1" ]]; then
    systemctl restart wolf
  else
    compose up -d
  fi
}

echo "Updating Wolf ${current_tag} -> ${tag}"
# Pull-before-stop: fetch the new image while the current one keeps
# running. A pull failure leaves both the pin and the stack
# untouched; only a successful pull proceeds to the pin move.
if ! docker pull "ghcr.io/games-on-whales/wolf:${tag}@${digest}"; then
  echo "ERROR: pulling Wolf ${tag} failed; leaving ${current_tag} unchanged and running" >&2
  exit 1
fi

sed -i -E "s|^WOLF_TAG=.*|WOLF_TAG=${tag}|; s|^WOLF_DIGEST=.*|WOLF_DIGEST=${digest}|" \
  "${env_file}"
grep -qxF "WOLF_TAG=${tag}" "${env_file}" &&
  grep -qxF "WOLF_DIGEST=${digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

was_active=0
if systemctl is-active --quiet wolf 2>/dev/null; then
  was_active=1
fi

if ! restart_stack; then
  restore_pin
  restart_stack || true
  echo "ERROR: starting Wolf ${tag} failed; the previous ${current_tag} pin was restored (see journalctl -u wolf)" >&2
  exit 1
fi
wait_for_web || {
  restore_pin
  restart_stack || true
  echo "ERROR: Wolf ${tag} did not become ready on port 47989; the previous ${current_tag} pin was restored (see journalctl -u wolf and docker compose -f ${compose_file} logs)" >&2
  exit 1
}
echo "Updated Wolf to ${tag}"
EOF
chmod +x /usr/local/bin/wolf-update
msg_ok "Created Wolf Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/wolf.service <<'EOF'
[Unit]
Description=Wolf game streaming (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/wolf
ExecStart=/usr/bin/docker compose -p wolf up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p wolf down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Wolf Docker Images"
cd "${WOLF_DIR}" || exit 1
$STD docker compose -p wolf pull
msg_ok "Pulled Wolf Docker Images"

msg_info "Starting Wolf Service"
wolf_start_failed=0
if ! $STD systemctl enable --now wolf; then
  wolf_start_failed=1
fi

if [[ "${wolf_start_failed}" == "0" ]]; then
  # The systemd unit is oneshot (docker compose up -d), so enable
  # --now succeeding only proves the container was created. Wait
  # (bounded by an overall deadline, each probe by its own timeouts)
  # until the HTTP web/pairing port 47989 answers — any HTTP
  # response counts, so no -f: the pairing page lives under /pin/
  # and the root path may legitimately answer 404 — before claiming
  # success.
  msg_info "Waiting for Wolf web/pairing port"
  wolf_ready=0
  deadline=$(($(date +%s) + 300))
  while (($(date +%s) < deadline)); do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:47989/ 2>/dev/null; then
      wolf_ready=1
      break
    fi
    sleep 5
  done
  if [[ "${wolf_ready}" != "1" ]]; then
    if [[ "${wolf_devices_missing}" == "1" ]]; then
      wolf_start_failed=1
    else
      msg_error "Wolf did not become ready on port 47989 (check: journalctl -u wolf -n 50; docker compose -p wolf logs)"
      exit 1
    fi
  fi
fi

if [[ "${wolf_start_failed}" == "1" ]]; then
  if [[ "${wolf_devices_missing}" == "1" ]]; then
    msg_warn "Wolf is installed and its service is enabled, but it cannot start until the Proxmox host passes /dev/dri, /dev/uinput and /dev/uhid into this container (see the Wolf frontend notes for the exact /etc/pve/lxc/<ctid>.conf lines, plus the host 85-wolf.rules copy in /opt/wolf). Add the mappings on the host, pct reboot <ctid>, and the service will start on boot; verify with curl http://127.0.0.1:47989/ inside this container."
  else
    msg_error "Starting the wolf service failed (check: journalctl -u wolf -n 50; docker compose -p wolf logs)"
    exit 1
  fi
else
  msg_ok "Started Wolf Service"
  # Wolf generates its TLS key/cert on first start under
  # /etc/wolf/cfg; tighten the private key now that it exists.
  # Losing key.pem requires re-pairing every Moonlight client.
  if [[ -f "${WOLF_STATE_DIR}/cfg/key.pem" ]]; then
    chmod 0600 "${WOLF_STATE_DIR}/cfg/key.pem"
  fi
  msg_info "Next step: pair a Moonlight client using the PIN page at http://<container-ip>:47989/pin/ (the PIN is shown by Moonlight)"
fi

motd_ssh
customize
cleanup_lxc
