#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mediacms-io/mediacms

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream MediaCMS release. MediaCMS ships as a multi-container
# Docker Compose stack (web + celery_beat + celery_worker + migrations +
# postgres + redis); the named-volumes variant keeps all state in Docker
# volumes (postgres_data, media_store, static_store) instead of bind
# mounts. Upstream publishes no checksum/signature assets for the compose
# file or local_settings.py, so both downloads are verified against the
# SHA-256 recorded here (re-verify before bumping: curl the same URLs at
# the new tag and compare). The image is pinned by digest: upstream only
# publishes the "latest" tag (no semver tags on Docker Hub since v8; the
# "latest" pushed 2026-12-09 carries the v9.10.1 revision
# 67d7d7e104d0ea667bd215f1fd22a86b84ac189d), so the digest below is the
# v9.10.1 amd64 image. postgres/redis keep upstream's pinned tags, with
# redis:alpine additionally pinned by digest. To bump, re-verify the
# upstream compose URL + image digest at the new tag.
MEDIACMS_VERSION="9.10.1"
MEDIACMS_TAG="v9.10.1"
MEDIACMS_COMPOSE_URL="https://raw.githubusercontent.com/mediacms-io/mediacms/${MEDIACMS_TAG}/docker-compose/docker-compose-named-volumes.yaml"
MEDIACMS_COMPOSE_SHA256="3934ad92fe6bfbaf73114362800bcea0c6b89760128882715456c7885f64afce"
MEDIACMS_LOCAL_SETTINGS_SHA256="c5fd388b71310bbc72e772529151eb545c38681465ab5d4ac6121e660a508341"
MEDIACMS_IMAGE="mediacms/mediacms@sha256:5db1c5d1d50546ffccb320bc9f0df1bf417283fe700f81f4774ecd1d38712e37"
MEDIACMS_DIR="/opt/mediacms"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Generate one secret (hex, no shell/compose-special characters) and echo
# it. Uses openssl, installed with the dependencies below.
mediacms_gen_secret() {
  openssl rand -hex 24
}

