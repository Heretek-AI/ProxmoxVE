#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/every-app/open-seo

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenSEO upstream self-hosting paths (docs/SELF_HOSTING_DOCKER.md at
# v0.1.35): EveryApp on Cloudflare, Cloudflare directly, or Docker
# Compose with the prebuilt ghcr.io/every-app/open-seo-standalone image
# (celld runtime + RustFS storage + crawl gateway + nginx on
# 127.0.0.1:3001). There is no supported bare-metal Node install: the
# app is written for Cloudflare Workers (D1/KV/Durable Objects/
# Workflows), and the everyapp-release.tar.gz release asset is that
# Cloudflare bundle (release.json + .cloudflare/output workers + D1
# migrations), not a runnable server - it cannot run outside
# Cloudflare/EveryApp. This installer therefore deploys the documented
# standalone Docker Compose stack, pinned to upstream v0.1.35:
#   compose file  deploy/standalone/compose.yaml at tag v0.1.35,
#                 SHA-256 recorded below (re-verify before bumping)
#   app image     ghcr.io/every-app/open-seo-standalone:v0.1.35
#                 (OPENSEO_IMAGE in /opt/openseo/.env; the compose
#                 file pins rustfs/rustfs and nginx by digest)
# Data lives in the named volumes storage/runtime/config/web-config.
OPENSEO_VERSION="0.1.35"
OPENSEO_TAG="v${OPENSEO_VERSION}"
OPENSEO_IMAGE="ghcr.io/every-app/open-seo-standalone:${OPENSEO_TAG}"
OPENSEO_COMPOSE_URL="https://raw.githubusercontent.com/every-app/open-seo/${OPENSEO_TAG}/deploy/standalone/compose.yaml"
OPENSEO_COMPOSE_SHA256="5f3825524544151d2e8895ad7664f3e4b4c107ac7a5504da82c2a5624b03771d"
OPENSEO_DIR="/opt/openseo"
OPENSEO_PORT="3001"

# --- Validate operator-supplied values before installing anything ---
# Upstream's init (scripts/celld/runtime/configure.mjs) refuses a
# BETTER_AUTH_URL that is not an HTTPS origin, except on loopback, so
# the default is http://localhost:3001 and a public URL must be https.
OPENSEO_PUBLIC_URL="${var_openseo_public_url:-}"
OPENSEO_BETTER_AUTH_URL="http://localhost:${OPENSEO_PORT}"
if [[ -n "$OPENSEO_PUBLIC_URL" ]]; then
  if [[ ! "$OPENSEO_PUBLIC_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] ||
    [[ "$OPENSEO_PUBLIC_URL" == *".."* ]] ||
    [[ "$OPENSEO_PUBLIC_URL" == "https://."* ]] ||
    [[ "$OPENSEO_PUBLIC_URL" == *"." ]] ||
    [[ "$OPENSEO_PUBLIC_URL" == *"-."* ]] ||
    [[ "$OPENSEO_PUBLIC_URL" == *".-"* ]]; then
    msg_error "Invalid var_openseo_public_url '${OPENSEO_PUBLIC_URL}': expected an https:// origin with no path (e.g. https://seo.example.com); plain HTTP is only accepted by upstream on loopback"
    exit 1
  fi
  # Only a trailing :port after the host counts; the scheme colon in
  # https:// must not be mistaken for one.
  if [[ "$OPENSEO_PUBLIC_URL" =~ :([0-9]+)$ ]]; then
    OPENSEO_URL_PORT="${BASH_REMATCH[1]}"
    if [[ "$OPENSEO_URL_PORT" -lt 1 ]] || [[ "$OPENSEO_URL_PORT" -gt 65535 ]]; then
      msg_error "Invalid port in var_openseo_public_url '${OPENSEO_PUBLIC_URL}'"
      exit 1
    fi
  fi
  OPENSEO_BETTER_AUTH_URL="$OPENSEO_PUBLIC_URL"
fi

OPENSEO_AUTH_MODE="${var_openseo_auth_mode:-password}"
if [[ "$OPENSEO_AUTH_MODE" != "password" && "$OPENSEO_AUTH_MODE" != "local_noauth" ]]; then
  msg_error "Invalid var_openseo_auth_mode '${OPENSEO_AUTH_MODE}': expected 'password' (default) or 'local_noauth'"
  exit 1
fi
if [[ "$OPENSEO_AUTH_MODE" == "local_noauth" ]]; then
  msg_warn "AUTH_MODE=local_noauth runs OpenSEO without sign-in as one admin user; upstream requires a private network or your own authenticated proxy in front of it"
fi

# Secrets land in /opt/openseo/.env (mode 600). Restrict exported
# values to a dotenv-safe allowlist so a value can never break out of
# its KEY=value line; anything else can be edited into .env directly.
OPENSEO_STORAGE_SECRET_KEY="${var_openseo_storage_secret_key:-}"
if [[ -n "$OPENSEO_STORAGE_SECRET_KEY" ]] &&
  [[ ! "$OPENSEO_STORAGE_SECRET_KEY" =~ ^[A-Za-z0-9._~+/@%=-]{32,128}$ ]]; then
  msg_error "Invalid var_openseo_storage_secret_key: expected 32-128 chars of [A-Za-z0-9._~+/@%=-] (e.g. openssl rand -hex 32), or leave empty to generate one"
  exit 1
fi
OPENSEO_DATAFORSEO_API_KEY="${var_openseo_dataforseo_api_key:-}"
if [[ -n "$OPENSEO_DATAFORSEO_API_KEY" ]] &&
  [[ ! "$OPENSEO_DATAFORSEO_API_KEY" =~ ^[A-Za-z0-9:/+=@._-]{1,512}$ ]]; then
  msg_error "Invalid var_openseo_dataforseo_api_key: expected the base64 or login:password form with no whitespace or quotes, or leave empty and edit /opt/openseo/.env after install"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; it also
# enables and starts docker.
setup_docker

msg_info "Installing OpenSEO ${OPENSEO_VERSION}"
install -d -m 0750 "$OPENSEO_DIR"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 5 --connect-timeout 30 --remove-on-error \
  -o "${OPENSEO_DIR}/docker-compose.yml.tmp" "$OPENSEO_COMPOSE_URL" || {
    msg_error "Failed to download the OpenSEO standalone compose file for ${OPENSEO_TAG}"
    exit 1
  }
if ! echo "${OPENSEO_COMPOSE_SHA256}  ${OPENSEO_DIR}/docker-compose.yml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded docker-compose.yml failed SHA-256 verification; refusing to install."
  rm -f "${OPENSEO_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${OPENSEO_DIR}/docker-compose.yml.tmp" "${OPENSEO_DIR}/docker-compose.yml"
chmod 0644 "${OPENSEO_DIR}/docker-compose.yml"

# Upstream binds nginx to 127.0.0.1 only, expecting a reverse proxy or
# tunnel in front. When the operator supplied a public HTTPS origin,
# bind all interfaces instead so that origin can actually reach the
# app; the HTTPS requirement above is what makes that safe to offer.
# The updater (/opt/openseo/openseo-update) reapplies the same rule
# based on BETTER_AUTH_URL in .env.
# On a reinstall the operator may omit var_openseo_public_url while the
# preserved .env still carries the public HTTPS origin. Derive the
# effective bind from that preserved file too (Compose-style unquoting,
# never sourced); fresh installs without a public origin stay loopback.
OPENSEO_EFFECTIVE_PUBLIC_URL="$OPENSEO_PUBLIC_URL"
OPENSEO_PRESERVED_ENV="${OPENSEO_DIR}/.env"
if [[ -z "$OPENSEO_EFFECTIVE_PUBLIC_URL" && -r "$OPENSEO_PRESERVED_ENV" ]]; then
  OPENSEO_PRESERVED_AUTH_URL="$(grep -m1 '^BETTER_AUTH_URL=' "$OPENSEO_PRESERVED_ENV" 2>/dev/null | cut -d= -f2- || true)"
  OPENSEO_PRESERVED_AUTH_URL="${OPENSEO_PRESERVED_AUTH_URL%\"}"
  OPENSEO_PRESERVED_AUTH_URL="${OPENSEO_PRESERVED_AUTH_URL#\"}"
  OPENSEO_PRESERVED_AUTH_URL="${OPENSEO_PRESERVED_AUTH_URL%\'}"
  OPENSEO_PRESERVED_AUTH_URL="${OPENSEO_PRESERVED_AUTH_URL#\'}"
  case "$OPENSEO_PRESERVED_AUTH_URL" in
  https://*) OPENSEO_EFFECTIVE_PUBLIC_URL="$OPENSEO_PRESERVED_AUTH_URL" ;;
  esac
fi
if [[ -n "$OPENSEO_EFFECTIVE_PUBLIC_URL" ]]; then
  sed -i 's|127.0.0.1:${PORT:-3001}:80|${PORT:-3001}:80|' "${OPENSEO_DIR}/docker-compose.yml"
  grep -q '"${PORT:-3001}:80"' "${OPENSEO_DIR}/docker-compose.yml" || {
    msg_error "Failed to rebind the OpenSEO web port for the public URL; refusing to install a loopback-only stack behind ${OPENSEO_EFFECTIVE_PUBLIC_URL}"
    exit 1
  }
  msg_warn "Public URL ${OPENSEO_EFFECTIVE_PUBLIC_URL} set: the web port is bound on all interfaces and auth requires this HTTPS origin. Put TLS termination for it in front of this container."
fi
msg_ok "Installed OpenSEO ${OPENSEO_VERSION}"

msg_info "Creating OpenSEO Configuration"
# .env holds the storage secret and provider keys: write it mode 600
# under umask 077 and never overwrite an existing file (reinstalls
# keep the storage credentials the existing volumes were started with).
if [[ ! -f "${OPENSEO_DIR}/.env" ]]; then
  if [[ -z "$OPENSEO_STORAGE_SECRET_KEY" ]]; then
    OPENSEO_STORAGE_SECRET_KEY="$(openssl rand -hex 32)" || {
      msg_error "Failed to generate the OpenSEO storage secret key"
      exit 1
    }
    [[ "$OPENSEO_STORAGE_SECRET_KEY" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Generated OpenSEO storage secret key has an unexpected shape"
      exit 1
    }
  fi
  (
    umask 077
    cat <<EOF >"${OPENSEO_DIR}/.env"
# OpenSEO standalone configuration (upstream deploy/standalone/.env at
# ${OPENSEO_TAG}). Secrets - keep mode 600. After editing, restart with:
#   systemctl restart openseo
# (the init service re-reads this file on every start; generated app
# secrets persist in the config volume.)
OPENSEO_IMAGE=${OPENSEO_IMAGE}
STORAGE_ACCESS_KEY=openseo
STORAGE_SECRET_KEY=${OPENSEO_STORAGE_SECRET_KEY}
AUTH_MODE=${OPENSEO_AUTH_MODE}
BETTER_AUTH_URL=${OPENSEO_BETTER_AUTH_URL}
PORT=${OPENSEO_PORT}
# Required for SEO data features: base64 of DataForSEO login:password,
# or set TREG_API_TOKEN instead. See upstream docs/DATAFORSEO_API_KEY.md.
DATAFORSEO_API_KEY=${OPENSEO_DATAFORSEO_API_KEY}
TREG_API_TOKEN=
# Optional SAM/AI features and integrations (upstream .env.example).
OPENROUTER_API_KEY=
OPENROUTER_BASE_URL=
OPENROUTER_MODEL=
GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=
GOOGLE_MAPS_API_KEY=
CONTEXT_API_KEY=
CRAWLER_ACCESS_SECRET=
EOF
  )
  chmod 0600 "${OPENSEO_DIR}/.env"
else
  msg_warn "Preserving existing ${OPENSEO_DIR}/.env (storage credentials and provider keys unchanged)"
fi
msg_ok "Created OpenSEO Configuration"

msg_info "Creating OpenSEO Updater"
# Used by update_script in ct/openseo.sh (/usr/bin/update). Resolves
# the latest upstream release, downloads that tag's standalone compose
# file, points OPENSEO_IMAGE at the matching standalone image tag,
# validates with docker compose config, pulls and recreates the
# stack, and only then reports success: any failure before the new
# stack is healthy restores the previous compose file and .env and
# brings the old stack back. The pinned v0.1.35 compose download is
# SHA-256 verified against the digest recorded in this installer;
# newer tags have no published checksum to verify against, so they
# are gated on the release-tag shape and compose validation instead.
cat >"${OPENSEO_DIR}/openseo-update" <<'UPDATEEOF'
#!/usr/bin/env bash
# OpenSEO standalone updater: bump the pinned compose stack to the
# latest upstream release tag and restart it, rolling back on failure.
set -euo pipefail

APP_DIR="/opt/openseo"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
PINNED_TAG="v0.1.35"
PINNED_COMPOSE_SHA256="5f3825524544151d2e8895ad7664f3e4b4c107ac7a5504da82c2a5624b03771d"

[[ -f "$COMPOSE_FILE" && -f "$ENV_FILE" ]] || {
  echo "openseo-update: no OpenSEO installation found at ${APP_DIR}" >&2
  exit 1
}
for tool in curl docker jq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "openseo-update: required tool not found: ${tool}" >&2
    exit 1
  }
done
cd "$APP_DIR" || exit 1

latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/every-app/open-seo/releases/latest" | jq -r '.tag_name // empty')"
[[ "$latest_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "openseo-update: could not resolve a valid latest OpenSEO release (got '${latest_tag}')" >&2
  exit 1
}

# Read dotenv values the way Compose does (strip one pair of matching
# surrounding quotes) without ever sourcing the operator-editable file.
env_value() {
  local raw
  raw="$(grep -m1 "^$1=" "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  if [[ ${#raw} -ge 2 ]]; then
    case "$raw" in
    \"*\") raw="${raw:1:-1}" ;;
    \'*\') raw="${raw:1:-1}" ;;
    esac
  fi
  printf '%s' "$raw"
}

current_image="$(env_value OPENSEO_IMAGE)"
current_tag="${current_image##*:}"
if [[ "$current_tag" == "$latest_tag" ]]; then
  echo "OpenSEO ${latest_tag} already installed; nothing to do."
  exit 0
fi

health_port="$(env_value PORT)"
[[ "$health_port" =~ ^[0-9]+$ ]] || health_port="3001"

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

echo "Downloading standalone compose file for OpenSEO ${latest_tag}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --max-time 120 \
  -o "${workdir}/docker-compose.yml" \
  "https://raw.githubusercontent.com/every-app/open-seo/${latest_tag}/deploy/standalone/compose.yaml"
if [[ "$latest_tag" == "$PINNED_TAG" ]]; then
  echo "${PINNED_COMPOSE_SHA256}  ${workdir}/docker-compose.yml" | sha256sum -c - >/dev/null 2>&1 || {
    echo "openseo-update: compose file for ${PINNED_TAG} failed SHA-256 verification; refusing to update" >&2
    exit 1
  }
fi

# Mirror the installer's bind rule: a public HTTPS BETTER_AUTH_URL
# needs the web port on all interfaces, loopback otherwise.
auth_url="$(env_value BETTER_AUTH_URL)"
case "$auth_url" in
https://*)
  sed -i 's|127.0.0.1:${PORT:-3001}:80|${PORT:-3001}:80|' "${workdir}/docker-compose.yml"
  ;;
esac

cp -a "$COMPOSE_FILE" "${workdir}/docker-compose.yml.bak"
cp -a "$ENV_FILE" "${workdir}/env.bak"

rollback() {
  echo "openseo-update: update failed; restoring previous OpenSEO stack" >&2
  # Check both restoration copies and the restart before clearing
  # recovery state: if any step fails (e.g. the filesystem went
  # read-only mid-update), rollback_pending stays 1 so the EXIT trap
  # preserves ${workdir} and its backups instead of deleting the
  # only remaining copies of the previous configuration.
  local rollback_failed=0
  if ! cp -a "${workdir}/docker-compose.yml.bak" "$COMPOSE_FILE"; then
    echo "openseo-update: ERROR: could not restore ${COMPOSE_FILE} from ${workdir}/docker-compose.yml.bak" >&2
    rollback_failed=1
  fi
  if ! cp -a "${workdir}/env.bak" "$ENV_FILE"; then
    echo "openseo-update: ERROR: could not restore ${ENV_FILE} from ${workdir}/env.bak" >&2
    rollback_failed=1
  fi
  if [[ "$rollback_failed" -eq 0 ]] && ! docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" up -d --remove-orphans >/dev/null 2>&1; then
    echo "openseo-update: ERROR: restored the previous config but the previous stack failed to restart" >&2
    rollback_failed=1
  fi
  if [[ "$rollback_failed" -ne 0 ]]; then
    rollback_pending=1
    echo "openseo-update: ERROR: rollback incomplete; backups preserved in ${workdir} (docker-compose.yml.bak, env.bak)" >&2
    echo "openseo-update: manual recovery: fix the error above, then run: cp -a ${workdir}/docker-compose.yml.bak ${COMPOSE_FILE} && cp -a ${workdir}/env.bak ${ENV_FILE} && docker compose -f ${COMPOSE_FILE} --env-file ${ENV_FILE} up -d --remove-orphans && rm -rf ${workdir}" >&2
    return 1
  fi
  rollback_pending=0
}

# Failure recovery must cover the config writes below: register the
# guard before the first live-file mutation and keep the backups until
# the health check succeeds, so a failed write cannot leave the new
# tag recorded in .env for a later run to treat as already installed.
rollback_pending=1
on_exit() {
  # Preserve the original exit status: an explicit "rollback; exit 1"
  # or an errexit abort must stay non-zero whether recovery succeeds
  # or fails, and the backup directory is removed only after a
  # successful rollback (rollback_pending cleared inside rollback).
  local exit_status=$?
  if [[ "${rollback_pending:-0}" == "1" && -n "${workdir:-}" ]]; then
    rollback || true
  fi
  if [[ "${rollback_pending:-0}" == "1" ]]; then
    echo "openseo-update: ERROR: recovery incomplete; backups preserved in ${workdir:-} - see manual recovery instructions above" >&2
    exit "${exit_status}"
  fi
  rm -rf "${workdir:-}"
  exit "${exit_status}"
}
trap on_exit EXIT

new_image="ghcr.io/every-app/open-seo-standalone:${latest_tag}"
if grep -q '^OPENSEO_IMAGE=' "$ENV_FILE"; then
  sed -i "s|^OPENSEO_IMAGE=.*|OPENSEO_IMAGE=${new_image}|" "$ENV_FILE"
else
  printf 'OPENSEO_IMAGE=%s\n' "$new_image" >>"$ENV_FILE"
fi
install -m 0644 "${workdir}/docker-compose.yml" "$COMPOSE_FILE"

if ! docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" config -q >/dev/null 2>&1; then
  echo "openseo-update: new compose file failed validation for ${latest_tag}" >&2
  rollback || true
  exit 1
fi
if ! docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" pull; then
  echo "openseo-update: failed to pull OpenSEO ${latest_tag} images" >&2
  rollback || true
  exit 1
fi
if ! docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" up -d --remove-orphans; then
  echo "openseo-update: failed to start OpenSEO ${latest_tag}" >&2
  rollback || true
  exit 1
fi

# init applies migrations and the runtime health endpoint only answers
# once sign-in is configured and the database responds (upstream:
# /api/health). Wait for it before declaring the update good; the
# compose healthchecks alone would pass on a wedged init.
ready=0
for _ in $(seq 1 60); do
  if curl -fsS --max-time 5 "http://127.0.0.1:${health_port}/api/health" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [[ "$ready" != "1" ]]; then
  echo "openseo-update: OpenSEO ${latest_tag} did not become healthy on port ${health_port}" >&2
  rollback || true
  exit 1
fi

rollback_pending=0
echo "Updated OpenSEO to ${latest_tag}"
UPDATEEOF
chmod 0750 "${OPENSEO_DIR}/openseo-update"
msg_ok "Created OpenSEO Updater"

msg_info "Creating systemd service"
cat >/etc/systemd/system/openseo.service <<'SVCEOF'
[Unit]
Description=OpenSEO (Docker Compose standalone stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/openseo
ExecStart=/usr/bin/docker compose -f /opt/openseo/docker-compose.yml --env-file /opt/openseo/.env up -d --remove-orphans
ExecStop=/usr/bin/docker compose -f /opt/openseo/docker-compose.yml --env-file /opt/openseo/.env down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Validating OpenSEO Compose Configuration"
$STD docker compose -f "${OPENSEO_DIR}/docker-compose.yml" --env-file "${OPENSEO_DIR}/.env" config -q || {
  msg_error "OpenSEO compose configuration is invalid; refusing to start"
  exit 1
}
msg_ok "Validated OpenSEO Compose Configuration"

msg_info "Starting OpenSEO"
$STD docker compose -f "${OPENSEO_DIR}/docker-compose.yml" --env-file "${OPENSEO_DIR}/.env" pull
$STD systemctl enable --now openseo
msg_ok "Started OpenSEO"

msg_info "Waiting for OpenSEO HTTP server"
api_ready=0
for _ in $(seq 1 90); do
  if curl -fsS --max-time 5 "http://127.0.0.1:${OPENSEO_PORT}/api/health" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 2
done
if [[ "$api_ready" != "1" ]]; then
  docker compose -f "${OPENSEO_DIR}/docker-compose.yml" --env-file "${OPENSEO_DIR}/.env" logs --tail 100 init web 2>/dev/null || true
  msg_error "OpenSEO did not become ready on port ${OPENSEO_PORT} (check: docker compose -f ${OPENSEO_DIR}/docker-compose.yml logs --tail 100; journalctl -u openseo)"
  exit 1
fi
msg_ok "Started OpenSEO"

motd_ssh
customize
cleanup_lxc
