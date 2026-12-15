#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCut-app/opencut-classic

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
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# Pinned upstream commit. The repository named in the request,
# OpenCut-app/OpenCut, is being rewritten from the ground up: its README
# documents only dev servers (proto/moon: web on 5173, api on 8787) and
# Cloudflare Workers deployments (apps/web + apps/api wrangler.jsonc,
# custom domain new.opencut.app) — there is no Dockerfile, no compose
# file and no self-host install path in that repository (verified
# 2026-12-15: code search for Dockerfile/docker-compose returns nothing,
# releases v0.1.0-v0.3.0 carry no assets). The previous codebase lives in
# OpenCut-app/opencut-classic (archived, no longer maintained, README:
# "Self-Hosting with Docker: docker compose up -d", app on port 3100) and
# is what opencut.app still runs. This installer therefore deploys that
# classic codebase, pinned to an exact commit. Re-verify the SHA and the
# image digests below against upstream before bumping.
OPENCUT_CLASSIC_SHA="cf5e79e919144200294fb9fed22a222592a0aeea"
OPENCUT_REPO_URL="https://github.com/OpenCut-app/opencut-classic.git"
OPENCUT_DIR="/opt/opencut"
# Digest pins for the three pulled images in the upstream compose file
# (postgres:17, redis:7-alpine, hiett/serverless-redis-http:latest,
# digests from Docker Hub on 2026-12-15). The web image is built locally
# from apps/web/Dockerfile, so it needs no pin.
OPENCUT_POSTGRES_DIGEST="sha256:97fb53376be3e4fb1a8a61421daa69dcc3bf2fa39bda3259f5245f9a455af1a9"
OPENCUT_REDIS_DIGEST="sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe"
OPENCUT_SRH_DIGEST="sha256:5b0bb9239fce53abf87b2018a7a0deb9ec7bd900c5360738fe5fbeeb426f9150"

# Patch the secrets and image pins into the local copy of the upstream
# compose file. Every pattern also matches its own patched output, so
# opencut_patch_compose is idempotent and can be re-run by the update
# helper after a fresh checkout resets the tracked compose file. All
# generated secrets are lowercase hex (openssl rand -hex), so they are
# safe in sed replacements and in the DATABASE_URL password slot.
opencut_patch_compose() {
  local compose="${OPENCUT_DIR}/docker-compose.yml"
  local pg_pass="${OPENCUT_POSTGRES_PASSWORD:?OPENCUT_POSTGRES_PASSWORD unset}"
  local auth_secret="${OPENCUT_BETTER_AUTH_SECRET:?OPENCUT_BETTER_AUTH_SECRET unset}"
  local srh_token="${OPENCUT_SRH_TOKEN:?OPENCUT_SRH_TOKEN unset}"
  local site_url="${OPENCUT_SITE_URL:?OPENCUT_SITE_URL unset}"
  sed -i -E \
    -e "s|POSTGRES_PASSWORD: [^[:space:]]*|POSTGRES_PASSWORD: ${pg_pass}|" \
    -e "s|postgresql://opencut:[^@[:space:]]*@db|postgresql://opencut:${pg_pass}@db|" \
    -e "s|BETTER_AUTH_SECRET=[^[:space:]]*|BETTER_AUTH_SECRET=${auth_secret}|" \
    -e "s|SRH_TOKEN: [^[:space:]]*|SRH_TOKEN: ${srh_token}|" \
    -e "s|UPSTASH_REDIS_REST_TOKEN=[^[:space:]]*|UPSTASH_REDIS_REST_TOKEN=${srh_token}|" \
    -e "s|NEXT_PUBLIC_SITE_URL=[^[:space:]]*|NEXT_PUBLIC_SITE_URL=${site_url}|" \
    -e "s|postgres:17(@sha256:[0-9a-f]+)?|postgres@${OPENCUT_POSTGRES_DIGEST}|" \
    -e "s|redis:7-alpine(@sha256:[0-9a-f]+)?|redis@${OPENCUT_REDIS_DIGEST}|" \
    -e "s|hiett/serverless-redis-http:latest(@sha256:[0-9a-f]+)?|hiett/serverless-redis-http@${OPENCUT_SRH_DIGEST}|" \
    "$compose"
  # The upstream compose ships placeholder secrets (opencut/opencut DB
  # credentials, "your-production-secret-key-here", "example_token").
  # Refuse to continue if any placeholder survived the patch.
  if grep -Eq 'your-production-secret-key-here|example_token|opencut:opencut@' "$compose"; then
    msg_error "Upstream placeholder secrets survived patching in ${compose}; refusing to install."
    return 1
  fi
}