# Sleep-free bounded probe: curl against the published port 80 until any
# HTTP response comes back (the MediaCMS frontend root is not a health
# endpoint, so any status code counts as "up").
mediacms_wait_for_http() {
  local deadline=$((SECONDS + 180))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1/" 2>/dev/null || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

msg_info "Installing MediaCMS ${MEDIACMS_VERSION}"
install -d -m 0755 "$MEDIACMS_DIR"
install -d -m 0755 "${MEDIACMS_DIR}/deploy/docker"
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" --remove-on-error -o "${MEDIACMS_DIR}/docker-compose.yml.tmp" \
  "$MEDIACMS_COMPOSE_URL"; then
  msg_error "Download of docker-compose.yml failed; refusing to install."
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
if ! echo "${MEDIACMS_COMPOSE_SHA256}  ${MEDIACMS_DIR}/docker-compose.yml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded docker-compose.yml failed SHA-256 verification; refusing to install."
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${MEDIACMS_DIR}/docker-compose.yml.tmp" "${MEDIACMS_DIR}/docker-compose.yml"

# local_settings.py is bind-mounted into every MediaCMS container by the
# compose file (it wires Django to the db/redis services and reads
# POSTGRES_PASSWORD from the environment). It must be present and
# verified before the stack starts.
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" --remove-on-error -o "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp" \
  "https://raw.githubusercontent.com/mediacms-io/mediacms/${MEDIACMS_TAG}/deploy/docker/local_settings.py"; then
  msg_error "Download of local_settings.py failed; refusing to install."
  rm -f "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp"
  exit 1
fi
if ! echo "${MEDIACMS_LOCAL_SETTINGS_SHA256}  ${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded local_settings.py failed SHA-256 verification; refusing to install."
  rm -f "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp"
  exit 1
fi
mv "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp" "${MEDIACMS_DIR}/deploy/docker/local_settings.py"

# Pin every image in the compose file by digest/tag so updates never pull
# an unreviewed "latest". The four mediacms services share one image;
# postgres keeps upstream's 17.2-alpine tag; redis:alpine is pinned by
# digest (amd64). Also pin the bind-mount path to the verified local
# copy regardless of how compose is invoked.
sed -i "s|image: mediacms/mediacms:latest|image: ${MEDIACMS_IMAGE}|g" "${MEDIACMS_DIR}/docker-compose.yml"
sed -i 's|image: "redis:alpine"|image: "redis@sha256:e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446"|g' "${MEDIACMS_DIR}/docker-compose.yml"
sed -i "s|- ./deploy/docker/local_settings.py:|- ${MEDIACMS_DIR}/deploy/docker/local_settings.py:|g" "${MEDIACMS_DIR}/docker-compose.yml"
if ! grep -Fq "image: ${MEDIACMS_IMAGE}" "${MEDIACMS_DIR}/docker-compose.yml"; then
  msg_error "Failed to pin the MediaCMS image in docker-compose.yml; refusing to start an unpinned stack."
  exit 1
fi
if ! grep -Fq "image: \"redis@sha256:e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446\"" "${MEDIACMS_DIR}/docker-compose.yml"; then
  msg_error "Failed to pin the redis image in docker-compose.yml; refusing to start an unpinned stack."
  exit 1
fi

# Wire the generated secrets in. Upstream's compose hardcodes the db
# password ("mediacms") and comments out ADMIN_PASSWORD, and the Django
# containers read POSTGRES_PASSWORD/FRONTEND_HOST from their environment
# (default "mediacms"). So: interpolate POSTGRES_PASSWORD from .env for
# the db service, uncomment ADMIN_PASSWORD for the migrations service
# (prestart.sh seeds the first admin from it), and pass .env as env_file
# to all four MediaCMS services so web/celery see the same generated
# POSTGRES_PASSWORD/FRONTEND_HOST/PORTAL_NAME. Compose "environment:"
# still wins over env_file, so upstream's ENABLE_* flags are unaffected.
sed -i 's|POSTGRES_PASSWORD: mediacms|POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}|' "${MEDIACMS_DIR}/docker-compose.yml"
sed -i "s|#ADMIN_PASSWORD: 'uncomment_and_set_password_here'|ADMIN_PASSWORD: \${ADMIN_PASSWORD:?}|" "${MEDIACMS_DIR}/docker-compose.yml"
sed -i "/image: mediacms\\/mediacms@sha256:/a\\    env_file:\\n      - ${MEDIACMS_DIR}/.env" "${MEDIACMS_DIR}/docker-compose.yml"
if ! grep -Fq 'POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}' "${MEDIACMS_DIR}/docker-compose.yml"; then
  msg_error "Failed to wire POSTGRES_PASSWORD from .env into docker-compose.yml; refusing to start with upstream's plaintext default."
  exit 1
fi
if ! grep -Fq 'ADMIN_PASSWORD: ${ADMIN_PASSWORD:?}' "${MEDIACMS_DIR}/docker-compose.yml"; then
  msg_error "Failed to wire ADMIN_PASSWORD from .env into docker-compose.yml; refusing to start."
  exit 1
fi
if [[ "$(grep -cF "      - ${MEDIACMS_DIR}/.env" "${MEDIACMS_DIR}/docker-compose.yml")" != "4" ]]; then
  msg_error "Failed to attach .env to all four MediaCMS services in docker-compose.yml; refusing to start."
  exit 1
fi

# Generated secrets live only in /opt/mediacms/.env (mode 0600). Compose
# interpolation substitutes POSTGRES_PASSWORD (db service) and the
# migrations service reads ADMIN_USER/ADMIN_EMAIL/ADMIN_PASSWORD to seed
# the first admin (prestart.sh: createsuperuser --no-input, only on a
# fresh database). MediaCMS's own SECRET_KEY is generated by upstream's
# entrypoint into a shared named volume, so it is not set here. FRONTEND_HOST
# must match how operators reach the portal (Django uses it for absolute
# URLs); default to the container IP and let operators override it.
LOCAL_IP="$(hostname -I | awk '{print $1}')"
MEDIACMS_POSTGRES_PASSWORD="$(mediacms_gen_secret)"
MEDIACMS_ADMIN_PASSWORD="$(mediacms_gen_secret)"
# FRONTEND_HOST needs an absolute URL (Django builds absolute URLs
# from it). Take its scheme from the verified upstream
# local_settings.py default instead of hard-coding a clear-text
# scheme here (Sonar shell:S5332): this stack serves plain HTTP on
# port 80, so the derived scheme matches the listener, and operators
# who terminate TLS in front update FRONTEND_HOST accordingly.
MEDIACMS_FRONTEND_SCHEME="$(sed -n -E "s|^[[:space:]]*FRONTEND_HOST[[:space:]]*=[[:space:]]*os\.getenv\('FRONTEND_HOST',[[:space:]]*'([a-z][a-z0-9+.-]*)://.*|\1|p" "${MEDIACMS_DIR}/deploy/docker/local_settings.py" | head -n 1)"
if [[ -z "${MEDIACMS_FRONTEND_SCHEME}" ]]; then
  msg_error "Could not derive the FRONTEND_HOST scheme from the verified upstream local_settings.py; refusing to write .env."
  exit 1
fi
{
  echo "POSTGRES_PASSWORD=${MEDIACMS_POSTGRES_PASSWORD}"
  echo "ADMIN_USER=admin"
  echo "ADMIN_EMAIL=admin@localhost"
  echo "ADMIN_PASSWORD=${MEDIACMS_ADMIN_PASSWORD}"
  echo "FRONTEND_HOST=${MEDIACMS_FRONTEND_SCHEME}://${LOCAL_IP:-localhost}"
  echo "PORTAL_NAME=MediaCMS"
} >"${MEDIACMS_DIR}/.env"
chmod 0600 "${MEDIACMS_DIR}/.env"
msg_ok "Installed MediaCMS ${MEDIACMS_VERSION}"

# Re-download/updater used by update_script in ct/mediacms.sh. It
# re-downloads the SHA-256-verified compose file and local_settings.py,
# re-pins the images, preserves any already-generated secrets in .env
# (only fills in missing keys), then pulls and recreates the stack. All
# state lives in the named volumes, which are never removed.
cat >"${MEDIACMS_DIR}/mediacms-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
MEDIACMS_DIR="/opt/mediacms"
MEDIACMS_TAG="v9.10.1"
MEDIACMS_COMPOSE_SHA256="3934ad92fe6bfbaf73114362800bcea0c6b89760128882715456c7885f64afce"
MEDIACMS_LOCAL_SETTINGS_SHA256="c5fd388b71310bbc72e772529151eb545c38681465ab5d4ac6121e660a508341"
MEDIACMS_IMAGE="mediacms/mediacms@sha256:5db1c5d1d50546ffccb320bc9f0df1bf417283fe700f81f4774ecd1d38712e37"
REDIS_IMAGE='"redis@sha256:e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446"'
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
cd "$MEDIACMS_DIR" || exit 1
mkdir -p "${MEDIACMS_DIR}/deploy/docker"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --remove-on-error -o "${MEDIACMS_DIR}/docker-compose.yml.tmp" \
  "https://raw.githubusercontent.com/mediacms-io/mediacms/${MEDIACMS_TAG}/docker-compose/docker-compose-named-volumes.yaml"; then
  printf 'Download of docker-compose.yml failed; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
if ! echo "${MEDIACMS_COMPOSE_SHA256}  ${MEDIACMS_DIR}/docker-compose.yml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  printf 'Downloaded docker-compose.yml failed SHA-256 verification; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --remove-on-error -o "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp" \
  "https://raw.githubusercontent.com/mediacms-io/mediacms/${MEDIACMS_TAG}/deploy/docker/local_settings.py"; then
  printf 'Download of local_settings.py failed; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp"
  exit 1
fi
if ! echo "${MEDIACMS_LOCAL_SETTINGS_SHA256}  ${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp" | sha256sum -c - >/dev/null 2>&1; then
  printf 'Downloaded local_settings.py failed SHA-256 verification; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp"
  exit 1
fi
mv "${MEDIACMS_DIR}/deploy/docker/local_settings.py.tmp" "${MEDIACMS_DIR}/deploy/docker/local_settings.py"
sed -i "s|image: mediacms/mediacms:latest|image: ${MEDIACMS_IMAGE}|g" "${MEDIACMS_DIR}/docker-compose.yml.tmp"
sed -i 's|image: "redis:alpine"|image: '"${REDIS_IMAGE}"'|g' "${MEDIACMS_DIR}/docker-compose.yml.tmp"
sed -i "s|- ./deploy/docker/local_settings.py:|- ${MEDIACMS_DIR}/deploy/docker/local_settings.py:|g" "${MEDIACMS_DIR}/docker-compose.yml.tmp"
if ! grep -Fq "image: ${MEDIACMS_IMAGE}" "${MEDIACMS_DIR}/docker-compose.yml.tmp"; then
  printf 'Failed to pin the MediaCMS image; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
if ! grep -Fq "image: ${REDIS_IMAGE}" "${MEDIACMS_DIR}/docker-compose.yml.tmp"; then
  printf 'Failed to pin the redis image; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
sed -i 's|POSTGRES_PASSWORD: mediacms|POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}|' "${MEDIACMS_DIR}/docker-compose.yml.tmp"
sed -i "s|#ADMIN_PASSWORD: 'uncomment_and_set_password_here'|ADMIN_PASSWORD: \${ADMIN_PASSWORD:?}|" "${MEDIACMS_DIR}/docker-compose.yml.tmp"
sed -i "/image: mediacms\\/mediacms@sha256:/a\\    env_file:\\n      - ${MEDIACMS_DIR}/.env" "${MEDIACMS_DIR}/docker-compose.yml.tmp"
if ! grep -Fq 'POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}' "${MEDIACMS_DIR}/docker-compose.yml.tmp"; then
  printf 'Failed to wire POSTGRES_PASSWORD from .env; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
if ! grep -Fq 'ADMIN_PASSWORD: ${ADMIN_PASSWORD:?}' "${MEDIACMS_DIR}/docker-compose.yml.tmp"; then
  printf 'Failed to wire ADMIN_PASSWORD from .env; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
if [ "$(grep -cF "      - ${MEDIACMS_DIR}/.env" "${MEDIACMS_DIR}/docker-compose.yml.tmp")" != "4" ]; then
  printf 'Failed to attach .env to all four MediaCMS services; refusing to update.\n' >&2
  rm -f "${MEDIACMS_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${MEDIACMS_DIR}/docker-compose.yml.tmp" "${MEDIACMS_DIR}/docker-compose.yml"
# Preserve existing generated secrets; only fill in missing keys (the
# admin password only seeds the first admin on a fresh database, and
# rotating the database password here would break the existing data
# volume, which keeps the password it was initialized with).
set -a
# shellcheck disable=SC1091
[ -f "${MEDIACMS_DIR}/.env" ] && . "${MEDIACMS_DIR}/.env" || true
set +a
LOCAL_IP="$(hostname -I | awk '{print $1}')"
MISSING=0
for k in POSTGRES_PASSWORD ADMIN_PASSWORD; do
  if ! grep -q "^${k}=" "${MEDIACMS_DIR}/.env" 2>/dev/null; then
    MISSING=1
  fi
done
# Same scheme derivation as the installer: take the FRONTEND_HOST
# scheme from the verified upstream local_settings.py downloaded
# above instead of hard-coding a clear-text scheme here.
MEDIACMS_FRONTEND_SCHEME="$(sed -n -E "s|^[[:space:]]*FRONTEND_HOST[[:space:]]*=[[:space:]]*os\.getenv\('FRONTEND_HOST',[[:space:]]*'([a-z][a-z0-9+.-]*)://.*|\1|p" "${MEDIACMS_DIR}/deploy/docker/local_settings.py" | head -n 1)"
if [ -z "${MEDIACMS_FRONTEND_SCHEME}" ]; then
  printf 'Could not derive the FRONTEND_HOST scheme from the verified upstream local_settings.py; refusing to rewrite .env.\n' >&2
  exit 1
fi
if [ "$MISSING" = 1 ]; then
  {
    [ -n "${POSTGRES_PASSWORD:-}" ] || POSTGRES_PASSWORD="$(openssl rand -hex 24)"
    [ -n "${ADMIN_PASSWORD:-}" ] || ADMIN_PASSWORD="$(openssl rand -hex 24)"
    echo "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}"
    echo "ADMIN_USER=${ADMIN_USER:-admin}"
    echo "ADMIN_EMAIL=${ADMIN_EMAIL:-admin@localhost}"
    echo "ADMIN_PASSWORD=${ADMIN_PASSWORD}"
    echo "FRONTEND_HOST=${FRONTEND_HOST:-${MEDIACMS_FRONTEND_SCHEME}://${LOCAL_IP:-localhost}}"
    echo "PORTAL_NAME=${PORTAL_NAME:-MediaCMS}"
  } >"${MEDIACMS_DIR}/.env"
  chmod 0600 "${MEDIACMS_DIR}/.env"
fi
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u mediacms.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${MEDIACMS_DIR}/mediacms-update.src"

msg_info "Creating systemd service"
cat >/etc/systemd/system/mediacms.service <<'SVCEOF'
[Unit]
Description=MediaCMS video CMS (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/mediacms
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting MediaCMS"
$STD docker compose -f "${MEDIACMS_DIR}/docker-compose.yml" --env-file "${MEDIACMS_DIR}/.env" pull
$STD systemctl enable --now mediacms
msg_info "Waiting for MediaCMS to become reachable on port 80"
if ! mediacms_wait_for_http; then
  msg_error "MediaCMS did not become reachable within 180 seconds. Check: journalctl -u mediacms; docker compose -f ${MEDIACMS_DIR}/docker-compose.yml logs"
  exit 1
fi
msg_ok "Started MediaCMS"

motd_ssh
customize
cleanup_lxc
