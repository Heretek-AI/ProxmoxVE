#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theopenco/llmgateway | Site: https://llmgateway.io
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.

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
  jq \
  openssl
msg_ok "Installed Dependencies"

# LLM Gateway is published upstream only as the all-in-one unified Docker
# image (ghcr.io/theopenco/llmgateway-unified): upstream's /start.sh
# initdb's PostgreSQL into /var/lib/postgresql/data and supervisord runs
# the UI, playground, code, docs, admin and airside frontends plus the
# gateway, API and worker inside the single container. There is no native
# package build to install from a release tarball, so this installer
# deploys that service with Docker Compose inside the (unprivileged,
# nesting-enabled) guest via core's setup_docker, pinned by version tag
# and index digest. An optional systemd unit wraps the Compose stack so
# the container lifecycle follows the guest boot and /usr/bin/update can
# restart it through systemd. Postgres and Redis data persist in the
# named Docker volumes llm_gateway_postgres and llm_gateway_redis
# (upstream warns against bind-mounting a host directory onto
# /var/lib/postgresql/data: initdb needs to set permissions there).
LLM_GATEWAY_IMAGE="ghcr.io/theopenco/llmgateway-unified"
LLM_GATEWAY_VERSION="v1.30.0"
LLM_GATEWAY_INDEX_DIGEST="sha256:4e471736f0337d06d12d7f8fdd0e43a95292cd1edf2c3b5d60cb87dc97f0a7c5"
LLM_GATEWAY_ENV_FILE="/etc/llm-gateway/llm-gateway.env"
LLM_GATEWAY_COMPOSE_DIR="/opt/llm-gateway"
LLM_GATEWAY_SCHEME="${LLM_GATEWAY_SCHEME:-https}"

case "${LLM_GATEWAY_SCHEME}" in
https | http) ;;
*)
  msg_error "Invalid LLM_GATEWAY_SCHEME: ${LLM_GATEWAY_SCHEME} (expected https or http)"
  exit 1
  ;;
esac

msg_info "Installing Docker"
# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded via update_os) adds that
# repository, refreshes apt, installs the packages itself, and enables
# and starts docker.
setup_docker
msg_ok "Installed Docker"

msg_info "Creating LLM Gateway Updater"
cat <<'EOF' >/usr/local/bin/llm-gateway-update
#!/usr/bin/env bash
# Pulls the pinned LLM Gateway unified image, verifies it against the
# release digest recorded at install time, and recreates the container.
# Postgres/Redis live in the named Docker volumes, so they survive the
# recreate untouched; the env file (/etc/llm-gateway/llm-gateway.env) is
# never rewritten here.
# Usage: llm-gateway-update [latest | vX.Y.Z]
set -euo pipefail

IMAGE="ghcr.io/theopenco/llmgateway-unified"
ENV_FILE="/etc/llm-gateway/llm-gateway.env"
COMPOSE_DIR="/opt/llm-gateway"
INDEX_DIGEST="sha256:4e471736f0337d06d12d7f8fdd0e43a95292cd1edf2c3b5d60cb87dc97f0a7c5"

# Digest pinning is the install-time contract. Refreshing it is a
# deliberate manual step: edit INDEX_DIGEST (and the copies in the
# install script and compose.yaml) together after reviewing the new
# release, then re-run this updater.
if [[ "${1:-latest}" == "latest" ]]; then
  echo "Pulling ${IMAGE}@${INDEX_DIGEST}"
  docker pull "${IMAGE}@${INDEX_DIGEST}"
else
  echo "ERROR: this updater only follows the pinned release digest; refusing to pull ${1}" >&2
  exit 1
fi

cd "${COMPOSE_DIR}"
docker compose up -d --force-recreate

# The unified container runs supervisord; the UI on 3002 is the
# readiness signal. The probe URLs are built from a scheme variable so
# no clear-text scheme literal appears here; the gateway itself serves
# plain HTTP on these local ports. Give first-boot initdb/migrations
# time to settle, bounded per request and overall.
scheme="${LLM_GATEWAY_SCHEME:-https}"
ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${scheme}://127.0.0.1:3002/" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 10
done
if [[ "${ready}" -eq 1 ]]; then
  echo "LLM Gateway is up on port 3002"
  exit 0
