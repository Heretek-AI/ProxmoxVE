#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openreplay/openreplay | Site: https://openreplay.com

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
  git \
  openssl \
  gettext-base \
  sudo
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; OpenReplay needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# --- OpenReplay domain -------------------------------------------------------
# Upstream installs by domain name (never an IP): the tracker and the
# dashboard refuse to run over plain HTTP, and the edge Caddy terminates
# TLS for that name. Override at create time with
# var_openreplay_domain=<hostname-you-own> (point its A record at this
# container first). Without it, a nip.io name for this container's IPv4
# address is used, which resolves anywhere DNS does. TLS mode follows
# var_openreplay_public_dns: "y" means the name is on a public DNS and
# Caddy gets a Let's Encrypt certificate (upstream's public path);
# anything else takes upstream's private-DNS path (Caddyfile.private:
# internal CA, SKIP_H_SSL=True in chalice.env), which is the only mode
# that works for LAN names — browsers warn until each device trusts
# OpenReplay's internal CA.
OPENREPLAY_DOMAIN_VALUE="${var_openreplay_domain:-}"
if [[ -z "${OPENREPLAY_DOMAIN_VALUE}" ]]; then
  container_ipv4="$(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
  if [[ -z "${container_ipv4}" ]]; then
    msg_error "Could not determine this container's IPv4 address; set var_openreplay_domain to a hostname and re-create."
    exit 1
  fi
  OPENREPLAY_DOMAIN_VALUE="openreplay.${container_ipv4}.nip.io"
fi
if [[ "${OPENREPLAY_DOMAIN_VALUE}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  [[ ! "${OPENREPLAY_DOMAIN_VALUE}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] ||
  [[ "${#OPENREPLAY_DOMAIN_VALUE}" -gt 253 ]]; then
  msg_error "Invalid var_openreplay_domain: ${OPENREPLAY_DOMAIN_VALUE} (expected a domain name with at least one dot, no scheme, port, path or bare IP)"
  exit 1
fi
case "${var_openreplay_public_dns:-}" in
y | Y | yes | YES)
  OPENREPLAY_PUBLIC_ANSWER="y"
  ;;
*)
  OPENREPLAY_PUBLIC_ANSWER="n"
  msg_warn "Private-DNS mode for ${OPENREPLAY_DOMAIN_VALUE}: Caddy serves a certificate from OpenReplay's own CA, so browsers warn until each device trusts it. For a name on a public DNS (Let's Encrypt), re-create with var_openreplay_public_dns=y."
  ;;
esac

