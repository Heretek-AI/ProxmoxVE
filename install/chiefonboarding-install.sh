#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chiefonboarding/ChiefOnboarding

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ChiefOnboarding (Django employee-onboarding portal, Python 3.13) is
# deployed exactly as upstream documents production: the official
# chiefonboarding/chiefonboarding Docker image (built from back/Dockerfile,
# supervisord running collectstatic + migrate + gunicorn on port 8000 plus
# the Django-Q qcluster worker) with a PostgreSQL database, via Compose.
# Upstream's docs compose uses floating postgres:latest and
# chiefonboarding:latest tags; this installer pins the web image to a
# concrete release (default v2.5.3, verified on Docker Hub) and PostgreSQL
# to 17-alpine so installs are reproducible and updatable/rollable-back by
# tag. The docs dev stack's localstack/ministack S3 fake is development
# tooling, not production, and is not deployed; neither is any mail
# catcher (upstream production mail needs real SMTP/anymail credentials,
# see the catalogue notes).
#
# Upstream publishes the web image for linux/amd64 only (verified against
# the v2.5.3 Docker Hub manifest), so refuse other architectures instead
# of failing obscurely at pull time. Docker runs inside the LXC (nested).
case "$(uname -m)" in
x86_64 | amd64) ;;
*)
  msg_error "ChiefOnboarding upstream Docker images are linux/amd64 only; unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

CHIEFONBOARDING_DIR="/opt/chiefonboarding"
CHIEFONBOARDING_IMAGE="chiefonboarding/chiefonboarding"
POSTGRES_IMAGE="postgres:17-alpine"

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
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- Configuration inputs (prompt-free; env override only) ------------------
# var_chiefonboarding_version is exported by ct/chiefonboarding.sh so it
# survives lxc-attach; exported values are honoured unattended.
CHIEFONBOARDING_VERSION="${var_chiefonboarding_version:-v2.5.3}"
if [[ "${CHIEFONBOARDING_VERSION}" != "latest" ]]; then
  CHIEFONBOARDING_VERSION="v${CHIEFONBOARDING_VERSION#v}"
fi
if [[ "${CHIEFONBOARDING_VERSION}" != "latest" && ! "${CHIEFONBOARDING_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid ChiefOnboarding version: ${var_chiefonboarding_version:-} (expect 'latest' or vX.Y.Z)"
  exit 1
fi

# Resolve the concrete release tag first so the compose file pins it (the
# updater's rollback and no-op detection compare tags, not "latest").
if [[ "${CHIEFONBOARDING_VERSION}" == "latest" ]]; then
  CHIEFONBOARDING_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/chiefonboarding/ChiefOnboarding/releases/latest | jq -r '.tag_name')"
else
  CHIEFONBOARDING_TAG="${CHIEFONBOARDING_VERSION}"
fi
[[ "${CHIEFONBOARDING_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid ChiefOnboarding release tag (got: ${CHIEFONBOARDING_TAG:-<empty>})"
  exit 1
}

# --- Updater ----------------------------------------------------------------
# chiefonboarding-update [latest | vX.Y.Z]: rewrites the pinned web image
# tag in the compose file, pulls and recreates the stack through the
# systemd unit, and rolls the tag back if the new release never passes the
# app's /health probe. The web image entrypoint runs collectstatic +
# migrate on every start, so a version bump migrates the PostgreSQL
# database in place; a pg_dump taken from the db container before the tag
# change is kept for manual recovery (never auto-restored: a downgrade
# cannot read a newer schema, and auto-restore would discard writes).
msg_info "Creating ChiefOnboarding Updater"
cat <<'COUPDATE' >/usr/local/bin/chiefonboarding-update
#!/usr/bin/env bash
# Usage: chiefonboarding-update [latest | vX.Y.Z]
set -euo pipefail

CHIEFONBOARDING_DIR="${CHIEFONBOARDING_DIR:-/opt/chiefonboarding}"
COMPOSE_FILE="${CHIEFONBOARDING_DIR}/docker-compose.yml"
IMAGE_REPO="chiefonboarding/chiefonboarding"

# Serialize concurrent updater invocations before any compose rewrite:
# two runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (see core/atomicity discipline: unlinking would let a concurrent run
# open a fresh inode and win flock on a different file); process exit
# closes fd 9 and releases the lock.
exec 9>"${CHIEFONBOARDING_LOCK_FILE:-/var/lock/chiefonboarding-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another chiefonboarding-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" ]] || {
  echo "ERROR: no ChiefOnboarding installation found at ${COMPOSE_FILE}" >&2
  exit 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/chiefonboarding/ChiefOnboarding/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid ChiefOnboarding release tag: ${tag}" >&2
  exit 1
}