msg_info "Installing OpenCut ${OPENCUT_CLASSIC_SHA:0:12}"
install -d -m 0755 "$OPENCUT_DIR"
git clone --quiet "$OPENCUT_REPO_URL" "$OPENCUT_DIR"
if ! git -C "$OPENCUT_DIR" checkout --quiet "$OPENCUT_CLASSIC_SHA"; then
  msg_error "Failed to check out pinned OpenCut classic commit ${OPENCUT_CLASSIC_SHA}."
  exit 1
fi
if [[ "$(git -C "$OPENCUT_DIR" rev-parse HEAD)" != "$OPENCUT_CLASSIC_SHA" ]]; then
  msg_error "Checked-out OpenCut classic commit does not match the pin ${OPENCUT_CLASSIC_SHA}; refusing to install."
  exit 1
fi
msg_ok "Installed OpenCut source"

msg_info "Generating Secrets"
OPENCUT_POSTGRES_PASSWORD="$(openssl rand -hex 24)"
OPENCUT_BETTER_AUTH_SECRET="$(openssl rand -hex 32)"
OPENCUT_SRH_TOKEN="$(openssl rand -hex 32)"
# Persisted (mode 600) so the update helper can re-apply the same
# secrets after a fresh checkout; never committed anywhere.
(
  umask 077
  cat >"${OPENCUT_DIR}/.opencut-secrets" <<EOF
OPENCUT_POSTGRES_PASSWORD=${OPENCUT_POSTGRES_PASSWORD}
OPENCUT_BETTER_AUTH_SECRET=${OPENCUT_BETTER_AUTH_SECRET}
OPENCUT_SRH_TOKEN=${OPENCUT_SRH_TOKEN}
EOF
)
chmod 600 "${OPENCUT_DIR}/.opencut-secrets"
msg_ok "Generated Secrets"

OPENCUT_SITE_IP="${LOCAL_IP:-$(hostname -I | awk '{print $1}')}"
OPENCUT_SITE_URL="http://${OPENCUT_SITE_IP}:3100"

msg_info "Patching Compose Configuration"
opencut_patch_compose || exit 1

# Upstream publishes db (5432), redis (6379) and serverless-redis-http
# (8079) on the host. Only the web UI (3100) belongs on the LAN; the
# override (auto-loaded by compose, untracked so it survives checkouts)
# strips the other host port mappings while the services stay reachable
# on the internal compose network.
cat >"${OPENCUT_DIR}/docker-compose.override.yml" <<'OVEREOF'
services:
  db:
    ports: !override []
  redis:
    ports: !override []
  serverless-redis-http:
    ports: !override []
OVEREOF

# Optional Freesound keys (sound search); empty keeps compose quiet.
: >"${OPENCUT_DIR}/.env"
printf 'FREESOUND_CLIENT_ID=\nFREESOUND_API_KEY=\n' >>"${OPENCUT_DIR}/.env"
msg_ok "Patched Compose Configuration"

# Re-download/updater used by update_script in ct/opencut.sh. It moves
# the checkout to the tip of upstream main (the classic repo is
# archived, so this is normally a no-op), re-applies the secret/digest
# patch with the persisted secrets, rewrites the port override, and
# rebuilds/recreates the stack. Data lives in the postgres_data volume,
# so no data backup step is needed here.
cat >"${OPENCUT_DIR}/opencut-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/opencut
# shellcheck disable=SC1091
source /opt/opencut/.opencut-secrets
OPENCUT_SITE_IP="$(hostname -I | awk '{print $1}')"
OPENCUT_SITE_URL="http://${OPENCUT_SITE_IP}:3100"
OPENCUT_POSTGRES_DIGEST="sha256:97fb53376be3e4fb1a8a61421daa69dcc3bf2fa39bda3259f5245f9a455af1a9"
OPENCUT_REDIS_DIGEST="sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe"
OPENCUT_SRH_DIGEST="sha256:5b0bb9239fce53abf87b2018a7a0deb9ec7bd900c5360738fe5fbeeb426f9150"
if ! git fetch --quiet --depth 1 origin main; then
  printf 'git fetch failed; not updating.\n' >&2
  exit 1