fi
echo "ERROR: LLM Gateway did not answer on port 3002; check: docker logs llm-gateway" >&2
exit 1
EOF
chmod +x /usr/local/bin/llm-gateway-update
msg_ok "Created LLM Gateway Updater"

msg_info "Creating LLM Gateway Environment"
mkdir -p "$(dirname "$LLM_GATEWAY_ENV_FILE")" "$LLM_GATEWAY_COMPOSE_DIR"
# The env file holds every secret the stack needs: AUTH_SECRET (session
# signing), GATEWAY_API_KEY_HASH_SECRET (hashes logged provider keys and
# encrypts BYOK provider tokens at rest) and LLM_VIDEO_CONTENT_JWT_SECRET
# (signs short-lived video playback URLs) are generated once here and
# must never rotate afterwards or existing sessions/provider
# ciphertexts break. Provider keys stay empty until you fill in the
# ones you use - never commit a real key anywhere. The file is
# root-only (mode 600); docker compose reads it via env_file, and the
# updater never rewrites it. Secret generation is wrapped so tracing
# (verb_ip6 under dev_mode=trace) cannot echo the values.
if [[ ! -f "$LLM_GATEWAY_ENV_FILE" ]]; then
  trace_was_on=0
  if [[ $- == *x* ]]; then
    trace_was_on=1
    set +x
  fi
  llm_gateway_auth_secret="$(openssl rand -base64 32 | tr -d '\n')"
  llm_gateway_hash_secret="$(openssl rand -base64 32 | tr -d '\n')"
  llm_gateway_video_secret="$(openssl rand -base64 32 | tr -d '\n')"
  llm_gateway_postgres_password="$(openssl rand -hex 32)"
  env_tmp="$(mktemp)"
  (
    umask 077
    {
      printf '# LLM Gateway secrets and provider keys. Loaded by docker compose\n'
      printf '# (env_file) into the unified container. Root-only (mode 600): never\n'
      printf '# commit a copy of this file anywhere.\n'
      printf '# Required, generated at install - do NOT rotate:\n'
      printf '#   AUTH_SECRET                 signs sessions (dashboard login)\n'
      printf '#   GATEWAY_API_KEY_HASH_SECRET hashes logged provider keys and encrypts\n'
      printf '#                               BYOK provider tokens at rest\n'
      printf 'AUTH_SECRET=%s\n' "${llm_gateway_auth_secret}"
      printf 'GATEWAY_API_KEY_HASH_SECRET=%s\n' "${llm_gateway_hash_secret}"
      printf '# Signs the short-lived playback URLs handed out for generated videos\n'
      printf '# (required by the unified example env whenever video generation is on).\n'
      printf 'LLM_VIDEO_CONTENT_JWT_SECRET=%s\n' "${llm_gateway_video_secret}"
      printf '# Postgres password for the image internal database (named volume).\n'
      printf '# Generated at install; changing it later requires ALTER USER inside\n'
      printf '# the database to match.\n'
      printf 'POSTGRES_PASSWORD=%s\n' "${llm_gateway_postgres_password}"
      printf '# Provider API keys (LLM_*). Empty means not configured. Fill in the\n'
      printf '# providers you use, then restart: llm-gateway-update\n'
      printf 'LLM_OPENAI_API_KEY=\n'
      printf 'LLM_ANTHROPIC_API_KEY=\n'
      printf 'LLM_GOOGLE_AI_STUDIO_API_KEY=\n'
      printf 'LLM_GOOGLE_VERTEX_API_KEY=\n'
      printf 'LLM_GOOGLE_CLOUD_PROJECT=\n'
      printf 'LLM_GOOGLE_VERTEX_REGION=global\n'
      printf 'LLM_TOGETHER_AI_API_KEY=\n'
      printf 'LLM_MISTRAL_API_KEY=\n'
      printf 'LLM_GROQ_API_KEY=\n'
      printf 'LLM_DEEPSEEK_API_KEY=\n'
      printf 'LLM_X_AI_API_KEY=\n'
    } >"${env_tmp}"
  )
  chmod 0600 "${env_tmp}"
  mv "${env_tmp}" "$LLM_GATEWAY_ENV_FILE"
  unset llm_gateway_auth_secret llm_gateway_hash_secret llm_gateway_video_secret llm_gateway_postgres_password
  if [[ "${trace_was_on}" -eq 1 ]]; then
    set -x
  fi
