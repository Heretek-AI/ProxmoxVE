#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/FujiwaraChoki/supoclip

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SupoClip upstream self-hosting path (README "Quick Start" and
# docs/setup.md: "Docker is the intended path"): clone the repository,
# fill in .env, then `docker-compose up -d` / `./start.sh`. The stack
# builds five services from source (frontend Next.js, backend FastAPI,
# worker, postgres:15-alpine, redis:7-alpine); there are no published
# releases or prebuilt images to pin instead. This installer therefore
# clones upstream and checks out the pinned commit below (upstream
# main at install-script authoring time, re-verified before this PR),
# then builds the documented Compose stack:
#   frontend  127.0.0.1:${FRONTEND_PORT:-3107}:3107  (loopback only,
#             exactly as upstream binds it - see the access notes)
#   backend   127.0.0.1:8000:8000                    (loopback only)
#   worker / postgres / redis                        (internal)
# State lives in the named volumes uploads/clips/redis_data/
# postgres_data plus the operator-edited /opt/supoclip/.env.
SUPOCLIP_COMMIT="1fec29753466f14b102ee25f2d46a7e370cbbc84"
SUPOCLIP_DIR="/opt/supoclip"
SUPOCLIP_PORT="3107"
SUPOCLIP_REPO_URL="https://github.com/FujiwaraChoki/supoclip.git"

# --- Validate operator-supplied provider values before installing ---
# The LLM value is written verbatim into .env and read by upstream;
# restrict it to the provider prefixes upstream's own start.sh accepts
# so a typo (or an injected extra .env line) fails here, not at render
# time. The mapped provider key lands in the variable upstream's
# backend reads for that provider; ollama needs no cloud key.
SUPOCLIP_LLM="${var_supoclip_llm:-}"
if [[ -n "$SUPOCLIP_LLM" ]] &&
  [[ ! "$SUPOCLIP_LLM" =~ ^[A-Za-z0-9._~+/@%=:-]+$ ]]; then
  msg_error "Invalid var_supoclip_llm: expected a single token like google-gla:<model> with no whitespace or quotes, or leave empty and edit /opt/supoclip/.env after install"
  exit 1
fi
SUPOCLIP_LLM_KEY_NAME=""
case "$SUPOCLIP_LLM" in
"" | ollama:*)
  SUPOCLIP_LLM_KEY_NAME=""
  ;;
google:* | google-gla:*)
  SUPOCLIP_LLM_KEY_NAME="GOOGLE_API_KEY"
  ;;
openai:* | openai-responses:*)
  SUPOCLIP_LLM_KEY_NAME="OPENAI_API_KEY"
  ;;
anthropic:*)
  SUPOCLIP_LLM_KEY_NAME="ANTHROPIC_API_KEY"
  ;;
openrouter:*)
  SUPOCLIP_LLM_KEY_NAME="OPENROUTER_API_KEY"
  ;;
*)
  msg_error "Invalid var_supoclip_llm '${SUPOCLIP_LLM}': expected a value like google-gla:<model>, openai:<model>, anthropic:<model>, openrouter:<vendor>/<model> or ollama:<model> (see upstream docs/configuration.md), or leave it empty and edit /opt/supoclip/.env after install"
  exit 1
  ;;
esac
if [[ "$SUPOCLIP_LLM" == ollama:* ]] && [[ "$SUPOCLIP_LLM" != ollama:?* ]]; then
  msg_error "Invalid var_supoclip_llm '${SUPOCLIP_LLM}': ollama needs a model name, e.g. ollama:gpt-oss:20b"
  exit 1
fi

# Provider keys land in /opt/supoclip/.env (mode 600). Restrict them to
# a dotenv-safe allowlist so a value can never break out of its
# KEY=value line; anything else can be edited into .env directly.
SUPOCLIP_ASSEMBLYAI_KEY="${var_supoclip_assemblyai_api_key:-}"
if [[ -n "$SUPOCLIP_ASSEMBLYAI_KEY" ]] &&
  [[ ! "$SUPOCLIP_ASSEMBLYAI_KEY" =~ ^[A-Za-z0-9._~+/@%=-]{1,512}$ ]]; then
  msg_error "Invalid var_supoclip_assemblyai_api_key: expected a whitespace/quote-free API key, or leave empty and edit /opt/supoclip/.env after install"
  exit 1
fi
SUPOCLIP_LLM_API_KEY="${var_supoclip_llm_api_key:-}"
if [[ -n "$SUPOCLIP_LLM_API_KEY" ]] &&
  [[ ! "$SUPOCLIP_LLM_API_KEY" =~ ^[A-Za-z0-9._~+/@%=-]{1,512}$ ]]; then
  msg_error "Invalid var_supoclip_llm_api_key: expected a whitespace/quote-free API key, or leave empty and edit /opt/supoclip/.env after install"
  exit 1
