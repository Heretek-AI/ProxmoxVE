#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/browserless/browserless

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

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; Browserless needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# --- Browserless pin ---------------------------------------------------------
# Upstream publishes Browserless only as a container image; the official
# v2 image is ghcr.io/browserless/chromium (README "Run the Docker image"
# step). The pinned release is v2.66.0 (the latest upstream release at
# install time), referenced by its multi-arch index digest so a re-tagged
# or replaced upstream image cannot silently change what runs here:
#   index sha256:8682b53d1709109055daa0a9f55e3d9253210c902749d696469ed90fcf357429
#     amd64 sha256:d7b3d0f0c8f45744ea6a32e3c69a0f49a0d0b0ac11977fddc3509e9fecc286d1
#     arm64 sha256:c7265898a706ad4f9c204328f7fbf9b850ad9bf432f39e1e4f11a1fa31a24a2d
# var_browserless_version (e.g. 2.67.0) overrides the pin by tag; no digest
# is recorded for override versions, so they install with a warning.
BROWSERLESS_PINNED_VERSION="2.66.0"
BROWSERLESS_PINNED_DIGEST="sha256:8682b53d1709109055daa0a9f55e3d9253210c902749d696469ed90fcf357429"
BROWSERLESS_VERSION="${var_browserless_version:-${BROWSERLESS_PINNED_VERSION}}"
if [[ ! "${BROWSERLESS_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_browserless_version: ${BROWSERLESS_VERSION} (expected a plain upstream release number such as 2.66.0)"
  exit 1
fi
if [[ "${BROWSERLESS_VERSION}" == "${BROWSERLESS_PINNED_VERSION}" ]]; then
  BROWSERLESS_IMAGE="ghcr.io/browserless/chromium:v${BROWSERLESS_VERSION}@${BROWSERLESS_PINNED_DIGEST}"
else
  BROWSERLESS_IMAGE="ghcr.io/browserless/chromium:v${BROWSERLESS_VERSION}"
  msg_warn "var_browserless_version overrides the pinned release; installing ghcr.io/browserless/chromium:v${BROWSERLESS_VERSION} by tag only (no recorded digest exists for this version)"
fi

# --- browserless-update helper ---------------------------------------------
# Separate helper (like fluxer-update) so /usr/bin/update stays a thin
# dispatcher. It resolves the requested release, rewrites only the image
# reference in compose.yaml, pulls, restarts, and health-checks via the
# upstream /pressure endpoint; /opt/browserless/.env is never touched.
# Before the restart the compose file is backed up and restored if the
# pull fails, so a failed update leaves the running installation intact.
cat <<'UPDATE_EOF' >/usr/local/bin/browserless-update
#!/usr/bin/env bash
set -euo pipefail

compose_file="/opt/browserless/compose.yaml"
env_file="/opt/browserless/.env"

read_token() {
  sed -n 's/^TOKEN=\(.*\)$/\1/p' "${env_file}" 2>/dev/null | head -n 1
}

wait_healthy() {
  local token deadline
  token="$(read_token)"
  if [[ -z "${token}" ]]; then
    echo "ERROR: no TOKEN found in ${env_file}; cannot health-check" >&2
    return 1
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if curl -fsS --max-time 5 "http://127.0.0.1:3000/pressure?token=${token}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

resolve_version() {
  local requested="$1" tag
  if [[ "${requested}" != "latest" ]]; then
    printf '%s' "${requested}"
    return 0
  fi
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --max-time 30 \
    "https://api.github.com/repos/browserless/browserless/releases/latest" |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: could not resolve the latest Browserless release tag (got '${tag}')" >&2
    return 1
  fi
  printf '%s' "${tag#v}"
}

version="$(resolve_version "${1:-latest}")"
if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: invalid Browserless version '${version}'" >&2
  exit 1
fi

# Version already deployed and healthy: nothing to do (keeps a re-run of
# /usr/bin/update idempotent instead of re-pulling the same image).
# The compose reference plus endpoint health do not prove which image
# is running: an update that died after editing compose.yaml but
# before restarting leaves the previous container serving, and a
# retry must redeploy rather than claim success. Compare the running
# container's image reference with the requested one; strip any
# @digest suffix, since the installer pins by digest while updates
# reference the tag.
expected_image_pattern="ghcr.io/browserless/chromium:v${version}"
running_image="$(docker inspect --format '{{.Config.Image}}' browserless 2>/dev/null || true)"
running_image="${running_image%%@*}"
if grep -qF "image: ${expected_image_pattern}" "${compose_file}" &&
  [[ "${running_image}" == "${expected_image_pattern}" ]] &&
  systemctl is-active --quiet browserless 2>/dev/null &&
  wait_healthy; then
  echo "Browserless ${version} is already installed and healthy"
  exit 0
fi

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${compose_file}" "${backup}"

echo "Updating Browserless image to ghcr.io/browserless/chromium:v${version}"
sed -i -E "s|image: ghcr\.io/browserless/chromium:v[0-9][0-9.]*(@sha256:[0-9a-f]{64})?|image: ghcr.io/browserless/chromium:v${version}|" \
  "${compose_file}"
grep -qF "image: ghcr.io/browserless/chromium:v${version}" "${compose_file}" || {
  cp -a "${backup}" "${compose_file}"
  echo "ERROR: image update did not apply to ${compose_file}; restored previous reference" >&2
  exit 1
}

if ! (cd /opt/browserless && docker compose pull); then
  cp -a "${backup}" "${compose_file}"
  echo "ERROR: pulling ghcr.io/browserless/chromium:v${version} failed; restored previous reference" >&2
  exit 1
fi

if ! systemctl restart browserless; then
  echo "ERROR: failed to restart browserless on v${version}; see journalctl -u browserless" >&2
  exit 1
fi
if ! wait_healthy; then
  echo "ERROR: Browserless v${version} did not become healthy; see journalctl -u browserless" >&2
  exit 1
fi
echo "Updated Browserless to v${version}"
UPDATE_EOF
chmod +x /usr/local/bin/browserless-update
msg_ok "Created Browserless Updater"

msg_info "Creating Browserless Configuration"
mkdir -p /opt/browserless
chmod 0750 /opt/browserless

# The generated TOKEN authenticates every Browserless API route
# (including /pressure). It is created once, on first install, into
# /opt/browserless/.env at mode 600 and never printed to the install
# log; an existing .env is preserved untouched (overwrites would lock
# out every client already configured with the old token).
if [[ -f /opt/browserless/.env ]] && grep -q '^TOKEN=.\{16,\}$' /opt/browserless/.env; then
  msg_ok "Kept existing Browserless TOKEN (/opt/browserless/.env already present)"
else
  browserless_token="$(openssl rand -hex 32)"
  umask 077
  printf 'TOKEN=%s\n' "${browserless_token}" >/opt/browserless/.env
  umask 022
  unset browserless_token
  chmod 0600 /opt/browserless/.env
  msg_ok "Generated Browserless TOKEN (/opt/browserless/.env, mode 600)"
fi

cat <<EOF >/opt/browserless/compose.yaml
services:
  browserless:
    image: ${BROWSERLESS_IMAGE}
    container_name: browserless
    restart: unless-stopped
    env_file:
      - .env
    ports:
      - "3000:3000"
    shm_size: "2gb"
EOF
chmod 0644 /opt/browserless/compose.yaml
msg_ok "Created Browserless Configuration"

msg_info "Creating Browserless Service"
cat <<'EOF' >/etc/systemd/system/browserless.service
[Unit]
Description=Browserless headless Chrome service (Docker Compose)
Documentation=https://docs.browserless.io
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/browserless
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Browserless Service"

msg_info "Pulling Browserless Image"
(cd /opt/browserless && $STD docker compose pull) || {
  msg_error "Pulling ${BROWSERLESS_IMAGE} failed"
  exit 1
}
msg_ok "Pulled Browserless Image"

# Prove the pulled image is the pinned one before starting anything: for
# the pinned release the registry digest recorded on the image must
# match the digest in compose.yaml exactly.
if [[ "${BROWSERLESS_VERSION}" == "${BROWSERLESS_PINNED_VERSION}" ]]; then
  pulled_digests="$(docker image inspect --format '{{join .RepoDigests "\n"}}' \
    "${BROWSERLESS_IMAGE}" 2>/dev/null || true)"
  if [[ "${pulled_digests}" != *"ghcr.io/browserless/chromium@${BROWSERLESS_PINNED_DIGEST}"* ]]; then
    msg_error "Pulled image does not match the pinned digest ${BROWSERLESS_PINNED_DIGEST}; refusing to start. Pulled digests: ${pulled_digests:-none}"
    exit 1
  fi
  msg_ok "Verified pulled image against pinned digest"
fi

msg_info "Starting Browserless Service"
if ! systemctl enable -q --now browserless; then
  msg_error "Failed to start the browserless service; check journalctl -u browserless"
  exit 1
fi
msg_ok "Started Browserless Service"

# Readiness probe: upstream's own /pressure management endpoint, which
# is token-gated (auth=true upstream), so probe with the TOKEN from
# /opt/browserless/.env. Bounded at 120 seconds because the first start
# downloads nothing further but Chromium still takes a while to boot.
browserless_token="$(sed -n 's/^TOKEN=\(.*\)$/\1/p' /opt/browserless/.env | head -n 1)"
msg_info "Waiting for Browserless to become healthy"
BROWSERLESS_HEALTHY=""
BROWSERLESS_HEALTH_DEADLINE=$((SECONDS + 120))
while ((SECONDS < BROWSERLESS_HEALTH_DEADLINE)); do
  if [[ -n "${browserless_token}" ]] &&
    curl -fsS --max-time 5 "http://127.0.0.1:3000/pressure?token=${browserless_token}" >/dev/null 2>&1; then
    BROWSERLESS_HEALTHY="yes"
    break
  fi
  sleep 2
done
unset browserless_token
if [[ -n "${BROWSERLESS_HEALTHY}" ]]; then
  msg_ok "Browserless is healthy (http://127.0.0.1:3000/pressure)"
else
  msg_error "Browserless did not become healthy within 120 seconds. Check: journalctl -u browserless"
  exit 1
fi

motd_ssh
customize
cleanup_lxc
