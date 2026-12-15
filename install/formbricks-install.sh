#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/formbricks/formbricks

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Formbricks is deployed as upstream documents self-hosting: the official
# ghcr.io/formbricks/formbricks image with PostgreSQL and Redis/Valkey
# under Docker Compose, publishing port 3000. This installer pins 4.7.5,
# the last release whose upstream docker/docker-compose.yml is exactly
# that core three-service stack (re-verified 2026-12-15 against tag
# 4.7.5). Newer upstream releases (5.x/6.x) require the additional Hub,
# Cube and SpiceDB/AuthZed services before the app will boot, which are
# deliberately out of scope for this LXC installer; the version pin
# below is what to revisit when that scope changes. All three images
# are digest-pinned:
#   app      ghcr.io/formbricks/formbricks:4.7.5@sha256:6254fcf5c0046abddb13d4d6e62f7ffb762d958e6f2f02c02bb3451dd62065ba
#   postgres pgvector/pgvector:pg17@sha256:5b07d56d9dff59b4dcfa6bb385f1870c9c4a2f30389bab4444e8d361e0739061
#   redis    valkey/valkey@sha256:12ba4f45a7c3e1d0f076acd616cb230834e75a77e8516dde382720af32832d6d
# (the redis digest is the one pinned in upstream's 4.7.5 compose file).
FORMBRICKS_VERSION="4.7.5"
FORMBRICKS_DIGEST="sha256:6254fcf5c0046abddb13d4d6e62f7ffb762d958e6f2f02c02bb3451dd62065ba"
FORMBRICKS_DIR="/opt/formbricks"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
if ! setup_docker; then
  msg_error "Docker installation failed; Formbricks needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# --- formbricks-update helper ---------------------------------------------
# Separate helper (like bettershift-update) so /usr/bin/update stays a
# thin dispatcher. It resolves the requested release tag and its GHCR
# digest and pulls the new image BEFORE touching the running stack,
# snapshots the PostgreSQL database (pg_dump) and the configuration,
# swaps only the version/digest pin in /opt/formbricks/.env, restarts
# through the systemd unit, and restores the previous pin if the new
# release never answers on /health. The pg_dump snapshot is kept for
# manual recovery and is never auto-restored: a rollback to the old
# image may not be able to read a database the new release migrated.
msg_info "Creating Formbricks Updater"
cat <<'FBUPDATE' >/usr/local/bin/formbricks-update
#!/usr/bin/env bash
# Usage: formbricks-update [latest | X.Y.Z | vX.Y.Z]
set -euo pipefail

FORMBRICKS_DIR="${FORMBRICKS_DIR:-/opt/formbricks}"
COMPOSE_FILE="${FORMBRICKS_DIR}/docker-compose.yml"
ENV_FILE="${FORMBRICKS_DIR}/.env"
IMAGE_REPO="ghcr.io/formbricks/formbricks"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win
# flock on a different file); process exit closes fd 9 and releases.
exec 9>"${FORMBRICKS_LOCK_FILE:-/var/lock/formbricks-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another formbricks-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Formbricks installation found at ${FORMBRICKS_DIR}" >&2
  exit 1
}

read_pin() {
  sed -n "s/^$1=//p" "${ENV_FILE}" 2>/dev/null | head -n 1
}

wait_healthy() {
  local deadline
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:3000/health >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

resolve_digest() {
  local tag="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:formbricks/formbricks:pull' |
    jq -r '.token // empty')"
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json' \
    -o /dev/null -D - "https://ghcr.io/v2/formbricks/formbricks/manifests/${tag}" |
    tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*//p' | head -n 1)"
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s' "${digest}"
}

