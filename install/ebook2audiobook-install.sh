#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DrewThomasson/ebook2audiobook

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

# ebook2audiobook (E2A) is Python TTS software (ebook -> audiobook with
# chapters/metadata, Gradio UI on 7860). Upstream's canonical deployment
# is Docker ("Just use the docker, its fully self contained" — README
# Common Issues): the published CPU image plus bind mounts for ebooks/,
# audiobooks/, models/, voices/ and tmp/, and the named e2a_venvs volume
# that keeps per-engine venvs across runs. A native venv install would
# have to recreate the image's Calibre/ffmpeg/espeak/tesseract stack and
# its per-engine venv machinery by hand, so this installer follows the
# documented Docker route with a compose file mirroring upstream's
# `docker run ... athomasson2/ebook2audiobook:cpu` (ports and mounts),
# pinned to one tag+digest. GPU tags (cu132/cu134/cu135, rocm*, xpu,
# jetson) exist upstream but need host GPU passthrough/toolkits that an
# unprivileged LXC does not provide; this installer is CPU-only and says
# so. Pinned tag is the newest cpu image published on Docker Hub at
# install-authoring time (re-verified 2026-12-15 against
# https://hub.docker.com/v2/repositories/athomasson2/ebook2audiobook/tags/v26.12.1-cpu
# — digest sha256:9e781803...f15, multi-arch amd64+arm64, ~3.8 GB
# compressed). The GitHub release v26.12.12 has no matching cpu Docker
# tag, so the pin deliberately stays on the published image tag instead
# of claiming the newer source release. An operator override
# (var_ebook2audiobook_version=vX.Y.Z-cpu) is resolved to that tag's
# Docker Hub digest at install time and pinned in .env from then on.
E2A_DIR="/opt/ebook2audiobook"
PINNED_TAG="v26.12.1-cpu"
PINNED_DIGEST="sha256:9e7818033369115de72ead019181e92e72ca07d59121254a6f2c1e4a4339cf15"
E2A_TAG="${var_ebook2audiobook_version:-}"
if [[ -z "${E2A_TAG}" || "${E2A_TAG}" == "latest" ]]; then
  E2A_TAG="${PINNED_TAG}"
fi
if [[ ! "${E2A_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-cpu$ ]]; then
  msg_error "Invalid var_ebook2audiobook_version: ${E2A_TAG} (expected a cpu image tag such as v26.12.1-cpu; GPU tags are not wired by this installer)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; ebook2audiobook needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

msg_info "Resolving ${E2A_TAG} image digest"
E2A_DIGEST="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://hub.docker.com/v2/repositories/athomasson2/ebook2audiobook/tags/${E2A_TAG}" |
  jq -r '.digest // empty')" || {
    msg_error "Could not query Docker Hub for the ${E2A_TAG} digest; refusing to install an unpinned image"
    exit 1
  }
