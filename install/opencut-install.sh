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
  # A scheme-less site URL (the plain-HTTP LAN default "<ip>:3100") gets
  # its scheme from upstream's own NEXT_PUBLIC_SITE_URL entry, so the app
  # still receives an absolute URL (its env schema requires one) without
  # hard-coding a clear-text scheme here. A configured URL with a scheme
  # (e.g. an https:// reverse-proxy address) is used as-is.
  local effective_site_url="${site_url}"
  if [[ "${site_url}" != *"://"* ]]; then
    local upstream_scheme
    upstream_scheme="$(sed -n -E 's|^[[:space:]-]*NEXT_PUBLIC_SITE_URL=([a-z][a-z0-9+.-]*)://.*|\1|p' "${compose}" | head -n 1)"
    if [[ -n "${upstream_scheme}" ]]; then
      effective_site_url="${upstream_scheme}://${site_url}"
    fi
  fi
  # Escape the configurable URL for the sed replacement below: in the
  # replacement, backslash, & and the | delimiter are special, and an
  # accepted URL such as https://edit.example.com/?a=1&b=2 would
  # otherwise expand & to the whole match (or break on |).
  local site_url_sed="${effective_site_url//\\/\\\\}"
  site_url_sed="${site_url_sed//&/\\&}"
  site_url_sed="${site_url_sed//|/\\|}"
  # Restrict before patching: the sed below writes the real secrets,
  # and sed -i recreates the file, so 0600 must be set first to avoid
  # any world-readable window (and re-asserted afterwards).
  chmod 600 "$compose"
  sed -i -E \
    -e "s|POSTGRES_PASSWORD: [^[:space:]]*|POSTGRES_PASSWORD: ${pg_pass}|" \
    -e "s|postgresql://opencut:[^@[:space:]]*@db|postgresql://opencut:${pg_pass}@db|" \
    -e "s|BETTER_AUTH_SECRET=[^[:space:]]*|BETTER_AUTH_SECRET=${auth_secret}|" \
    -e "s|SRH_TOKEN: [^[:space:]]*|SRH_TOKEN: ${srh_token}|" \
    -e "s|UPSTASH_REDIS_REST_TOKEN=[^[:space:]]*|UPSTASH_REDIS_REST_TOKEN=${srh_token}|" \
    -e "s|NEXT_PUBLIC_SITE_URL=[^[:space:]]*|NEXT_PUBLIC_SITE_URL=${site_url_sed}|" \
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
  # The patched compose now holds the real secrets; a git checkout
  # (mode 0644) must not leave them world-readable. The 0700 checkout
  # directory is the primary guard, this is defence in depth.
  chmod 600 "$compose"
}

# Warn (but do not refuse) when the site URL is not a secure context:
# browsers expose navigator.storage.getDirectory() (OPFS, used by the
# upstream media-blob store with no fallback) only on https:// or
# http://localhost origins, so media import fails at the plain-HTTP
# IP address <ip>:3100 even though the editor itself loads.
opencut_warn_insecure_site_url() {
  # Match the parsed hostname, not a prefix: http://localhost.example.com
  # and http://localhost@evil.example.com do NOT get the localhost
  # secure-context exception, while http://localhost:3100 does.
  local site_url="${OPENCUT_SITE_URL:-}"
  local scheme="${site_url%%://*}"
  local authority="${site_url#*://}"
  authority="${authority%%/*}"
  authority="${authority##*@}"
  local host=""
  case "${authority}" in
  \[*\])
    host="${authority#\[}"
    host="${host%%\]*}"
    ;;
  *) host="${authority%%:*}" ;;
  esac
  case "${scheme}:${host}" in
  https:?* | http:localhost | http:127.0.0.1 | http:::1) ;;
  *)
    msg_error "Warning: ${OPENCUT_SITE_URL:-<unset>} is not a secure context - media import (browser OPFS storage) will fail there. Serve OpenCut via HTTPS (install with var_opencut_site_url=https://<host> behind a TLS reverse proxy) or access it via http://localhost:3100 (e.g. an SSH tunnel)."
    ;;
  esac
}