compose_set_tag() {
  local new_tag="$1" tmp current
  current="$(grep -E "^[[:space:]]*image:[[:space:]]*${IMAGE_REPO}:" "${COMPOSE_FILE}" | head -n 1)" || current=""
  [[ -n "${current}" ]] || {
    echo "ERROR: no ${IMAGE_REPO} image line found in ${COMPOSE_FILE}" >&2
    return 1
  }
  tmp="$(mktemp "${COMPOSE_FILE}.tmp.XXXXXX")"
  # Rewrite only the web service image line; the tag is validated above
  # (vX.Y.Z), so it carries no regex metacharacters.
  if ! sed "s|${IMAGE_REPO}:[^[:space:]\"']*|${IMAGE_REPO}:${new_tag}|" "${COMPOSE_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  grep -q "${IMAGE_REPO}:${new_tag}" "${tmp}" || {
    rm -f "${tmp}"
    echo "ERROR: failed to pin ${IMAGE_REPO}:${new_tag} in ${COMPOSE_FILE}" >&2
    return 1
  }
  chmod --reference="${COMPOSE_FILE}" "${tmp}"
  mv -f "${tmp}" "${COMPOSE_FILE}"
}

pinned_tag() {
  sed -n "s|.*${IMAGE_REPO}:||p" "${COMPOSE_FILE}" | head -n 1 | tr -d '[:space:]"'\'' '
}

previous_tag="$(pinned_tag)"
if [[ "${previous_tag}" == "${tag}" ]]; then
  echo "ChiefOnboarding ${tag} already installed; nothing to do."
  exit 0
fi

backup_file=""
backup_candidate=""
# Set once the pinned tag changed on disk; only then does rollback restart
# the stack. A failed pull or database backup leaves the old release
# serving, and restarting it (compose down/up) would interrupt it for
# nothing.
recovery_needed=0
backup_dir="${CHIEFONBOARDING_DIR}/backups"

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image tag to ${previous_tag:-<none>}" >&2
  if [[ -n "${previous_tag}" ]]; then
    compose_set_tag "${previous_tag}" || true
    if [[ "${recovery_needed}" == "1" ]]; then
      systemctl restart chiefonboarding 2>/dev/null || true
    fi
  fi
  if [[ -n "${backup_file}" ]]; then
    echo "Pre-update database backup retained at ${backup_file} for manual recovery." >&2
  elif [[ -n "${backup_candidate}" && -e "${backup_candidate}" ]]; then
    echo "Incomplete pre-update database copy at ${backup_candidate} (not a usable snapshot); retained for inspection." >&2
  fi
}

# Recovery is armed before the image tag is rewritten, so a failed pull
# or backup aborts before anything on disk changed (the trap then only
# re-pins the same tag). The lock-failure and earlier validation exits
# above intentionally have no trap: nothing has been touched yet.
rollback_on_exit() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    rollback "update failed (exit ${rc})"
  fi
}
trap rollback_on_exit EXIT

docker pull "${IMAGE_REPO}:${tag}"