if [[ ! "${E2A_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  msg_error "Docker Hub returned no usable digest for ${E2A_TAG} ('${E2A_DIGEST}'); refusing to install an unpinned image"
  exit 1
fi
if [[ "${E2A_TAG}" == "${PINNED_TAG}" ]]; then
  if [[ "${E2A_DIGEST}" != "${PINNED_DIGEST}" ]]; then
    msg_error "Docker Hub digest for the pinned ${PINNED_TAG} changed to ${E2A_DIGEST}; refusing to install — re-verify and re-pin deliberately"
    exit 1
  fi
else
  msg_warn "var_ebook2audiobook_version overrides the pinned ${PINNED_TAG}; pinning the Docker Hub digest resolved for ${E2A_TAG} instead"
fi
msg_ok "Resolved ${E2A_TAG}@${E2A_DIGEST}"

msg_info "Creating ebook2audiobook Updater"
# ebook2audiobook-update is the one path install and /usr/bin/update
# share: it resolves the target cpu image tag (newest v<version>-cpu on
# Docker Hub, or an explicitly requested one), re-pins only
# /opt/ebook2audiobook/.env (tag+digest), pulls, restarts and
# health-checks the Gradio UI on 7860. A failed pull leaves the running
# deployment untouched; a failed restart/health check restores the
# previous pin and recreates it. ebooks/, audiobooks/, models/, voices/
# and the e2a_venvs volume are never rewritten, so downloaded TTS
# models, engine venvs and finished audiobooks survive updates.
cat <<'EOF' >/usr/local/bin/ebook2audiobook-update
#!/usr/bin/env bash
# Usage: ebook2audiobook-update [latest | vX.Y.Z-cpu]
set -euo pipefail

app_dir="/opt/ebook2audiobook"
env_file="${app_dir}/.env"
compose_file="${app_dir}/docker-compose.yml"
service="ebook2audiobook"

# Serialize standalone updater invocations: two concurrent runs could
# interleave the pin rewrite, pull and restart. The lock is held on fd 9
# through resolution, deployment and rollback; the held lock is released
# implicitly at process exit.
exec 9>/var/lock/ebook2audiobook-update.lock
if ! flock -n 9; then
  echo "ERROR: another ebook2audiobook-update is already running" >&2
  exit 1
fi

[[ -f "${env_file}" && -f "${compose_file}" ]] || {
  echo "ERROR: no ebook2audiobook compose installation found in ${app_dir}" >&2
  exit 1
}

current_tag="$(sed -n 's/^E2A_TAG=//p' "${env_file}" | head -n 1)"
current_digest="$(sed -n 's/^E2A_DIGEST=//p' "${env_file}" | head -n 1)"
[[ "${current_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-cpu$ ]] &&
  [[ "${current_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read a valid current E2A_TAG/E2A_DIGEST pin from ${env_file}; refusing to update blind" >&2
  exit 1
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

write_env() {
  printf 'E2A_TAG=%s\nE2A_DIGEST=%s\n' "$1" "$2" >"${env_file}"
}

wait_ready() {
  local deadline
  deadline=$(($(date +%s) + "$1"))
  while (( $(date +%s) < deadline )); do
    if curl -s -o /dev/null --connect-timeout 2 --max-time 5 http://127.0.0.1:7860/; then
      return 0
    fi
    sleep 5
  done
  return 1
}

rollback_update() {
  echo "ERROR: ebook2audiobook ${target_tag} failed; restoring ${current_tag} pin and restarting" >&2
  cp -a "${backup}" "${env_file}" || {
    echo "ERROR: restoring the previous pin from ${backup} failed; manual recovery required (pin backup kept at ${backup})" >&2
    trap - EXIT
    exit 1
  }
  if ! (cd "${app_dir}" && docker compose pull); then
    echo "ERROR: pulling the previous ${current_tag} image for rollback failed; the previous pin is restored but the service was not recreated — check Docker Hub/network, then: systemctl restart ${service}" >&2
    exit 1
  fi
  if ! systemctl restart "${service}"; then
    echo "ERROR: restarting ${service} on the restored ${current_tag} pin failed; check: journalctl -u ${service} -n 50" >&2
    exit 1
  fi
  if ! wait_ready 180; then
    echo "ERROR: the restored ${current_tag} deployment did not become ready on port 7860; snapshots kept in ${backup} — check: journalctl -u ${service} -n 50" >&2
    exit 1
  fi
  echo "Restored ebook2audiobook ${current_tag}; the service is running on the previous pin" >&2
  exit 1
}

requested="${1:-latest}"
target_tag=""
target_digest=""
if [[ "${requested}" == "latest" ]]; then
  # Upstream publishes only digest-addressable cpu tags besides the
  # moving `cpu` tag; resolve the newest versioned cpu tag together
  # with the digest Docker Hub publishes for it, before touching the
  # running service. Anything unparseable fails closed.
  latest_line="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/athomasson2/ebook2audiobook/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+-cpu$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)" || latest_line=""
  target_tag="${latest_line%% *}"
  target_digest="${latest_line#* }"
else
  target_tag="${requested}"
  target_digest="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/athomasson2/ebook2audiobook/tags/${target_tag}" |
    jq -r '.digest // empty')" || target_digest=""
fi
[[ "${target_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-cpu$ ]] &&
  [[ "${target_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a cpu image tag/digest for '${requested}' from Docker Hub; leaving ${current_tag} unchanged" >&2
  exit 1
}

was_active=0
if systemctl is-active --quiet "${service}" 2>/dev/null; then
  was_active=1
fi

if [[ "${target_tag}" == "${current_tag}" && "${target_digest}" == "${current_digest}" ]]; then
  if [[ "${was_active}" -eq 0 ]]; then
    echo "ebook2audiobook ${target_tag} is already installed (service intentionally stopped; not started)"
    exit 0
  fi
  # Same pin, but the running container may still use an older image
  # (a previous pull/restart failed). Refresh it, then prove readiness.
  if ! (cd "${app_dir}" && docker compose pull); then
    echo "ERROR: pulling ${target_tag} failed; the running deployment is unchanged" >&2
    exit 1
  fi
  if ! systemctl restart "${service}"; then
    echo "ERROR: failed to restart ${service} on ${target_tag}; check: journalctl -u ${service} -n 50" >&2
    exit 1
  fi
  if ! wait_ready 300; then
    echo "ERROR: ebook2audiobook ${target_tag} did not become ready on port 7860; check: journalctl -u ${service} -n 50" >&2
    exit 1
  fi
  echo "ebook2audiobook ${target_tag} is already installed and ready"
  exit 0
fi

if [[ "${requested}" == "latest" ]]; then
  # "latest" must never move backwards (e.g. after a manual pin of a
  # newer tag). An explicitly requested older tag is allowed below.
  if [[ "$(printf '%s\n%s\n' "${current_tag}" "${target_tag}" | sort -V | tail -n 1)" != "${target_tag}" ]]; then
    echo "ERROR: resolved latest ${target_tag} is older than installed ${current_tag}; refusing to downgrade via 'latest'" >&2
    exit 1
  fi
fi

echo "Updating ebook2audiobook ${current_tag} -> ${target_tag}"
write_env "${target_tag}" "${target_digest}"
if ! (cd "${app_dir}" && docker compose pull); then
  # Nothing was restarted yet, so restoring the pin alone leaves the
  # running deployment exactly as it was.
  cp -a "${backup}" "${env_file}" || {
    echo "ERROR: restoring the previous pin failed; manual recovery required (pin backup kept at ${backup})" >&2
    trap - EXIT
    exit 1
  }
  echo "ERROR: pulling ${target_tag} failed; restored ${current_tag} pin, running deployment unchanged" >&2
  exit 1
fi

if [[ "${was_active}" -eq 0 ]]; then
  # Deliberately stopped stays stopped: the new image is pulled and
  # pinned, starting is left to the operator.
  echo "Updated ebook2audiobook to ${target_tag} (service intentionally stopped; not started)"
  exit 0
fi

if ! systemctl restart "${service}"; then
  rollback_update
fi
if ! wait_ready 300; then
  echo "ERROR: ebook2audiobook ${target_tag} did not become ready on port 7860" >&2
  rollback_update
fi
echo "Updated ebook2audiobook to ${target_tag}"
EOF
chmod +x /usr/local/bin/ebook2audiobook-update
msg_ok "Created ebook2audiobook Updater"

msg_info "Installing ebook2audiobook ${E2A_TAG}"
# Bind mounts mirror upstream's documented docker run: ebooks in,
# audiobooks out, models/voices/tmp persisted on the host directory,
# per-engine venvs in the named e2a_venvs volume (so they are not
# reinstalled on every start; upstream: `docker volume rm e2a_venvs`
# resets them). `security_opt: label=disable` mirrors upstream's
# compose for SELinux hosts; on Debian it is inert. The image's own
# entrypoint (ebook2audiobook.command --script_mode full_docker) runs
# the Gradio UI in GUI mode when no headless arguments are given.
mkdir -p "${E2A_DIR}/ebooks" "${E2A_DIR}/audiobooks" "${E2A_DIR}/models" \
  "${E2A_DIR}/voices" "${E2A_DIR}/tmp"

{
  printf 'E2A_TAG=%s\n' "${E2A_TAG}"
  printf 'E2A_DIGEST=%s\n' "${E2A_DIGEST}"
} >"${E2A_DIR}/.env"
chmod 0644 "${E2A_DIR}/.env"

cat >"${E2A_DIR}/docker-compose.yml" <<'EOF'
services:
  ebook2audiobook:
    image: athomasson2/ebook2audiobook:${E2A_TAG}@${E2A_DIGEST}
    container_name: ebook2audiobook
    restart: unless-stopped
    ports:
      - "7860:7860"
    security_opt:
      - label=disable
    volumes:
      - /opt/ebook2audiobook/ebooks:/app/ebooks:rw
      - /opt/ebook2audiobook/audiobooks:/app/audiobooks:rw
      - /opt/ebook2audiobook/models:/app/models:rw
      - /opt/ebook2audiobook/voices:/app/voices:rw
      - /opt/ebook2audiobook/tmp:/app/tmp:rw
      - e2a_venvs:/app/lib/classes/tts_engines/venvs:rw
volumes:
  e2a_venvs:
    name: e2a_venvs
EOF
chmod 0644 "${E2A_DIR}/docker-compose.yml"
msg_ok "Installed ebook2audiobook ${E2A_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/ebook2audiobook.service <<'EOF'
[Unit]
Description=ebook2audiobook ebook-to-audiobook converter (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/ebook2audiobook
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling ebook2audiobook Docker Image"
(cd "${E2A_DIR}" && $STD docker compose pull) || {
  msg_error "Pulling athomasson2/ebook2audiobook:${E2A_TAG} failed"
  exit 1
}
msg_ok "Pulled ebook2audiobook Docker Image"

msg_info "Starting ebook2audiobook Service"
$STD systemctl enable --now ebook2audiobook
msg_ok "Started ebook2audiobook Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until the Gradio UI
# answers on 7860 before claiming success. First start imports the full
# TTS stack inside the container, so allow up to five minutes; TTS model
# downloads happen later, on first conversion, not at UI start.
msg_info "Waiting for ebook2audiobook Web UI"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -s -o /dev/null --connect-timeout 2 --max-time 5 http://127.0.0.1:7860/; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "${api_ready}" != "1" ]]; then
  msg_error "ebook2audiobook did not become ready on port 7860 (check: journalctl -u ebook2audiobook -n 50)"
  exit 1
fi
msg_ok "ebook2audiobook is ready"

motd_ssh
customize
cleanup_lxc