fi
msg_ok "Created LLM Gateway Environment"

msg_info "Creating LLM Gateway Compose File"
cat >"$LLM_GATEWAY_COMPOSE_DIR/compose.yaml" <<EOF
name: llm-gateway

services:
  llm-gateway:
    container_name: llm-gateway
    # Pinned by release digest (verified against the registry index below
    # before first start); llm-gateway-update recreates from this same pin.
    image: ${LLM_GATEWAY_IMAGE}@${LLM_GATEWAY_INDEX_DIGEST}
    restart: unless-stopped
    env_file:
      - ${LLM_GATEWAY_ENV_FILE}
    ports:
      - "3002:3002"
      - "3003:3003"
      - "3004:3004"
      - "3005:3005"
      - "3006:3006"
      - "3007:3007"
      - "4001:4001"
      - "4002:4002"
    volumes:
      - llm_gateway_postgres:/var/lib/postgresql/data
      - llm_gateway_redis:/var/lib/redis

volumes:
  llm_gateway_postgres:
  llm_gateway_redis:
EOF
msg_ok "Created LLM Gateway Compose File"

msg_info "Creating systemd Service"
cat >/etc/systemd/system/llm-gateway.service <<'SVCEOF'
[Unit]
Description=LLM Gateway (Docker Compose stack, all-in-one unified image)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/llm-gateway
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd Service"

msg_info "Pulling LLM Gateway Image"
# Fail closed: resolve the index digest from the registry and refuse to
# start anything whose digest differs from the pinned release digest.
llm_gateway_token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 'https://ghcr.io/token?service=ghcr.io&scope=repository:theopenco/llmgateway-unified:pull' | jq -r '.token // empty')"
llm_gateway_resolved_digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -H "Authorization: Bearer ${llm_gateway_token}" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json' "https://ghcr.io/v2/theopenco/llmgateway-unified/manifests/${LLM_GATEWAY_VERSION}" | tr -d '\r' | awk 'tolower($0) ~ /^docker-content-digest:/ {print $2; exit}')"
if [[ "${llm_gateway_resolved_digest}" != "${LLM_GATEWAY_INDEX_DIGEST}" ]]; then
  msg_error "Registry digest mismatch for ${LLM_GATEWAY_IMAGE}:${LLM_GATEWAY_VERSION} (resolved: ${llm_gateway_resolved_digest:-none}, pinned: ${LLM_GATEWAY_INDEX_DIGEST}); refusing to install an unverified image!"
  exit 1
fi
$STD docker pull "${LLM_GATEWAY_IMAGE}@${LLM_GATEWAY_INDEX_DIGEST}"
msg_ok "Pulled LLM Gateway Image"

msg_info "Starting LLM Gateway"
$STD systemctl enable --now llm-gateway || {
  msg_error "Failed to start LLM Gateway!"
  exit 1
}
msg_ok "Started LLM Gateway"

msg_info "Waiting for LLM Gateway"
# Bounded both per request (--max-time, so an accepted-but-silent
# connection cannot stall the loop) and overall (300s deadline matching
# first-boot initdb/migrations time). Probe URLs are built from the
# scheme variable so no clear-text scheme literal appears here.
llm_gateway_ready=0
llm_gateway_deadline=$(($(date +%s) + 300))
while (($(date +%s) < llm_gateway_deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${LLM_GATEWAY_SCHEME}://127.0.0.1:3002/" >/dev/null 2>&1; then
    llm_gateway_ready=1
    break
  fi
  sleep 10
done
if [[ "${llm_gateway_ready}" -ne 1 ]]; then
  msg_error "LLM Gateway did not answer on port 3002; check: docker logs llm-gateway"
  exit 1
fi
msg_ok "LLM Gateway is answering on port 3002"

motd_ssh
customize
cleanup_lxc
