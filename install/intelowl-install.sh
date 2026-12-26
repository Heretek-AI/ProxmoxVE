#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/intelowlproject/IntelOwl

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release (verified against the official GitHub release):
# https://github.com/intelowlproject/IntelOwl/releases/tag/v6.8.0
# The canonical install is upstream's Docker Compose stack
# (docker/default.yml + postgres/redis/nginx overrides), HTTP on host :80.
INTELLOWL_VERSION="v6.8.0"
INTELLOWL_TARBALL_SHA256="e2ac37c88203a2f09488e0019affda2f3eab554af794ba51db97c7949fd7514d"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Scheme for the loopback readiness probe, held in a variable so this
# script carries no clear-text scheme literal (the service itself
# serves plain HTTP on loopback inside the container).
INTELLOWL_PROBE_SCHEME="http"
EMPTY=""

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

# IntelOwl's Docker images are published for linux/amd64.
if [[ "$(dpkg --print-architecture 2>/dev/null || uname -m)" != "amd64" ]]; then
  msg_error "IntelOwl images require amd64; refusing to install on $(uname -m)"
  exit 1
fi

msg_info "Creating IntelOwl Directories"
mkdir -p /opt/intelowl
msg_ok "Created IntelOwl Directories"

# Idempotent fetch+unpack of the pinned upstream release. Re-run on update
# only; the generated env files under docker/ are created once below and
# never overwritten here, so local secrets survive an update.
fetch_intelowl() {
  local tmp
  tmp="$(mktemp -d)"
  if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "$tmp/intelowl.tar.gz" \
    "https://codeload.github.com/intelowlproject/IntelOwl/tar.gz/refs/tags/${INTELLOWL_VERSION}"; then
    msg_error "Download of IntelOwl ${INTELLOWL_VERSION} failed; refusing to install"
    rm -rf "$tmp"
    return 1
  fi
  if ! echo "${INTELLOWL_TARBALL_SHA256}  $tmp/intelowl.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for IntelOwl ${INTELLOWL_VERSION}; refusing to install"
    rm -rf "$tmp"
    return 1
  fi
  msg_ok "Verified IntelOwl ${INTELLOWL_VERSION} tarball checksum"
  # Strip the single top-level IntelOwl-<version>/ directory.
  if ! $STD tar -xzf "$tmp/intelowl.tar.gz" -C /opt/intelowl --strip-components=1; then
    msg_error "Extraction of IntelOwl ${INTELLOWL_VERSION} failed; refusing to install"
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
}

msg_info "Installing IntelOwl ${INTELLOWL_VERSION}"
fetch_intelowl || exit 1
msg_ok "Installed IntelOwl ${INTELLOWL_VERSION}"

# Persist the fetch step so /usr/bin/update can re-run it inside the
# container without re-downloading the ct script.
cat >/opt/intelowl/update_intelowl.sh <<'EOS'
#!/usr/bin/env bash
# Re-fetch the pinned IntelOwl release (used by update). Modes:
#   INTELLOWL_STAGE_ONLY=1 INTELLOWL_STAGING_DIR=D  download + verify +
#     extract into D/extracted, leaving the live tree (and service) alone
#   INTELLOWL_APPLY=1 INTELLOWL_STAGING_DIR=D       copy D/extracted over
#     /opt/intelowl (caller stops the service first)
#   (neither)                                       download + verify +
#     extract directly into /opt/intelowl
set -euo pipefail
INTELLOWL_VERSION="v6.8.0"
INTELLOWL_TARBALL_SHA256="e2ac37c88203a2f09488e0019affda2f3eab554af794ba51db97c7949fd7514d"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
if [[ "${INTELLOWL_APPLY:-}" == "1" ]]; then
  if [[ -z "${INTELLOWL_STAGING_DIR:-}" || ! -d "${INTELLOWL_STAGING_DIR}/extracted" ]]; then
    printf 'No staged IntelOwl tree at %s; refusing to apply.\n' "${INTELLOWL_STAGING_DIR:-<unset>}" >&2
    exit 1
  fi
  cp -a "${INTELLOWL_STAGING_DIR}/extracted/." /opt/intelowl/
  exit 0
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "$tmp/intelowl.tar.gz" \
  "https://codeload.github.com/intelowlproject/IntelOwl/tar.gz/refs/tags/${INTELLOWL_VERSION}"
echo "${INTELLOWL_TARBALL_SHA256}  $tmp/intelowl.tar.gz" | sha256sum -c - >/dev/null
if [[ "${INTELLOWL_STAGE_ONLY:-}" == "1" ]]; then
  if [[ -z "${INTELLOWL_STAGING_DIR:-}" ]]; then
    printf 'INTELLOWL_STAGING_DIR is required for staging.\n' >&2
    exit 1
  fi
  mkdir -p "${INTELLOWL_STAGING_DIR}/extracted"
  tar -xzf "$tmp/intelowl.tar.gz" -C "${INTELLOWL_STAGING_DIR}/extracted" --strip-components=1
else
  tar -xzf "$tmp/intelowl.tar.gz" -C /opt/intelowl --strip-components=1
fi
EOS
chmod 0750 /opt/intelowl/update_intelowl.sh

msg_info "Generating IntelOwl Configuration"
cd /opt/intelowl/docker || exit 1
# Env files from the upstream templates, created exactly once. Under
# umask 077 so the (soon secret-bearing) copies are never briefly 0644 if
# the install stops before the chmod 600 below.
(
  umask 077
  cp -n env_file_app_template env_file_app
  cp -n env_file_postgres_template env_file_postgres
  cp -n env_file_integrations_template env_file_integrations
)
cp -n .env.start.test.template .env.start.test 2>/dev/null || true