fi
if [[ -n "$SUPOCLIP_LLM_API_KEY" && -z "$SUPOCLIP_LLM_KEY_NAME" && -n "$SUPOCLIP_LLM" ]]; then
  msg_warn "var_supoclip_llm_api_key set but var_supoclip_llm uses ollama (no cloud key); the key will not be written - configure custom providers in ${SUPOCLIP_DIR}/.env directly"
fi

# Backend/worker images default to linux/amd64 in upstream's compose
# (CUDA wheels are amd64-only). This installer configures the
# CPU-only build (BACKEND_CPU_ONLY=true, upstream's template default
# for CPU hosts), which also has a native arm64 variant; select it by
# host architecture instead of silently emulating amd64 on arm64.
SUPOCLIP_PLATFORM="linux/amd64"
case "$(uname -m)" in
aarch64 | arm64)
  SUPOCLIP_PLATFORM="linux/arm64"
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; it also
# enables and starts docker.
setup_docker

msg_info "Installing SupoClip (pinned commit ${SUPOCLIP_COMMIT})"
if [[ -d "${SUPOCLIP_DIR}/.git" ]]; then
  # Reinstall over an existing clone: roll the source tree to the
  # pinned commit but never touch the operator's .env (untracked, and
  # skipped explicitly below on the config step too).
  git -C "$SUPOCLIP_DIR" fetch origin main || {
    msg_error "Failed to fetch SupoClip updates into ${SUPOCLIP_DIR}"
    exit 1
  }
  git -C "$SUPOCLIP_DIR" checkout "$SUPOCLIP_COMMIT" || {
    msg_error "Failed to check out the pinned SupoClip commit ${SUPOCLIP_COMMIT}"
    exit 1
  }
else
  rm -rf "$SUPOCLIP_DIR"
  git clone "$SUPOCLIP_REPO_URL" "$SUPOCLIP_DIR" || {
    msg_error "Failed to clone SupoClip from ${SUPOCLIP_REPO_URL}"
    exit 1
  }
  git -C "$SUPOCLIP_DIR" checkout "$SUPOCLIP_COMMIT" || {
    msg_error "Failed to check out the pinned SupoClip commit ${SUPOCLIP_COMMIT}"
    exit 1
  }
fi
SUPOCLIP_CHECKED_OUT="$(git -C "$SUPOCLIP_DIR" rev-parse HEAD)"
if [[ "$SUPOCLIP_CHECKED_OUT" != "$SUPOCLIP_COMMIT" ]]; then
  msg_error "SupoClip checkout is ${SUPOCLIP_CHECKED_OUT}, expected the pinned ${SUPOCLIP_COMMIT}; refusing to continue"
  exit 1
fi
msg_ok "Installed SupoClip Source"