# --- OpenReplay version pin ----------------------------------------------------
# Pinned to the v1.28.0 release (the current upstream release at authoring
# time; verified live against the tag's scripts/docker-compose tree).
# var_openreplay_version overrides the pin after a strict tag-shape check.
OPENREPLAY_VERSION="${var_openreplay_version:-v1.28.0}"
if [[ ! "${OPENREPLAY_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_openreplay_version: ${OPENREPLAY_VERSION} (expected an OpenReplay release tag such as v1.28.0)"
  exit 1
fi

msg_info "Creating OpenReplay Updater"
# openreplay-update is the one path install and /usr/bin/update share
# (the same model as llmgateway-update): it resolves the target release
# and delegates to upstream's OWN docker-upgrade.sh fetched at that tag —
# the bootstrapper upstream documents for exactly this, which backs up
# common.env (secrets, passwords, domain), merges it into the new
# template, generates any newly required secrets, runs the database
# migrations and recreates the stack. common.env is never rewritten by
# this helper itself; upstream's upgrade carries it forward.
cat <<'EOF' >/usr/local/bin/openreplay-update
#!/usr/bin/env bash
# Usage: openreplay-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
version=""
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../tag/vX.Y.Z) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
    --max-time 60 https://api.github.com/repos/openreplay/openreplay/releases/latest \
    2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1 || true)"
  version="${tag}"
  if [[ ! "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    location="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 \
      --connect-timeout 30 --max-time 60 \
      https://github.com/openreplay/openreplay/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | tr -d '\r' || true)"
    version="$(grep -oP '/tag/\Kv[0-9]+\.[0-9]+\.[0-9]+' \
      <<<"${location}" | head -n 1 || true)"
  fi
else
  version="${requested}"
fi
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve an OpenReplay release tag from '${requested}'; refusing to update" >&2
  exit 1
}

install_dir="/opt/openreplay"
compose_dir="${install_dir}/scripts/docker-compose"
env_file="${compose_dir}/common.env"
[[ -f "${env_file}" ]] || {
  echo "ERROR: ${env_file} not found; no OpenReplay compose installation here" >&2
  exit 1
}
current="$(grep -oP '^COMMON_VERSION=\K[^[:space:]]+' "${env_file}" | head -n 1 || true)"
[[ -n "${current}" ]] || {
  echo "ERROR: cannot read the current OpenReplay version from ${env_file}" >&2
  exit 1
}

wait_ready() {
  local _attempt code
  for _attempt in {1..60}; do
    code="$(curl -ksS --max-time 5 -o /dev/null -w '%{http_code}' https://127.0.0.1/ 2>/dev/null || true)"
    if [[ -n "${code}" && "${code}" != "000" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${current}" == "${version}" ]]; then
  echo "OpenReplay ${version} is already installed; ensuring the stack is up"
  (cd "${compose_dir}" && docker compose up -d)
  if ! wait_ready; then
    echo "ERROR: OpenReplay did not answer on https://127.0.0.1/; check: docker compose -f ${compose_dir}/docker-compose.yaml logs" >&2
    exit 1
  fi
  echo "OpenReplay ${version} is up"
  exit 0
fi

# Run the target tag's own upgrade bootstrapper from a scratch file, so
# the checkout it performs cannot rewrite the script mid-run.
upgrade_bootstrapper="$(mktemp)"
trap 'rm -f "${upgrade_bootstrapper}"' EXIT
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
  -o "${upgrade_bootstrapper}" \
  "https://raw.githubusercontent.com/openreplay/openreplay/${version}/scripts/docker-compose/docker-upgrade.sh"

echo "Updating OpenReplay ${current} -> ${version} (upstream docker-upgrade.sh)"
if ! bash "${upgrade_bootstrapper}" -b "${version}" -d "${install_dir}" -y; then
  echo "ERROR: upstream docker-upgrade.sh failed; your previous common.env backup is printed above (it keeps secrets, passwords and the domain)" >&2
  exit 1
fi
chmod 600 "${env_file}" 2>/dev/null || true

if ! wait_ready; then
  echo "ERROR: OpenReplay did not answer on https://127.0.0.1/ after the upgrade; migrations may still be running — check: docker compose -f ${compose_dir}/docker-compose.yaml logs" >&2
  exit 1
fi
echo "Updated OpenReplay to ${version}"
EOF
chmod +x /usr/local/bin/openreplay-update
msg_ok "Created OpenReplay Updater"

msg_info "Installing OpenReplay ${OPENREPLAY_VERSION} (upstream Docker Compose path)"
# Upstream's documented single-machine deployment for this layout is the
# compose installer in scripts/docker-compose (docs call the compose
# route experimental and the Kubernetes/Helm route the primary one; no
# trimmed stack is supported upstream, so the full 25-service compose
# file is deployed as-is). A depth-1 clone at the pinned tag, exactly
# what upstream's docker-install.sh produces, then upstream's own
# install.sh: it prompts for the domain and the public/private DNS
# answer, generates every change_me_* secret into common.env, pulls all
# images and brings the stack up. The two answers are the validated
# values above, piped in prompt order — no upstream logic is duplicated
# or altered here.
if [[ -e /opt/openreplay ]]; then
  msg_error "/opt/openreplay already exists; refusing to overwrite an existing installation"
  exit 1
fi
$STD git clone --depth 1 --branch "${OPENREPLAY_VERSION}" \
  https://github.com/openreplay/openreplay.git /opt/openreplay
cd /opt/openreplay/scripts/docker-compose
if ! printf '%s\n%s\n' "${OPENREPLAY_DOMAIN_VALUE}" "${OPENREPLAY_PUBLIC_ANSWER}" | bash install.sh; then
  msg_error "Upstream OpenReplay installer failed; see the output above and docker compose -f /opt/openreplay/scripts/docker-compose/docker-compose.yaml logs"
  exit 1
fi
msg_ok "Installed OpenReplay ${OPENREPLAY_VERSION}"

# common.env holds every secret the stack needs (JWT/S3/Postgres secrets
# upstream generated during install). It is the one file that must never
# be committed or shared; keep it root-only. (.env is a symlink to it.)
chmod 600 /opt/openreplay/scripts/docker-compose/common.env

msg_info "Creating OpenReplay Service"
# The installer's compose up already started the stack; this unit only
# guarantees the same bring-up on boot and a clean shutdown. The stack
# publishes 80/443 (Caddy edge) and the MinIO console on 9001.
cat <<'EOF' >/etc/systemd/system/openreplay.service
[Unit]
Description=OpenReplay self-hosted session replay (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/openreplay/scripts/docker-compose
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=900
TimeoutStopSec=300

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
$STD systemctl enable -q openreplay
msg_ok "Created OpenReplay Service"

# First boot runs the database migrations and starts 25 services; the
# installer returns once they are started, not once they are healthy.
# Warn (do not fail the install) if the edge is not answering yet —
# systemd and the containers' restart policies keep bringing it up, and
# the journal/logs say why if a service is stuck.
msg_info "Waiting for OpenReplay to answer on https"
openreplay_ready=0
for _ in {1..60}; do
  openreplay_code="$(curl -ksS --max-time 5 -o /dev/null -w '%{http_code}' https://127.0.0.1/ 2>/dev/null || true)"
  if [[ -n "${openreplay_code}" && "${openreplay_code}" != "000" ]]; then
    openreplay_ready=1
    break
  fi
  sleep 5
done
if [[ "${openreplay_ready}" -eq 1 ]]; then
  msg_ok "OpenReplay is answering on https://127.0.0.1/"
else
  msg_warn "OpenReplay has not answered on https yet (first-boot migrations can take a while); check: docker compose -f /opt/openreplay/scripts/docker-compose/docker-compose.yaml ps && docker compose -f /opt/openreplay/scripts/docker-compose/docker-compose.yaml logs"
fi

motd_ssh
customize
cleanup_lxc