# Snapshot the database (via the db container's own POSTGRES_USER /
# POSTGRES_DB environment) before the new image starts and migrates it.
# The dump is kept for manual recovery, never auto-restored. Skipped only
# when the db container is not running (e.g. the stack was stopped).
if (cd "${CHIEFONBOARDING_DIR}" && docker compose exec -T db sh -c 'pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"') >/dev/null 2>&1; then
  install -d -m 0700 "${backup_dir}"
  backup_candidate="${backup_dir}/pre-update-${previous_tag:-unknown}-$(date +%Y%m%d%H%M%S).sql"
  (cd "${CHIEFONBOARDING_DIR}" && docker compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"') >"${backup_candidate}"
  backup_file="${backup_candidate}"
  echo "Database backup: ${backup_file}"
fi

compose_set_tag "${tag}"
# The pinned tag changed on disk: any failure from here needs the rollback
# restart.
recovery_needed=1
systemctl restart chiefonboarding

# Type=simple + compose: `systemctl restart` returns once the compose
# shim exits, not once Django serves (the web entrypoint first runs
# collectstatic and migrations). Poll the app's own health endpoint on
# loopback (upstream ships GET /health, which answers "ok" for any host)
# before declaring success; on timeout the EXIT trap rolls the tag back
# and restarts the old image.
healthy=0
health_tries="${CHIEFONBOARDING_HEALTH_TRIES:-90}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=90 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1:8000/health >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: ChiefOnboarding ${tag} did not become healthy on port 8000" >&2
  exit 1
fi

trap - EXIT
echo "${tag}" >"${CHIEFONBOARDING_DIR}/VERSION"
echo "Installed ChiefOnboarding ${tag}"
COUPDATE
chmod +x /usr/local/bin/chiefonboarding-update
msg_ok "Created ChiefOnboarding Updater"

msg_info "Installing ChiefOnboarding ${CHIEFONBOARDING_TAG}"
mkdir -p "${CHIEFONBOARDING_DIR}"

# Generate the Django SECRET_KEY and the PostgreSQL password instead of
# keeping the upstream example values (somethingsupersecret / postgres).
# They are written only into the root-only .env / compose files. verb_ip6
# enables `set -x` under dev_mode=trace, which would echo the generated
# values; suspend tracing until both files are written mode 0600, then
# restore the prior state (cf. install/mediathekviewweb-install.sh).
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
CHIEF_SECRET_KEY_VALUE="$(openssl rand -hex 48)"
CHIEF_DB_PASSWORD_VALUE="$(openssl rand -hex 24)"
[[ "${CHIEF_SECRET_KEY_VALUE}" =~ ^[0-9a-f]{96}$ && "${CHIEF_DB_PASSWORD_VALUE}" =~ ^[0-9a-f]{48}$ ]] || {
  msg_error "Failed to generate the ChiefOnboarding secrets"
  exit 1
}

# Upstream docs compose shape (db + web, web entrypoint migrates on
# start), pinned: web image to the resolved release, PostgreSQL to
# 17-alpine. The database is not published on the host (expose only on
# the compose network); the web UI is published on port 8000.
(
  umask 077
  cat <<EOF >"${CHIEFONBOARDING_DIR}/docker-compose.yml"
services:
  db:
    image: ${POSTGRES_IMAGE}
    container_name: chiefonboarding-db
    restart: unless-stopped
    environment:
      - POSTGRES_DB=chiefonboarding
      - POSTGRES_USER=chiefonboarding
      - POSTGRES_PASSWORD=${CHIEF_DB_PASSWORD_VALUE}
    volumes:
      - pgdata:/var/lib/postgresql/data
    expose:
      - "5432"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U chiefonboarding -d chiefonboarding"]
      interval: 5s
      timeout: 5s
      retries: 12
  web:
    image: ${CHIEFONBOARDING_IMAGE}:${CHIEFONBOARDING_TAG}
    container_name: chiefonboarding-web
    restart: unless-stopped
    ports:
      - "8000:8000"
    env_file:
      - .env
    depends_on:
      db:
        condition: service_healthy
volumes:
  pgdata:
EOF
)
chmod 600 "${CHIEFONBOARDING_DIR}/docker-compose.yml"

# LAN-HTTP defaults: DEBUG stays off, but secure cookies are disabled via
# HTTP_INSECURE=True (upstream settings.py only sets SESSION/CSRF secure
# cookies when neither DEBUG nor HTTP_INSECURE is set) so login works over
# plain HTTP on the container IP. BASE_URL drives CSRF_TRUSTED_ORIGINS by
# default. Behind a domain/TLS reverse proxy, set BASE_URL to the public
# https URL, ALLOWED_HOSTS/CSRF_TRUSTED_ORIGINS to that host, and
# HTTP_INSECURE=False (see the catalogue notes).
(
  umask 077
  cat <<EOF >"${CHIEFONBOARDING_DIR}/.env"
SECRET_KEY=${CHIEF_SECRET_KEY_VALUE}
DATABASE_URL=postgres://chiefonboarding:${CHIEF_DB_PASSWORD_VALUE}@db:5432/chiefonboarding
DEBUG=False
HTTP_INSECURE=True
BASE_URL=http://${LOCAL_IP}:8000
ALLOWED_HOSTS=${LOCAL_IP},localhost
CSRF_TRUSTED_ORIGINS=http://${LOCAL_IP}:8000
DEFAULT_FROM_EMAIL=chiefonboarding@localhost
# Optional: real outgoing mail (the default Django console backend only
# logs mail inside the web container). Set EMAIL_HOST plus a provider key
# (EMAIL_HOST_USER/EMAIL_HOST_PASSWORD with EMAIL_USE_TLS or
# EMAIL_USE_SSL, or MAILGUN_API_KEY/MAILJET_API_KEY/SENDGRID_API_KEY/
# POSTMARK_KEY/MANDRILL_KEY/MAILJET_SECRET_KEY per upstream docs).
# Optional: S3-compatible object storage for file uploads (presigned
# uploads need a bucket reachable from the browser):
# AWS_S3_ENDPOINT_URL=https://s3.eu-west-1.amazonaws.com
# AWS_ACCESS_KEY_ID=
# AWS_SECRET_ACCESS_KEY=
# AWS_STORAGE_BUCKET_NAME=
# AWS_REGION=eu-west-1
# AWS_USE_PRESIGNED_UPLOADS=True
EOF
)
chmod 600 "${CHIEFONBOARDING_DIR}/.env"
unset CHIEF_SECRET_KEY_VALUE CHIEF_DB_PASSWORD_VALUE
if ((trace_was_on)); then set -x; fi
msg_ok "Installed ChiefOnboarding ${CHIEFONBOARDING_TAG}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/chiefonboarding.service
[Unit]
Description=ChiefOnboarding employee onboarding (official Docker image)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${CHIEFONBOARDING_DIR}
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
systemctl enable -q chiefonboarding
msg_ok "Created Service"

msg_info "Pulling ChiefOnboarding ${CHIEFONBOARDING_TAG} and PostgreSQL"
$STD docker pull "${CHIEFONBOARDING_IMAGE}:${CHIEFONBOARDING_TAG}"
$STD docker pull "${POSTGRES_IMAGE}"
msg_ok "Pulled ChiefOnboarding images"

msg_info "Starting ChiefOnboarding Service"
systemctl start chiefonboarding || {
  msg_error "ChiefOnboarding failed to start; inspect: journalctl -u chiefonboarding -n 100 --no-pager"
  exit 1
}
# Poll the app's own health endpoint on loopback (compose up returns long
# before the web entrypoint finishes collectstatic/migrate and gunicorn
# serves). Fail the install loudly instead of reporting a broken
# container as success.
health_ready=0
for _ in $(seq 1 90); do
  if curl -fsS --max-time 5 http://127.0.0.1:8000/health >/dev/null 2>&1; then
    health_ready=1
    break
  fi
  if ! systemctl is-active --quiet chiefonboarding; then
    break
  fi
  sleep 2
done
if [[ "${health_ready}" != "1" ]]; then
  msg_error "ChiefOnboarding did not answer on http://127.0.0.1:8000/health (check: journalctl -u chiefonboarding -n 50)"
  exit 1
fi
printf '%s\n' "${CHIEFONBOARDING_TAG}" >"${CHIEFONBOARDING_DIR}/VERSION"
msg_ok "Started ChiefOnboarding Service"

motd_ssh
customize
cleanup_lxc