current_version="$(read_pin FORMBRICKS_VERSION)"
[[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Formbricks version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

# Fetch-before-stop: resolve the target tag (GitHub release) and its
# GHCR digest now, while the installed release is still serving.
# Anything unparseable fails closed and leaves the installation as is.
requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  latest_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/formbricks/formbricks/releases/latest |
    jq -r '.tag_name // empty')"
else
  latest_version="${requested#v}"
fi
[[ "${latest_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a valid Formbricks release version (got '${latest_version}')" >&2
  exit 1
}
latest_digest="$(resolve_digest "${latest_version}")" || {
  echo "ERROR: could not resolve the GHCR digest for ${IMAGE_REPO}:${latest_version}; leaving ${current_version} unchanged" >&2
  exit 1
}

if [[ "${latest_version}" == "${current_version}" ]]; then
  echo "Formbricks ${latest_version} is already installed; nothing to do."
  exit 0
fi

# A new Formbricks version may migrate the database in place, and older
# versions cannot necessarily read a database migrated by a newer one.
# Never move to an older tag than the one installed (e.g. after a
# manual pin).
if [[ "$(printf '%s\n%s\n' "${current_version}" "${latest_version}" | sort -V | tail -n 1)" != "${latest_version}" ]]; then
  echo "ERROR: resolved Formbricks ${latest_version} is older than installed ${current_version}; refusing to downgrade" >&2
  exit 1
fi

# This installer deliberately deploys only the core stack (app +
# PostgreSQL + Redis/Valkey) that upstream shipped through 4.7.5.
# Releases newer than 4.7.5 will not boot without the additional
# Hub, Cube and SpiceDB/AuthZed services, which are not deployed
# here, so refuse them loudly instead of swapping the pin and
# rolling back a stack that was never going to start.
if [[ "$(printf '%s\n%s\n' "4.7.5" "${latest_version}" | sort -V | tail -n 1)" == "${latest_version}" && "${latest_version}" != "4.7.5" ]]; then
  echo "ERROR: Formbricks ${latest_version} requires the Hub, Cube and SpiceDB/AuthZed services, which this installer does not deploy (core stack only, through 4.7.5). Refusing to update from ${current_version}; see install/formbricks-install.sh." >&2
  exit 1
fi

# A leftover pre-update pin backup means a previous rollback did not
# complete (it keeps the backup for manual recovery). Refuse to start
# a new update before overwriting it with the current live state; the
# operator restores manually, verifies, removes the backup, and
# re-runs. The running service is left untouched here.
if [[ -e "${ENV_FILE}.pre-update" ]]; then
  echo "ERROR: a previous Formbricks update left ${ENV_FILE}.pre-update from an unsuccessful rollback. Restore it manually, verify the installation, remove it once verified, then re-run this updater." >&2
  exit 1
fi

backup_dir="${FORMBRICKS_DIR}/backups"
backup_file=""

rollback() {
  local why="$1"
  echo "ERROR: ${why}; restoring the ${current_version} pin and restarting" >&2
  if [[ ! -f "${ENV_FILE}.pre-update" ]]; then
    echo "ERROR: pre-update pin backup ${ENV_FILE}.pre-update is missing; snapshots are kept - restore the ${current_version} pin manually before starting Formbricks" >&2
    exit 1
  fi
  if ! cp "${ENV_FILE}.pre-update" "${ENV_FILE}" 2>/dev/null; then
    echo "ERROR: restoring ${ENV_FILE} from ${ENV_FILE}.pre-update failed; snapshots are kept - restore it manually before starting Formbricks" >&2
    exit 1
  fi
  if ! systemctl restart formbricks >/dev/null 2>&1; then
    echo "ERROR: restored pin but the ${current_version} service failed to restart; snapshots are kept in ${backup_dir} - check journalctl -u formbricks, then remove ${ENV_FILE}.pre-update once running" >&2
    exit 1
  fi
  # The systemd unit is oneshot (docker compose up -d), so a successful
  # restart does not prove the restored release serves. Poll /health
  # with the same bounded window as the update path, and consume the
  # pin backup ONLY after the restored service answers: if it never
  # does, keep the backup (which blocks the next update) instead of
  # deleting the pristine copy.
  if ! wait_healthy; then
    echo "ERROR: restored pin but Formbricks ${current_version} did not answer on http://127.0.0.1:3000/health; pin backup and database snapshots are kept in ${ENV_FILE}.pre-update and ${backup_dir} - check journalctl -u formbricks -n 50, verify the installation, remove the pin backup once running, then re-run the updater if needed" >&2
    exit 1
  fi
  rm -f "${ENV_FILE}.pre-update"
  if [[ -n "${backup_file}" ]]; then
    echo "Database snapshot retained at ${backup_file} for manual recovery." >&2
  fi
  exit 1
}

set_pin() {
  local version="$1" digest="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")"
  if ! sed -e "s/^FORMBRICKS_VERSION=.*/FORMBRICKS_VERSION=${version}/" \
      -e "s/^FORMBRICKS_DIGEST=.*/FORMBRICKS_DIGEST=${digest}/" \
      "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  if ! grep -q "^FORMBRICKS_VERSION=${version}$" "${tmp}" ||
    ! grep -q "^FORMBRICKS_DIGEST=${digest}$" "${tmp}"; then
    echo "ERROR: failed to record the ${version} pin in ${ENV_FILE}" >&2
    rm -f "${tmp}"
    return 1
  fi
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${ENV_FILE}"
}

echo "Updating Formbricks ${current_version} -> ${latest_version}"

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
if ! docker pull "${IMAGE_REPO}:${latest_version}@${latest_digest}"; then
  echo "ERROR: pulling ${IMAGE_REPO}:${latest_version}@${latest_digest} failed; leaving ${current_version} unchanged" >&2
  exit 1
fi

# Snapshot the database while the stack is still up (pg_dump takes a
# consistent snapshot on its own) and back up the configuration,
# before the new release can migrate anything. A failure here aborts
# with the service still running and untouched.
install -d -m 0700 "${backup_dir}"
backup_candidate="${backup_dir}/pre-update-${current_version}-$(date +%Y%m%d%H%M%S).sql"
if ! (umask 077; docker compose --project-directory "${FORMBRICKS_DIR}" -f "${COMPOSE_FILE}" \
    exec -T postgres pg_dump -U postgres -d formbricks) >"${backup_candidate}"; then
  echo "ERROR: database snapshot failed; leaving ${current_version} unchanged (incomplete snapshot candidate kept at ${backup_candidate})" >&2
  exit 1
fi
if [[ ! -s "${backup_candidate}" ]]; then
  echo "ERROR: database snapshot ${backup_candidate} is empty; leaving ${current_version} unchanged" >&2
  exit 1
fi
backup_file="${backup_candidate}"
chmod 0600 "${backup_file}"
echo "Database backup: ${backup_file}"

if ! cp -a "${ENV_FILE}" "${ENV_FILE}.pre-update"; then
  echo "ERROR: failed to back up ${ENV_FILE}; leaving ${current_version} unchanged" >&2
  rm -f "${ENV_FILE}.pre-update"
  exit 1
fi

# From here the running service may be disturbed: every failure goes
# through rollback(), which restores the previous pin and restarts.
# (catch via set -e would exit with the new pin recorded and the
# service stopped, so each step below is guarded explicitly.)
if ! systemctl stop formbricks >/dev/null 2>&1; then
  rollback "stopping Formbricks to swap the version pin failed"
fi

if ! set_pin "${latest_version}" "${latest_digest}"; then
  rollback "recording the ${latest_version} pin failed"
fi

if ! systemctl start formbricks >/dev/null 2>&1; then
  rollback "starting Formbricks ${latest_version} failed"
fi

if ! wait_healthy; then
  rollback "Formbricks ${latest_version} did not become healthy on port 3000"
fi

# Proven healthy: only now consume the pin backup and advance the
# version marker. The database snapshot stays in backups/ for manual
# recovery.
rm -f "${ENV_FILE}.pre-update"
printf '%s\n' "${latest_version}" >"${FORMBRICKS_DIR}/VERSION"
echo "Updated Formbricks to ${latest_version} (database snapshot kept at ${backup_file})"
FBUPDATE
chmod +x /usr/local/bin/formbricks-update
msg_ok "Created Formbricks Updater"

msg_info "Creating Formbricks Configuration"
install -d -m 0755 "${FORMBRICKS_DIR}"
install -d -m 0700 "${FORMBRICKS_DIR}/backups"

# Every secret (database password, NextAuth secret, encryption key,
# cron secret) is generated fresh per install with openssl, written
# under a restrictive umask into /opt/formbricks/.env at mode 600,
# and never printed to the install log or committed anywhere. An
# existing .env is preserved untouched: regenerating the encryption
# key or database password would lock operators out of their data.
# WEBAPP_URL/NEXTAUTH_URL are derived from the container address at
# install time and recorded as FORMBRICKS_WEBAPP_URL so the compose
# file can interpolate them; update that line (and restart the
# service) if the instance is later reached via another hostname.
if [[ -f "${FORMBRICKS_DIR}/.env" ]] && grep -q '^ENCRYPTION_KEY=.\{16,\}$' "${FORMBRICKS_DIR}/.env"; then
  msg_ok "Kept existing Formbricks configuration (/opt/formbricks/.env already present)"
else
  postgres_password_value="$(openssl rand -hex 24)"
  nextauth_secret_value="$(openssl rand -hex 32)"
  encryption_key_value="$(openssl rand -hex 32)"
  cron_secret_value="$(openssl rand -hex 32)"
  for generated_secret in "${postgres_password_value}" "${nextauth_secret_value}" "${encryption_key_value}" "${cron_secret_value}"; do
    if [[ ! "${generated_secret}" =~ ^[0-9a-f]{32,}$ ]]; then
      msg_error "Failed to generate a Formbricks secret"
      exit 1
    fi
  done
  (
    umask 077
    cat <<EOF >"${FORMBRICKS_DIR}/.env"
FORMBRICKS_VERSION=${FORMBRICKS_VERSION}
FORMBRICKS_DIGEST=${FORMBRICKS_DIGEST}
FORMBRICKS_WEBAPP_URL=http://${LOCAL_IP:-127.0.0.1}:3000
POSTGRES_PASSWORD=${postgres_password_value}
NEXTAUTH_SECRET=${nextauth_secret_value}
ENCRYPTION_KEY=${encryption_key_value}
CRON_SECRET=${cron_secret_value}
EOF
  )
  unset postgres_password_value nextauth_secret_value encryption_key_value cron_secret_value generated_secret
  chmod 0600 "${FORMBRICKS_DIR}/.env"
  msg_ok "Generated Formbricks secrets (/opt/formbricks/.env, mode 600)"
fi
chmod 0600 "${FORMBRICKS_DIR}/.env"

# The effective pin is whatever .env records (the installer constant on
# a fresh install, a previously updated pin on a reinstall over an
# existing configuration). Validate it before anything pulls or
# starts, and use it for the digest proof and the version marker.
installed_version="$(sed -n 's/^FORMBRICKS_VERSION=//p' "${FORMBRICKS_DIR}/.env" | head -n 1)"
installed_digest="$(sed -n 's/^FORMBRICKS_DIGEST=//p' "${FORMBRICKS_DIR}/.env" | head -n 1)"
if [[ ! "${installed_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  [[ ! "${installed_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  msg_error "Cannot read a valid Formbricks version/digest pin from ${FORMBRICKS_DIR}/.env; refusing to deploy an unpinned image"
  exit 1
fi

# Core three-service stack, mirroring upstream's 4.7.5
# docker/docker-compose.yml with three documented adaptations:
#   1. no image uses the floating :latest tag (digest pins above);
#   2. the PostgreSQL password is interpolated from .env instead of
#      upstream's committed sample value, and the database password
#      in DATABASE_URL comes from the same generated secret;
#   3. Redis/Valkey publishes no host port (upstream 4.7.5 published
#      6379; newer upstream explicitly stopped doing so because the
#      instance holds session tokens) and Postgres likewise, so the
#      only published port is the app's 3000;
#   4. upstream's ./saml-connection bind mount is not deployed: SAML
#      (an enterprise feature) is not configured by this installer,
#      and operators who enable it can add the mount themselves.
cat >"${FORMBRICKS_DIR}/docker-compose.yml" <<'EOF'
services:
  postgres:
    image: pgvector/pgvector:pg17@sha256:5b07d56d9dff59b4dcfa6bb385f1870c9c4a2f30389bab4444e8d361e0739061
    restart: unless-stopped
    volumes:
      - postgres:/var/lib/postgresql/data
    environment:
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: formbricks
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres || exit 1"]
      interval: 5s
      timeout: 3s
      retries: 30
      start_period: 30s

  redis:
    image: valkey/valkey@sha256:12ba4f45a7c3e1d0f076acd616cb230834e75a77e8516dde382720af32832d6d
    restart: unless-stopped
    command: valkey-server --appendonly yes
    volumes:
      - redis:/data
    healthcheck:
      test: ["CMD", "valkey-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 30
      start_period: 10s

  formbricks:
    image: ghcr.io/formbricks/formbricks:${FORMBRICKS_VERSION}@${FORMBRICKS_DIGEST}
    container_name: formbricks
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    ports:
      - "3000:3000"
    environment:
      WEBAPP_URL: ${FORMBRICKS_WEBAPP_URL}
      NEXTAUTH_URL: ${FORMBRICKS_WEBAPP_URL}
      NEXTAUTH_SECRET: ${NEXTAUTH_SECRET}
      ENCRYPTION_KEY: ${ENCRYPTION_KEY}
      CRON_SECRET: ${CRON_SECRET}
      DATABASE_URL: postgresql://postgres:${POSTGRES_PASSWORD}@postgres:5432/formbricks?schema=public
      REDIS_URL: redis://redis:6379
      EMAIL_VERIFICATION_DISABLED: "1"
      PASSWORD_RESET_DISABLED: "1"

volumes:
  postgres:
  redis:
EOF
chmod 0644 "${FORMBRICKS_DIR}/docker-compose.yml"
msg_ok "Created Formbricks Configuration"

msg_info "Creating Formbricks Service"
cat >/etc/systemd/system/formbricks.service <<'EOF'
[Unit]
Description=Formbricks survey platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/formbricks
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Formbricks Service"

msg_info "Pulling Formbricks ${installed_version} Images"
(cd "${FORMBRICKS_DIR}" && $STD docker compose pull) || {
  msg_error "Pulling the pinned Formbricks images failed"
  exit 1
}
msg_ok "Pulled Formbricks Images"

# Prove the pulled app image is the pinned one before starting
# anything: the registry digest recorded on the image must match
# the digest pinned above exactly.
pulled_digests="$(docker image inspect --format '{{join .RepoDigests "\n"}}' \
  "ghcr.io/formbricks/formbricks:${installed_version}@${installed_digest}" 2>/dev/null || true)"
if [[ "${pulled_digests}" != *"ghcr.io/formbricks/formbricks@${installed_digest}"* ]]; then
  msg_error "Pulled image does not match the pinned digest ${installed_digest}; refusing to start. Pulled digests: ${pulled_digests:-none}"
  exit 1
fi
msg_ok "Verified pulled image against pinned digest"

msg_info "Starting Formbricks Service"
if ! $STD systemctl enable -q --now formbricks; then
  msg_error "Failed to start the formbricks service; check journalctl -u formbricks"
  exit 1
fi
msg_ok "Started Formbricks Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created: the app still
# has to run its database migrations before it serves. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until
# upstream's own /health endpoint answers before claiming success.
msg_info "Waiting for Formbricks HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:3000/health >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Formbricks did not become ready on port 3000 (check: journalctl -u formbricks -n 50)"
  exit 1
fi
msg_ok "Formbricks is ready"

# Version marker is written only after the verified healthy start, so
# its presence always means a working installation of that version.
printf '%s\n' "${installed_version}" >"${FORMBRICKS_DIR}/VERSION"

motd_ssh
customize
cleanup_lxc
