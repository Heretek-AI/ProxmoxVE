#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theopenco/llmgateway | Site: https://llmgateway.io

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
  gnupg \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
# Add Docker's official GPG key
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

# Add Docker repository
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  tee /etc/apt/sources.list.d/docker.list >/dev/null

# Install Docker packages
$STD apt-get update
$STD apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
msg_ok "Installed Docker"

# LLM Gateway's official self-hosted path is the all-in-one unified image
# (ghcr.io/theopenco/llmgateway-unified): upstream's /start.sh initdb's
# PostgreSQL into /var/lib/postgresql/data and supervisord runs the UI,
# playground, code, docs, admin and airside frontends plus the gateway, API
# and worker inside the single container. The image is pulled by the
# release-tag digest below and verified against it before use, so an
# update can never silently swap in an unreviewed image. Postgres and Redis
# data persist in the named Docker volumes llmgateway_postgres and
# llmgateway_redis (upstream warns against bind-mounting a host directory
# onto /var/lib/postgresql/data: initdb needs to set permissions there).
LLMGATEWAY_IMAGE="ghcr.io/theopenco/llmgateway-unified"
LLMGATEWAY_VERSION="v1.30.0"
LLMGATEWAY_INDEX_DIGEST="sha256:4e471736f0337d06d12d7f8fdd0e43a95292cd1edf2c3b5d60cb87dc97f0a7c5"
LLMGATEWAY_ENV_FILE="/etc/llmgateway/llmgateway.env"
LLMGATEWAY_COMPOSE_DIR="/opt/llmgateway"

msg_info "Creating LLM Gateway Updater"
cat <<'EOF' >/usr/local/bin/llmgateway-update
#!/usr/bin/env bash
# Pulls the pinned LLM Gateway unified image, verifies it against the
# release digest recorded at install time, and recreates the container.
# Postgres/Redis live in the named Docker volumes, so they survive the
# recreate untouched; the env file (/etc/llmgateway/llmgateway.env) is
# never rewritten here.
# Usage: llmgateway-update [latest | vX.Y.Z]
set -euo pipefail

IMAGE="ghcr.io/theopenco/llmgateway-unified"
ENV_FILE="/etc/llmgateway/llmgateway.env"
COMPOSE_DIR="/opt/llmgateway"
INDEX_DIGEST="sha256:4e471736f0337d06d12d7f8fdd0e43a95292cd1edf2c3b5d60cb87dc97f0a7c5"

# Digest pinning is the install-time contract. Refreshing it is a deliberate
# manual step: edit INDEX_DIGEST (and the copy in the install script)
# together after reviewing the new release, then re-run this updater.
if [[ "${1:-latest}" == "latest" ]]; then
  echo "Pulling ${IMAGE}@${INDEX_DIGEST}"
  docker pull "${IMAGE}@${INDEX_DIGEST}"
else
  echo "ERROR: this updater only follows the pinned release digest; refusing to pull ${1}" >&2
  exit 1
fi

cd "${COMPOSE_DIR}"
docker compose up -d --force-recreate

# The unified container runs supervisord; the UI on 3002 is the readiness
# signal. Give first-boot initdb/migrations time to settle.
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 http://127.0.0.1:3002/ >/dev/null 2>&1; then
    echo "LLM Gateway is up on port 3002"
    exit 0
  fi
  sleep 10
done
echo "ERROR: LLM Gateway did not answer on port 3002; check: docker logs llmgateway" >&2
exit 1
EOF
chmod +x /usr/local/bin/llmgateway-update
msg_ok "Created LLM Gateway Updater"

msg_info "Creating LLM Gateway Environment"
mkdir -p "$(dirname "$LLMGATEWAY_ENV_FILE")" "$LLMGATEWAY_COMPOSE_DIR"
# The env file holds every secret the stack needs: AUTH_SECRET (session
# signing), GATEWAY_API_KEY_HASH_SECRET (hashes logged provider keys and
# encrypts BYOK provider tokens at rest) and LLM_VIDEO_CONTENT_JWT_SECRET
# (signs short-lived video playback URLs) are generated once here and must
# never rotate afterwards or existing sessions/provider ciphertexts break.
# Provider keys stay EMPTY until you fill in the ones you use — never commit
# a real key anywhere. The file is root-only (mode 600); docker compose
# reads it via env_file, and the updater never rewrites it.
if [[ ! -f "$LLMGATEWAY_ENV_FILE" ]]; then
  llmgateway_auth_secret="$(openssl rand -base64 32 | tr -d '\n')"
  llmgateway_hash_secret="$(openssl rand -base64 32 | tr -d '\n')"
  llmgateway_video_secret="$(openssl rand -base64 32 | tr -d '\n')"
  llmgateway_postgres_password="$(openssl rand -hex 32)"
  cat >"$LLMGATEWAY_ENV_FILE" <<EOF