# Initialize the PostgreSQL schema. The pinned image does not run
# migrations on its own: on a fresh volume no application tables
# exist, so e.g. Send feedback fails inserting into `feedback`. Apply
# the upstream migration files from the checkout when the schema is
# absent, then create `feedback` - it is in the current upstream
# schema (apps/web/src/db/schema.ts) but absent from the sole
# migration file (0000_brainy_saracen.sql) - and verify the tables.
# Idempotent: safe to re-run from the update helper.
opencut_init_db() {
  local attempt
  for attempt in $(seq 1 30); do
    if docker compose exec -T db pg_isready -U opencut -d opencut >/dev/null 2>&1; then
      break
    fi
    if [[ "${attempt}" == "30" ]]; then
      msg_error "OpenCut PostgreSQL did not become ready in time; refusing to report success with an uninitialized database."
      return 1
    fi
    sleep 2
  done
  local existing_users
  existing_users="$(docker compose exec -T db psql -U opencut -d opencut -tAc "SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'users';")"
  if [[ "${existing_users}" != "1" ]]; then
    local migration
    for migration in "${OPENCUT_DIR}"/apps/web/migrations/*.sql; do
      [[ -f "${migration}" ]] || continue
      docker compose exec -T db psql -U opencut -d opencut --single-transaction -v ON_ERROR_STOP=1 -f - <"${migration}" || return 1
    done
  fi
  docker compose exec -T db psql -U opencut -d opencut -v ON_ERROR_STOP=1 <<'SQLEOF'
CREATE TABLE IF NOT EXISTS "feedback" (
	"id" text PRIMARY KEY NOT NULL,
	"message" text NOT NULL,
	"created_at" timestamp NOT NULL
);
SQLEOF
  local table_count
  table_count="$(docker compose exec -T db psql -U opencut -d opencut -tAc "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename IN ('users', 'sessions', 'accounts', 'verifications', 'feedback');")"
  if [[ "${table_count}" != "5" ]]; then
    msg_error "OpenCut database schema verification failed (expected users/sessions/accounts/verifications/feedback, got count: ${table_count:-<empty>})."
    return 1
  fi
}

msg_info "Installing OpenCut ${OPENCUT_CLASSIC_SHA:0:12}"
# Mode 0700: the patched docker-compose.yml in this checkout holds the
# generated database password, auth secret and Redis token, so the
# directory must not be traversable/readable by other local users.
install -d -m 0700 "$OPENCUT_DIR"
git clone --quiet "$OPENCUT_REPO_URL" "$OPENCUT_DIR"
if ! git -C "$OPENCUT_DIR" checkout --quiet "$OPENCUT_CLASSIC_SHA"; then
  msg_error "Failed to check out pinned OpenCut classic commit ${OPENCUT_CLASSIC_SHA}."
  exit 1
fi
if [[ "$(git -C "$OPENCUT_DIR" rev-parse HEAD)" != "$OPENCUT_CLASSIC_SHA" ]]; then
  msg_error "Checked-out OpenCut classic commit does not match the pin ${OPENCUT_CLASSIC_SHA}; refusing to install."
  exit 1
fi
chmod 700 "$OPENCUT_DIR"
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
# Optional secure-context URL (var_opencut_site_url, exported by
# ct/opencut.sh): set it to an https:// URL (TLS reverse proxy in
# front of port 3100) so browser OPFS media import works. Persisted
# in .opencut-secrets below so updates keep it. Empty defaults to
# the scheme-less plain-HTTP LAN address <ip>:3100; opencut_patch_compose
# takes the scheme from upstream's own entry when patching.
if [[ -n "${var_opencut_site_url:-}" ]]; then
  OPENCUT_SITE_URL="${var_opencut_site_url%/}"
  if [[ ! "${OPENCUT_SITE_URL}" =~ ^https?://[^/[:space:]]+ ]]; then
    msg_error "Invalid var_opencut_site_url value: ${var_opencut_site_url} (expected e.g. https://opencut.example.com)"
    exit 1
  fi
else
  OPENCUT_SITE_URL="${OPENCUT_SITE_IP}:3100"
fi
opencut_warn_insecure_site_url
printf 'OPENCUT_SITE_URL=%q\n' "${OPENCUT_SITE_URL}" >>"${OPENCUT_DIR}/.opencut-secrets"
chmod 600 "${OPENCUT_DIR}/.opencut-secrets"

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
OPENCUT_DIR="/opt/opencut"
chmod 700 /opt/opencut
# shellcheck disable=SC1091
source /opt/opencut/.opencut-secrets
OPENCUT_SITE_IP="$(hostname -I | awk '{print $1}')"
# Preserve a persisted secure-context URL (var_opencut_site_url) from
# the secrets file; legacy installs without one fall back to the
# scheme-less plain-HTTP LAN address.
OPENCUT_SITE_URL="${OPENCUT_SITE_URL:-${OPENCUT_SITE_IP}:3100}"
# Escape the configurable URL for the sed replacement below (backslash,
# & and the | delimiter are special in a sed replacement).
OPENCUT_SITE_URL_SED="${OPENCUT_SITE_URL//\\/\\\\}"
OPENCUT_SITE_URL_SED="${OPENCUT_SITE_URL_SED//&/\\&}"
OPENCUT_SITE_URL_SED="${OPENCUT_SITE_URL_SED//|/\\|}"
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
# Scheme-less persisted URL (plain-HTTP LAN default): take the scheme
# from upstream's own NEXT_PUBLIC_SITE_URL entry (restored by the
# checkout above) so the app receives an absolute URL; a configured
# URL with a scheme is used as-is. Recompute the sed-escaped value.
OPENCUT_EFFECTIVE_SITE_URL="${OPENCUT_SITE_URL}"
if [[ "${OPENCUT_SITE_URL}" != *"://"* ]]; then
  _upstream_scheme="$(sed -n -E 's|^[[:space:]-]*NEXT_PUBLIC_SITE_URL=([a-z][a-z0-9+.-]*)://.*|\1|p' "${compose}" | head -n 1)"
  if [[ -n "${_upstream_scheme}" ]]; then
    OPENCUT_EFFECTIVE_SITE_URL="${_upstream_scheme}://${OPENCUT_SITE_URL}"
  fi
  unset _upstream_scheme
fi
OPENCUT_SITE_URL_SED="${OPENCUT_EFFECTIVE_SITE_URL//\\/\\\\}"
OPENCUT_SITE_URL_SED="${OPENCUT_SITE_URL_SED//&/\\&}"
OPENCUT_SITE_URL_SED="${OPENCUT_SITE_URL_SED//|/\\|}"
sed -i -E \
  -e "s|POSTGRES_PASSWORD: [^[:space:]]*|POSTGRES_PASSWORD: ${OPENCUT_POSTGRES_PASSWORD}|" \
  -e "s|postgresql://opencut:[^@[:space:]]*@db|postgresql://opencut:${OPENCUT_POSTGRES_PASSWORD}@db|" \
  -e "s|BETTER_AUTH_SECRET=[^[:space:]]*|BETTER_AUTH_SECRET=${OPENCUT_BETTER_AUTH_SECRET}|" \
  -e "s|SRH_TOKEN: [^[:space:]]*|SRH_TOKEN: ${OPENCUT_SRH_TOKEN}|" \
  -e "s|UPSTASH_REDIS_REST_TOKEN=[^[:space:]]*|UPSTASH_REDIS_REST_TOKEN=${OPENCUT_SRH_TOKEN}|" \
  -e "s|NEXT_PUBLIC_SITE_URL=[^[:space:]]*|NEXT_PUBLIC_SITE_URL=${OPENCUT_SITE_URL_SED}|" \
  -e "s|postgres:17(@sha256:[0-9a-f]+)?|postgres@${OPENCUT_POSTGRES_DIGEST}|" \
  -e "s|redis:7-alpine(@sha256:[0-9a-f]+)?|redis@${OPENCUT_REDIS_DIGEST}|" \
  -e "s|hiett/serverless-redis-http:latest(@sha256:[0-9a-f]+)?|hiett/serverless-redis-http@${OPENCUT_SRH_DIGEST}|" \
  "$compose"
if grep -Eq 'your-production-secret-key-here|example_token|opencut:opencut@' "$compose"; then
  printf 'Upstream placeholder secrets survived patching; refusing to update.\n' >&2
  exit 1
fi
# The forced checkout above reset the compose mode to 0644; the patched
# file holds real secrets, so restrict it (checkout dir is 0700 too).
chmod 600 "$compose"
chmod 700 /opt/opencut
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
# Idempotent schema init (also repairs installs created before this
# step existed): apply upstream migrations when absent, ensure the
# feedback table from the current schema, and verify before success.
for attempt in $(seq 1 30); do
  if docker compose exec -T db pg_isready -U opencut -d opencut >/dev/null 2>&1; then
    break
  fi
  if [[ "${attempt}" == "30" ]]; then
    printf 'OpenCut PostgreSQL did not become ready; not reporting update success.\n' >&2
    exit 1
  fi
  sleep 2
done
existing_users="$(docker compose exec -T db psql -U opencut -d opencut -tAc "SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'users';")"
if [[ "${existing_users}" != "1" ]]; then
  for migration in "${OPENCUT_DIR}"/apps/web/migrations/*.sql; do
    [[ -f "${migration}" ]] || continue
    docker compose exec -T db psql -U opencut -d opencut --single-transaction -v ON_ERROR_STOP=1 -f - <"${migration}" || exit 1
  done
fi
docker compose exec -T db psql -U opencut -d opencut -v ON_ERROR_STOP=1 <<'SQLEOF'
CREATE TABLE IF NOT EXISTS "feedback" (
	"id" text PRIMARY KEY NOT NULL,
	"message" text NOT NULL,
	"created_at" timestamp NOT NULL
);
SQLEOF
table_count="$(docker compose exec -T db psql -U opencut -d opencut -tAc "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename IN ('users', 'sessions', 'accounts', 'verifications', 'feedback');")"
if [[ "${table_count}" != "5" ]]; then
  printf 'OpenCut database schema verification failed (count: %s).\n' "${table_count:-<empty>}" >&2
  exit 1
fi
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
msg_info "Initializing OpenCut Database"
if ! opencut_init_db; then
  msg_error "OpenCut database initialization failed; refusing to report success. Check: journalctl -u opencut"
  exit 1
fi
msg_ok "Initialized OpenCut Database"
opencut_warn_insecure_site_url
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