msg_info "Creating SupoClip Configuration"
# .env holds provider keys and the generated auth/redis secrets:
# write it mode 600 under umask 077 and never overwrite an existing
# file (a reinstall keeps the secrets the existing volumes and
# accounts were started with). Values follow upstream's template
# (.env.example) for a loopback self-host: FRONTEND_PORT=3107,
# SELF_HOST=true, CPU-only backend build for this host's platform.
# Streaming/Stripe/S3/analytics keys stay unset (upstream defaults to
# empty in compose) until the operator adds them here.
if [[ ! -f "${SUPOCLIP_DIR}/.env" ]]; then
  SUPOCLIP_BETTER_AUTH_SECRET="$(openssl rand -hex 32)" || {
    msg_error "Failed to generate the Better Auth secret"
    exit 1
  }
  SUPOCLIP_BACKEND_AUTH_SECRET="$(openssl rand -hex 32)" || {
    msg_error "Failed to generate the backend auth secret"
    exit 1
  }
  SUPOCLIP_ENCRYPTION_KEY="$(openssl rand -hex 32)" || {
    msg_error "Failed to generate the settings encryption key"
    exit 1
  }
  SUPOCLIP_REDIS_PASSWORD="$(openssl rand -hex 32)" || {
    msg_error "Failed to generate the Redis password"
    exit 1
  }
  for secret in "$SUPOCLIP_BETTER_AUTH_SECRET" "$SUPOCLIP_BACKEND_AUTH_SECRET" "$SUPOCLIP_ENCRYPTION_KEY" "$SUPOCLIP_REDIS_PASSWORD"; do
    if [[ ! "$secret" =~ ^[0-9a-f]{64}$ ]]; then
      msg_error "Generated SupoClip secret has an unexpected shape"
      exit 1
    fi
  done
  (
    umask 077
    cat <<EOF >"${SUPOCLIP_DIR}/.env"
# SupoClip self-host configuration (upstream .env.example, loopback
# defaults). Secrets - keep mode 600. After editing provider keys,
# restart with: systemctl restart supoclip
# Transcription (required to process video; upstream default is the
# AssemblyAI cloud API - alternatives assemblyai|soniox|whisper|
# youtube_captions per upstream docs/configuration.md):
TRANSCRIPTION_PROVIDER=assemblyai
ASSEMBLY_AI_API_KEY=${SUPOCLIP_ASSEMBLYAI_KEY}
# Clip-selection LLM (upstream docs/configuration.md):
LLM=${SUPOCLIP_LLM}
GOOGLE_API_KEY=
OPENAI_API_KEY=
ANTHROPIC_API_KEY=
OPENROUTER_API_KEY=
# CPU-only backend/worker build for this host (upstream template).
BACKEND_CPU_ONLY=true
BACKEND_PLATFORM=${SUPOCLIP_PLATFORM}
# Loopback web/API origins (upstream template). If you put SupoClip
# behind a public reverse proxy, set these three to that HTTPS origin
# and rebuild the frontend (NEXT_PUBLIC_* are build-time values):
FRONTEND_PORT=${SUPOCLIP_PORT}
NEXT_PUBLIC_APP_URL=http://localhost:${SUPOCLIP_PORT}
BETTER_AUTH_URL=http://localhost:${SUPOCLIP_PORT}
CORS_ORIGINS=http://localhost:${SUPOCLIP_PORT}
SELF_HOST=true
# Generated auth/redis secrets (never committed; losing the
# encryption key makes saved provider settings unrecoverable):
BETTER_AUTH_SECRET=${SUPOCLIP_BETTER_AUTH_SECRET}
BACKEND_AUTH_SECRET=${SUPOCLIP_BACKEND_AUTH_SECRET}
APP_SETTINGS_ENCRYPTION_KEY=${SUPOCLIP_ENCRYPTION_KEY}
REDIS_PASSWORD=${SUPOCLIP_REDIS_PASSWORD}
EOF
  )
  # Route the optional install-time LLM key to the provider variable
  # for the selected LLM; the file stays mode 600 throughout.
  if [[ -n "$SUPOCLIP_LLM_KEY_NAME" && -n "$SUPOCLIP_LLM_API_KEY" ]]; then
    sed -i "s|^${SUPOCLIP_LLM_KEY_NAME}=.*|${SUPOCLIP_LLM_KEY_NAME}=${SUPOCLIP_LLM_API_KEY}|" "${SUPOCLIP_DIR}/.env"
  fi
  unset SUPOCLIP_BETTER_AUTH_SECRET SUPOCLIP_BACKEND_AUTH_SECRET SUPOCLIP_ENCRYPTION_KEY SUPOCLIP_REDIS_PASSWORD SUPOCLIP_LLM_API_KEY
  chmod 0600 "${SUPOCLIP_DIR}/.env"
else
  msg_warn "Preserving existing ${SUPOCLIP_DIR}/.env (provider keys and generated secrets unchanged)"
fi
msg_ok "Created SupoClip Configuration"

msg_info "Creating SupoClip Updater"
# Used by update_script in ct/supoclip.sh (/usr/bin/update). Upstream
# publishes no releases, so the updater fast-forwards the clone to
# origin/main, rebuilds and recreates the stack, and health-checks
# the frontend before reporting success: on any failure it resets
# the tracked source tree to the previous commit (.env is untracked
# and untouched) and rebuilds that, so a bad upstream commit cannot
# leave the container permanently down.
cat >"${SUPOCLIP_DIR}/supoclip-update" <<'UPDATEEOF'
#!/usr/bin/env bash
# SupoClip updater: fast-forward the clone to upstream main, rebuild
# the Compose stack, and roll back to the previous commit on failure.
set -euo pipefail

APP_DIR="/opt/supoclip"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"

[[ -f "$COMPOSE_FILE" && -f "$ENV_FILE" && -d "${APP_DIR}/.git" ]] || {
  echo "supoclip-update: no SupoClip installation found at ${APP_DIR}" >&2
  exit 1
}
for tool in curl docker git; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "supoclip-update: required tool not found: ${tool}" >&2
    exit 1
  }
done
cd "$APP_DIR" || exit 1

previous_commit="$(git rev-parse HEAD)"
git fetch origin main || {
  echo "supoclip-update: failed to fetch upstream; leaving SupoClip untouched" >&2
  exit 1
}
latest_commit="$(git rev-parse origin/main)"
if [[ "$previous_commit" == "$latest_commit" ]]; then
  echo "SupoClip already at upstream ${latest_commit}; nothing to do."
  exit 0
fi