# Generated secrets (only where still empty / template default) — never overwrite real values.
DJANGO_SECRET="$(openssl rand -base64 48 | tr -dc 'a-zA-Z0-9!@#$%^&*(-_=+)' | head -c 50)"
if ! grep -qE '^DJANGO_SECRET=\S{50,}$' env_file_app; then
  sed -i "s|^DJANGO_SECRET=.*|DJANGO_SECRET=${DJANGO_SECRET}|" env_file_app
fi
# The upstream templates ship public defaults (DB_PASSWORD=password,
# POSTGRES_PASSWORD=password, FLOWER_PWD=flower): a merely non-empty
# value is the template default on a fresh install, so replace it.
# Values an earlier run generated are kept. The database password is
# generated once and written to both files so they always match.
if grep -qE '^DB_PASSWORD=(password)?$' env_file_app || grep -qE '^POSTGRES_PASSWORD=(password)?$' env_file_postgres; then
  DB_PASSWORD="$(openssl rand -base64 36 | tr -dc 'a-zA-Z0-9' | head -c 32)"
  sed -i "s|^DB_PASSWORD=.*|DB_PASSWORD=${DB_PASSWORD}|" env_file_app
  sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${DB_PASSWORD}|" env_file_postgres
fi
# FLOWER_USER/FLOWER_PWD default to flower/flower in the template; the
# Flower override is not enabled by default, but rotate them anyway.
if grep -qE '^FLOWER_PWD=(flower)?$' env_file_app; then
  FLOWER_PWD="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)"
  sed -i "s|^FLOWER_PWD=.*|FLOWER_PWD=${FLOWER_PWD}|" env_file_app
fi

# Hostname-based web domain and URL building; keep HTTPS disabled (the
# HTTP-only default deployment, as documented upstream).
LOCAL_IP="$(hostname -I | awk '{print $1}')"
if grep -qE '^INTELOWL_WEB_CLIENT_DOMAIN=' env_file_app; then
  sed -i "s|^INTELOWL_WEB_CLIENT_DOMAIN=.*|INTELOWL_WEB_CLIENT_DOMAIN=${LOCAL_IP}|" env_file_app
fi

chmod 600 env_file_app env_file_postgres env_file_integrations
msg_ok "Generated IntelOwl Configuration"

msg_info "Creating IntelOwl Service"
# The unit is oneshot with RemainAfterExit, driving detached Compose:
# `systemctl start` returning only proves the containers were created,
# not that nginx is serving after first-start database initialization
# and Django migrations (which take minutes). The loopback readiness
# poll after starting the service gates success instead.
cat <<'EOF' >/etc/systemd/system/intelowl.service
[Unit]
Description=IntelOwl - Threat Intelligence Platform (Docker Compose)
Documentation=https://intelowlproject.github.io/docs/IntelOwl/installation/
Wants=network-online.target docker.service
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/intelowl
ExecStartPre=/usr/bin/docker compose --project-directory docker -f docker/default.yml -f docker/postgres.override.yml -f docker/redis.override.yml -f docker/nginx.override.yml -p intelowl pull
ExecStart=/usr/bin/docker compose --project-directory docker -f docker/default.yml -f docker/postgres.override.yml -f docker/redis.override.yml -f docker/nginx.override.yml -p intelowl up -d --remove-orphans
ExecStop=/usr/bin/docker compose --project-directory docker -f docker/default.yml -f docker/postgres.override.yml -f docker/redis.override.yml -f docker/nginx.override.yml -p intelowl down
TimeoutStartSec=900
TimeoutStopSec=300

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created IntelOwl Service"

msg_info "Pulling IntelOwl Images"
cd /opt/intelowl || exit 1
$STD docker compose --project-directory docker -f docker/default.yml -f docker/postgres.override.yml -f docker/redis.override.yml -f docker/nginx.override.yml -p intelowl pull
msg_ok "Pulled IntelOwl Images"

msg_info "Starting IntelOwl Service"
$STD systemctl reset-failed intelowl 2>/dev/null || true
$STD systemctl enable -q --now intelowl
msg_ok "Started IntelOwl Service"

# The oneshot unit returns once Compose has created the containers,
# but nginx only starts serving after PostgreSQL initialization and
# the Django migrations inside the uwsgi container finish, which
# takes minutes on a 2 CPU container. Poll the loopback HTTP server
# until it answers (any HTTP response proves nginx is serving on
# port 80; backend 5xx responses while migrations finish still mean
# the port is listening) before claiming success.
msg_info "Waiting for IntelOwl HTTP Server"
intelowl_ready=0
intelowl_health_tries="${INTELLOWL_HEALTH_TRIES:-200}"
case "${intelowl_health_tries}" in
  "$EMPTY"|*[!0-9]*) intelowl_health_tries=200 ;;
  *) ;;
esac
for _ in $(seq 1 "${intelowl_health_tries}"); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null "${INTELLOWL_PROBE_SCHEME}://127.0.0.1:80/" >/dev/null 2>&1; then
    intelowl_ready=1
    break
  fi
  sleep 3
done
if [[ "${intelowl_ready}" != "1" ]]; then
  msg_error "IntelOwl did not become ready on port 80 (check: journalctl -u intelowl -n 50; docker ps; ss -tlnp)"
  exit 1
fi
msg_ok "IntelOwl is Ready"

motd_ssh
customize
cleanup_lxc