fi
if ! git checkout --quiet -f FETCH_HEAD; then
  printf 'git checkout failed; not updating.\n' >&2
  exit 1
fi
compose="/opt/opencut/docker-compose.yml"
sed -i -E \
  -e "s|POSTGRES_PASSWORD: [^[:space:]]*|POSTGRES_PASSWORD: ${OPENCUT_POSTGRES_PASSWORD}|" \
  -e "s|postgresql://opencut:[^@[:space:]]*@db|postgresql://opencut:${OPENCUT_POSTGRES_PASSWORD}@db|" \
  -e "s|BETTER_AUTH_SECRET=[^[:space:]]*|BETTER_AUTH_SECRET=${OPENCUT_BETTER_AUTH_SECRET}|" \
  -e "s|SRH_TOKEN: [^[:space:]]*|SRH_TOKEN: ${OPENCUT_SRH_TOKEN}|" \
  -e "s|UPSTASH_REDIS_REST_TOKEN=[^[:space:]]*|UPSTASH_REDIS_REST_TOKEN=${OPENCUT_SRH_TOKEN}|" \
  -e "s|NEXT_PUBLIC_SITE_URL=[^[:space:]]*|NEXT_PUBLIC_SITE_URL=${OPENCUT_SITE_URL}|" \
  -e "s|postgres:17(@sha256:[0-9a-f]+)?|postgres@${OPENCUT_POSTGRES_DIGEST}|" \
  -e "s|redis:7-alpine(@sha256:[0-9a-f]+)?|redis@${OPENCUT_REDIS_DIGEST}|" \
  -e "s|hiett/serverless-redis-http:latest(@sha256:[0-9a-f]+)?|hiett/serverless-redis-http@${OPENCUT_SRH_DIGEST}|" \
  "$compose"
if grep -Eq 'your-production-secret-key-here|example_token|opencut:opencut@' "$compose"; then
  printf 'Upstream placeholder secrets survived patching; refusing to update.\n' >&2
  exit 1
fi
cat >"/opt/opencut/docker-compose.override.yml" <<'OVEREOF'
services:
  db:
    ports: !override []
  redis:
    ports: !override []
  serverless-redis-http:
    ports: !override []
OVEREOF
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u opencut.\n' >&2
  exit 1
fi
docker compose up -d --build --remove-orphans
UPDATEEOF
chmod +x "${OPENCUT_DIR}/opencut-update.src"

msg_info "Creating systemd service"
cat >/etc/systemd/system/opencut.service <<'SVCEOF'
[Unit]
Description=OpenCut video editor (classic, Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/opencut
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Building and Starting OpenCut (Patience)"
# No -f flag: with one, compose would not auto-load
# docker-compose.override.yml and the db/redis/srh host ports would be
# published. Run inside the project directory instead.
cd "$OPENCUT_DIR" || exit 1
$STD docker compose pull
$STD docker compose up -d --build --remove-orphans
$STD systemctl enable --now opencut
msg_ok "Started OpenCut"

# Operator reference for the generated stack secrets (root-only).
{
  echo "OpenCut (classic) stack secrets"
  echo "PostgreSQL password: ${OPENCUT_POSTGRES_PASSWORD}"
  echo "serverless-redis-http token: ${OPENCUT_SRH_TOKEN}"
  echo "Full secrets (incl. BETTER_AUTH_SECRET): ${OPENCUT_DIR}/.opencut-secrets"
  echo "The auth secret signs sessions: changing it logs every user out."
} >"$HOME/opencut.creds"
chmod 600 "$HOME/opencut.creds"

motd_ssh
customize
cleanup_lxc