check_web_ready() {
  for _ in $(seq 1 60); do
    if curl -fsS --max-time 5 "http://127.0.0.1:3107/api/auth/get-session" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

rollback() {
  echo "supoclip-update: update failed; restoring SupoClip at ${previous_commit}" >&2
  if ! git reset --hard "$previous_commit" >/dev/null 2>&1; then
    echo "supoclip-update: ERROR: could not reset the source tree to ${previous_commit}" >&2
    return 1
  fi
  if ! docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" up -d --build --remove-orphans >/dev/null 2>&1; then
    echo "supoclip-update: ERROR: previous SupoClip sources failed to rebuild" >&2
    return 1
  fi
  if ! check_web_ready; then
    echo "supoclip-update: ERROR: previous SupoClip stack did not become healthy" >&2
    return 1
  fi
  echo "supoclip-update: rolled back to ${previous_commit}" >&2
}

echo "Updating SupoClip ${previous_commit} -> ${latest_commit}"
if ! git pull --ff-only origin main; then
  echo "supoclip-update: fast-forward pull failed" >&2
  rollback || true
  exit 1
fi
if ! docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" up -d --build --remove-orphans; then
  echo "supoclip-update: failed to rebuild/start SupoClip ${latest_commit}" >&2
  rollback || true
  exit 1
fi
if ! check_web_ready; then
  echo "supoclip-update: SupoClip ${latest_commit} did not become healthy on port 3107" >&2
  rollback || true
  exit 1
fi
echo "Updated SupoClip to ${latest_commit}"
UPDATEEOF
chmod 0750 "${SUPOCLIP_DIR}/supoclip-update"
bash -n "${SUPOCLIP_DIR}/supoclip-update" || {
  msg_error "SupoClip updater failed its syntax check"
  exit 1
}
msg_ok "Created SupoClip Updater"

msg_info "Creating systemd service"
cat >/etc/systemd/system/supoclip.service <<'SVCEOF'
[Unit]
Description=SupoClip (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/supoclip
ExecStart=/usr/bin/docker compose -f /opt/supoclip/docker-compose.yml --env-file /opt/supoclip/.env up -d --remove-orphans
ExecStop=/usr/bin/docker compose -f /opt/supoclip/docker-compose.yml --env-file /opt/supoclip/.env down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Validating SupoClip Compose Configuration"
$STD docker compose -f "${SUPOCLIP_DIR}/docker-compose.yml" --env-file "${SUPOCLIP_DIR}/.env" config -q || {
  msg_error "SupoClip compose configuration is invalid; refusing to start"
  exit 1
}
msg_ok "Validated SupoClip Compose Configuration"

# README quick start builds the stack from source (`docker-compose
# up -d --build` / ./start.sh); the first build compiles the Next.js
# frontend and the CPU-only backend/worker images and can take
# several minutes. Run it in plain view (no $STD) so build progress
# and failures are visible in the install log.
msg_info "Building and Starting SupoClip (Patience)"
if ! (cd "$SUPOCLIP_DIR" && docker compose -f docker-compose.yml --env-file .env up -d --build --remove-orphans); then
  msg_error "SupoClip build/start failed; check: docker compose -f ${SUPOCLIP_DIR}/docker-compose.yml --env-file ${SUPOCLIP_DIR}/.env logs --tail 100"
  exit 1
fi
$STD systemctl enable supoclip || {
  msg_error "Failed to enable the SupoClip service"
  exit 1
}
msg_ok "Started SupoClip"

# Bounded readiness probe: upstream's own frontend healthcheck hits
# /api/auth/get-session (exercises Better Auth + Prisma, not only the
# static landing page). The development-target frontend compiles
# routes on first hit, so allow several minutes on a fresh build.
msg_info "Waiting for SupoClip Web UI"
supoclip_web_ready=0
supoclip_deadline=$((SECONDS + 600))
while ((SECONDS < supoclip_deadline)); do
  if curl -fsS --max-time 10 "http://127.0.0.1:${SUPOCLIP_PORT}/api/auth/get-session" >/dev/null 2>&1; then
    supoclip_web_ready=1
    break
  fi
  sleep 5
done
if [[ "$supoclip_web_ready" -ne 1 ]]; then
  docker compose -f "${SUPOCLIP_DIR}/docker-compose.yml" --env-file "${SUPOCLIP_DIR}/.env" logs --tail 100 frontend backend 2>/dev/null || true
  msg_error "SupoClip did not become ready on port ${SUPOCLIP_PORT} (check: docker compose -f ${SUPOCLIP_DIR}/docker-compose.yml logs --tail 100; journalctl -u supoclip)"
  exit 1
fi
msg_ok "SupoClip Web UI is reachable"

motd_ssh
customize
cleanup_lxc