# LLM Gateway secrets and provider keys. Loaded by docker compose
# (env_file) into the unified container. Root-only (mode 600): never
# commit a copy of this file anywhere.
# Required, generated at install — do NOT rotate:
#   AUTH_SECRET                 signs sessions (dashboard login)
#   GATEWAY_API_KEY_HASH_SECRET hashes logged provider keys and encrypts
#                               BYOK provider tokens at rest
AUTH_SECRET=${llmgateway_auth_secret}
GATEWAY_API_KEY_HASH_SECRET=${llmgateway_hash_secret}
# Signs the short-lived playback URLs handed out for generated videos
# (required by .env.unified.example whenever video generation is enabled).
LLM_VIDEO_CONTENT_JWT_SECRET=${llmgateway_video_secret}
# Postgres password for the image's internal database (llmgateway-postgres
# volume). Generated at install; changing it later requires ALTER USER
# inside the database to match.
POSTGRES_PASSWORD=${llmgateway_postgres_password}
# Provider API keys (LLM_*). Empty = not configured. Fill in the providers
# you use, then restart: llmgateway-update
LLM_OPENAI_API_KEY=
LLM_ANTHROPIC_API_KEY=
LLM_GOOGLE_AI_STUDIO_API_KEY=
LLM_GOOGLE_VERTEX_API_KEY=
LLM_GOOGLE_CLOUD_PROJECT=
LLM_GOOGLE_VERTEX_REGION=global
LLM_TOGETHER_AI_API_KEY=
LLM_MISTRAL_API_KEY=
LLM_GROQ_API_KEY=
LLM_DEEPSEEK_API_KEY=
LLM_X_AI_API_KEY=
EOF
  chmod 600 "$LLMGATEWAY_ENV_FILE"
fi
msg_ok "Created LLM Gateway Environment"

msg_info "Creating LLM Gateway Compose File"
cat >"$LLMGATEWAY_COMPOSE_DIR/compose.yaml" <<EOF
name: llmgateway

services:
  llmgateway:
    container_name: llmgateway
    # Pinned by release digest (verified against the registry index below
    # before first start); llmgateway-update recreates from this same pin.
    image: ${LLMGATEWAY_IMAGE}@${LLMGATEWAY_INDEX_DIGEST}
    restart: unless-stopped
    env_file:
      - ${LLMGATEWAY_ENV_FILE}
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
      - llmgateway_postgres:/var/lib/postgresql/data
      - llmgateway_redis:/var/lib/redis

volumes:
  llmgateway_postgres:
  llmgateway_redis:
EOF
msg_ok "Created LLM Gateway Compose File"

msg_info "Pulling LLM Gateway Image"
# Fail closed: resolve the index digest from the registry and refuse to
# start anything whose digest differs from the pinned release digest.
llmgateway_token="$(curl -fsSL --proto '=https' --tlsv1.2 'https://ghcr.io/token?service=ghcr.io&scope=repository:theopenco/llmgateway-unified:pull' | jq -r .token)"
llmgateway_resolved_digest="$(curl -fsSI -H "Authorization: Bearer ${llmgateway_token}" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json' "https://ghcr.io/v2/theopenco/llmgateway-unified/manifests/${LLMGATEWAY_VERSION}" | tr -d '\r' | awk 'tolower($0) ~ /^docker-content-digest:/ {print $2; exit}')"
[[ "$llmgateway_resolved_digest" == "$LLMGATEWAY_INDEX_DIGEST" ]] || {
  msg_error "Registry digest mismatch for ${LLMGATEWAY_IMAGE}:${LLMGATEWAY_VERSION} (resolved: ${llmgateway_resolved_digest:-none}, pinned: ${LLMGATEWAY_INDEX_DIGEST}); refusing to install an unverified image!"
  exit 1
}
$STD docker pull "${LLMGATEWAY_IMAGE}@${LLMGATEWAY_INDEX_DIGEST}"
msg_ok "Pulled LLM Gateway Image"

msg_info "Starting LLM Gateway"
$STD docker compose -f "$LLMGATEWAY_COMPOSE_DIR/compose.yaml" up -d
msg_ok "Started LLM Gateway"

msg_info "Waiting for LLM Gateway"
llmgateway_ready=""
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 http://127.0.0.1:3002/ >/dev/null 2>&1; then
    llmgateway_ready="yes"
    break
  fi
  sleep 10
done
[[ -n "$llmgateway_ready" ]] || {
  msg_error "LLM Gateway did not answer on port 3002; check: docker logs llmgateway"
  exit 1
}
msg_ok "LLM Gateway is answering on port 3002"

motd_ssh
customize
cleanup_lxc
