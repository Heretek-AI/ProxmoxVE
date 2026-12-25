#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/anonaddy/docker

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# addy.io is published by upstream only as the anonaddy/anonaddy
# Docker image (an s6-overlay rootfs running Postfix, Rspamd, nginx,
# php-fpm, the queue worker and cron), deployed through the Compose
# example in examples/compose/compose.yml of anonaddy/docker: the
# addy service on ports 25 (Postfix SMTP) and 8000 (web), a MariaDB
# 12 service and a Redis 8 Alpine service, with ./data, ./db and
# ./redis bind mounts (re-verified 2026-12-15 against
# examples/compose/compose.yml, examples/compose/addy.env and the
# upstream README's environment/port/volume tables). This installer
# deploys that same stack with Docker Compose inside the LXC, every
# image pinned by version and digest, persistent bind mounts under
# /opt/addy-io (the addy service's /data among them), and per-install
# generated secrets. There is no trimmed variant: the single addy
# image contains the whole mail stack, and without MariaDB it does
# not run.
ADDY_DIR="/opt/addy-io"
# Pinned to the addy.io 1.7.4 release (the newest upstream release at
# the time of writing; Docker Hub's latest tag carries the same
# digest). Re-verify the digest against
# https://hub.docker.com/v2/repositories/anonaddy/anonaddy/tags/1.7.4
# before bumping. The MariaDB and Redis digests are pinned inline in
# the compose file below (mariadb:12 and redis:8-alpine as read live
# at pin time) and are bumped manually.
ADDY_PINNED_VERSION="1.7.4"
ADDY_PINNED_DIGEST="sha256:3901fd82ee7d80feeea4bb5a032fdcf0a96cf359a553ce89c72604e37c97e2ad"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Free host port 25 for the addy container -------------------------------
# The addy container publishes 0.0.0.0:25 (Postfix SMTP). Docker cannot
# bind that port while ANY process in this LXC already holds a listener
# on :25 -- the binding fails with "address already in use" even when
# the conflicting listener is loopback-only (127.0.0.1:25 / [::1]:25),
# because a wildcard bind overlaps it. The Debian base template ships
# a host Postfix (the `master` process) listening on loopback :25, so
# `compose up` fails and the addy-io systemd unit fails with it.
# The addy image's own Postfix (inside the container) is the only SMTP
# listener this LXC needs, so stop, disable and mask the host MTAs
# (Postfix, Exim, sendmail-compatible) BEFORE the first compose start.
# Masking (not just stopping) keeps the host MTA from coming back on
# boot or via an apt hook, which would break every later restart.
# This is idempotent: units that do not exist are skipped. A listener
# on :25 held by something else entirely is reported, not killed.
msg_info "Freeing host port 25 for the addy container"
for addy_host_mta in postfix exim4 sendmail; do
  if systemctl list-unit-files --no-legend "${addy_host_mta}.service" 2>/dev/null | grep -q .; then
    systemctl stop "${addy_host_mta}" 2>/dev/null || true
    systemctl disable "${addy_host_mta}" 2>/dev/null || true
    systemctl mask "${addy_host_mta}" 2>/dev/null || true
    msg_info "Stopped, disabled and masked host mail service: ${addy_host_mta}"
  fi
done
unset addy_host_mta
# Fail closed with a clear cause if :25 is still held (e.g. by a
# non-MTA process): starting compose now would only fail later with
# the opaque bind error and a failed systemd unit.
if ss -tln 2>/dev/null | grep -Eq '[:.]25[[:space:]]'; then
  msg_error "Port 25 is still in use inside this container (see: ss -tlnp); the addy container cannot bind it. Stop the conflicting listener, then re-run the installer."
  exit 1
fi
msg_ok "Host port 25 is free for the addy container"

# --- addy.io hostname and domain --------------------------------------------
# ADDY_HOSTNAME becomes ANONADDY_HOSTNAME (the FQDN of this mail
# server, used to validate records on user-added custom domains) and
# the host of APP_URL. Override at create time with
# var_addy_io_hostname=<fqdn-you-own> (its DNS A record must point at
# this container and its reverse DNS must point back before
# production use). Without it the container's first IPv4 address is
# used and the domain falls back to the placeholder example.local
# below.
ADDY_HOSTNAME="${var_addy_io_hostname:-}"
if [[ -z "${ADDY_HOSTNAME}" ]]; then
  ADDY_HOSTNAME="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
fi
if [[ -z "${ADDY_HOSTNAME}" ]]; then
  msg_error "Could not determine this container's IP address; set var_addy_io_hostname to a hostname or IP and re-create."
  exit 1
fi

is_valid_ipv4() {
  local candidate="$1"
  local octet
  [[ "${candidate}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a parts=()
  local old_ifs="${IFS}"
  IFS='.'
  read -ra parts <<<"${candidate}"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

is_valid_domain() {
  local candidate="$1"
  [[ "${candidate}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

ADDY_HOSTNAME_IS_IP=0
if is_valid_ipv4 "${ADDY_HOSTNAME}"; then
  ADDY_HOSTNAME_IS_IP=1
elif ! is_valid_domain "${ADDY_HOSTNAME}"; then
  msg_error "Invalid var_addy_io_hostname: ${ADDY_HOSTNAME} (expected a bare DNS hostname or IPv4 address, no scheme, port or path)"
  exit 1
fi

# Mail domain (ANONADDY_DOMAIN, and ANONADDY_ALL_DOMAINS): the root
# domain aliases are received at. Defaults to the hostname with its
# first label stripped when the hostname has more than two labels
# (mail.example.com -> example.com), the hostname itself for a
# two-label name, and the placeholder example.local when only an IP
# is known. Override at create time with
# var_addy_io_domain=<your-domain>.
ADDY_DOMAIN="${var_addy_io_domain:-}"
if [[ -n "${ADDY_DOMAIN}" ]] && ! is_valid_domain "${ADDY_DOMAIN}"; then
  msg_error "Invalid var_addy_io_domain: ${ADDY_DOMAIN} (expected a bare DNS domain such as example.com, no scheme, port or path)"
  exit 1
fi
if [[ -z "${ADDY_DOMAIN}" ]]; then
  if [[ "${ADDY_HOSTNAME_IS_IP}" -eq 1 ]]; then
    ADDY_DOMAIN="example.local"
    msg_warn "var_addy_io_hostname is unset and the container IP ${ADDY_HOSTNAME} is used: edit ANONADDY_DOMAIN, ANONADDY_HOSTNAME and APP_URL in ${ADDY_DIR}/.env to your real domain/hostname before production use, then restart addy-io (systemctl restart addy-io)."
  else
    # mail.example.com -> example.com; a two-label hostname
    # (example.com) is already the domain, keep it whole.
    if [[ "${ADDY_HOSTNAME}" == *.*.* ]]; then
      ADDY_DOMAIN="${ADDY_HOSTNAME#*.}"
    else
      ADDY_DOMAIN="${ADDY_HOSTNAME}"
    fi
  fi
fi

# The addy image serves plain HTTP on 8000 (upstream ships no TLS
# termination in the Compose example; there is a separate Traefik
# example upstream). APP_URL therefore points at the plain-HTTP
# address; when a TLS reverse proxy is put in front of port 8000,
# change APP_URL in ${ADDY_DIR}/.env to the https URL of that proxy
# and restart addy-io.
ADDY_APP_URL="http://${ADDY_HOSTNAME}:8000"

# --- addy.io version pin ------------------------------------------------------
# Empty var_addy_io_version installs the pinned release above. Any
# other version is structure-checked here and its Docker Hub digest
# is resolved live at install time; it cannot be pre-verified
# against a recorded digest the way the pin is, and says so.
ADDY_VERSION="${var_addy_io_version:-${ADDY_PINNED_VERSION}}"
if [[ ! "${ADDY_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_addy_io_version: ${ADDY_VERSION} (expected an addy.io release version such as ${ADDY_PINNED_VERSION})"
  exit 1
fi

resolve_addy_digest() {
  local version="$1" digest
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/anonaddy/anonaddy/tags/${version}" |
    jq -r '.digest // empty')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${ADDY_VERSION}" == "${ADDY_PINNED_VERSION}" ]]; then
  ADDY_DIGEST="${ADDY_PINNED_DIGEST}"
else
  msg_warn "var_addy_io_version overrides the pinned addy.io ${ADDY_PINNED_VERSION}; resolving the ${ADDY_VERSION} digest live from Docker Hub (no recorded digest exists for it)"
  ADDY_DIGEST="$(resolve_addy_digest "${ADDY_VERSION}")" || {
    msg_error "Could not resolve the Docker Hub digest for addy.io ${ADDY_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# Timezone for the container's TZ variable, taken from the LXC's own
# /etc/timezone and validated before it is written to .env; anything
# unexpected falls back to UTC rather than writing an arbitrary value.
ADDY_TZ="$(cat /etc/timezone 2>/dev/null || echo UTC)"
[[ "${ADDY_TZ}" =~ ^[A-Za-z0-9_+\-/]+$ ]] || ADDY_TZ="UTC"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing addy.io ${ADDY_VERSION}"

install -d -m 0755 "${ADDY_DIR}" "${ADDY_DIR}/data" \
  "${ADDY_DIR}/db" "${ADDY_DIR}/redis"
# Upstream requires the /data volume to be owned by the PUID/PGID user
# (1000 in the image) or the container may not start.
chown 1000:1000 "${ADDY_DIR}/data" 2>/dev/null || true

# Per-install secrets: the MariaDB application password, the Laravel
# APP_KEY (base64-encoded 32 random bytes, per upstream's README) and
# the ANONADDY_SECRET used to hash anonymous-reply data. The MariaDB
# root password is left to the image's random-root-password mode, as
# upstream's example does, so no root credential is stored. All of
# these land in ${ADDY_DIR}/.env, which is mode 0600 root:root and is
# generated here, inside the container — never committed anywhere.
mysql_password="$(openssl rand -hex 32)"
app_key="base64:$(openssl rand -base64 32)"
anonaddy_secret="$(openssl rand -hex 32)"

{
  printf 'ADDY_VERSION=%s\n' "${ADDY_VERSION}"
  printf 'ADDY_DIGEST=%s\n' "${ADDY_DIGEST}"
  printf 'MYSQL_DATABASE=addy\n'
  printf 'MYSQL_USER=addy\n'
  printf 'MYSQL_PASSWORD=%s\n' "${mysql_password}"
  printf 'TZ=%s\n' "${ADDY_TZ}"
  printf 'PUID=1000\n'
  printf 'PGID=1000\n'
  printf 'APP_KEY=%s\n' "${app_key}"
  printf 'APP_DEBUG=false\n'
  printf 'APP_URL=%s\n' "${ADDY_APP_URL}"
  printf 'ANONADDY_DOMAIN=%s\n' "${ADDY_DOMAIN}"
  printf 'ANONADDY_ALL_DOMAINS=%s\n' "${ADDY_DOMAIN}"
  printf 'ANONADDY_HOSTNAME=%s\n' "${ADDY_HOSTNAME}"
  printf 'ANONADDY_SECRET=%s\n' "${anonaddy_secret}"
  printf 'ANONADDY_ENABLE_REGISTRATION=true\n'
  printf 'MAIL_FROM_NAME=addy.io\n'
  printf 'MAIL_FROM_ADDRESS=addy@%s\n' "${ADDY_DOMAIN}"
  printf 'POSTFIX_SMTPD_TLS=false\n'
  printf 'POSTFIX_SMTP_TLS=false\n'
} >"${ADDY_DIR}/.env"
chmod 0600 "${ADDY_DIR}/.env"

# The full upstream Compose example (see the header comment) with
# the version/digest pin moved to .env interpolation, image digests
# pinned, the bind mounts moved under /opt/addy-io, and the addy
# service's env_file pointed at the same generated .env. NET_BIND_SERVICE
# is granted explicitly so Postfix can bind the privileged SMTP port
# 25 under Docker-in-LXC. MariaDB starts with upstream's utf8mb4
# charset/collation command verbatim.
cat >"${ADDY_DIR}/docker-compose.yml" <<'EOF'
services:
  db:
    image: mariadb:12@sha256:627879448e584e4483ca080e2278c504e222324a745185b4e313a4e9a5ae3bba
    container_name: addy-io-db
    command:
      - "mariadbd"
      - "--character-set-server=utf8mb4"
      - "--collation-server=utf8mb4_unicode_ci"
    volumes:
      - /opt/addy-io/db:/var/lib/mysql
    environment:
      MARIADB_RANDOM_ROOT_PASSWORD: "yes"
      MYSQL_DATABASE: ${MYSQL_DATABASE}
      MYSQL_USER: ${MYSQL_USER}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD}
    restart: unless-stopped

  redis:
    image: redis:8-alpine@sha256:7c001f908c1ff6b7cb87fabf75dce17abea4de0f4a4a1e26d94a43a7c2a4ddb2
    container_name: addy-io-redis
    command: ["redis-server", "--appendonly", "yes"]
    volumes:
      - /opt/addy-io/redis:/data
    restart: unless-stopped

  addy:
    image: anonaddy/anonaddy:${ADDY_VERSION}@${ADDY_DIGEST}
    container_name: addy-io
    depends_on:
      - db
      - redis
    ports:
      - "25:25"
      - "8000:8000"
    cap_add:
      - NET_BIND_SERVICE
    volumes:
      - /opt/addy-io/data:/data
    env_file:
      - /opt/addy-io/.env
    environment:
      DB_HOST: db
      DB_DATABASE: ${MYSQL_DATABASE}
      DB_USERNAME: ${MYSQL_USER}
      DB_PASSWORD: ${MYSQL_PASSWORD}
      REDIS_HOST: redis
    restart: unless-stopped
EOF
chmod 0644 "${ADDY_DIR}/docker-compose.yml"
msg_ok "Installed addy.io ${ADDY_VERSION} configuration"

# Config sanity: render the compose file now, before pulling or
# starting anything, so a bad pin or interpolation fails the install
# here instead of at first boot.
msg_info "Validating addy.io Compose configuration"
if ! $STD docker compose -p addy-io --project-directory "${ADDY_DIR}" -f "${ADDY_DIR}/docker-compose.yml" config -q; then
  msg_error "The generated ${ADDY_DIR}/docker-compose.yml does not render (docker compose config failed); refusing to start addy.io"
  exit 1
fi
msg_ok "Validated addy.io Compose configuration"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/addy-io.service <<'EOF'
[Unit]
Description=addy.io mail forwarder (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/addy-io
ExecStart=/usr/bin/docker compose -p addy-io up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p addy-io down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling addy.io Docker Images"
cd "${ADDY_DIR}" || exit 1
$STD docker compose -p addy-io pull
msg_ok "Pulled addy.io Docker Images"

msg_info "Starting addy.io Service"
$STD systemctl enable --now addy-io
msg_ok "Started addy.io Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until the
# web interface answers on 127.0.0.1:8000 and Postfix accepts a TCP
# connection on 127.0.0.1:25 before claiming success; the
# customize/marker step below runs only after this verified start.
# The first boot also runs the s6 init and database migrations.
msg_info "Waiting for addy.io services"
services_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8000/ >/dev/null 2>&1 &&
    (exec 3<>/dev/tcp/127.0.0.1/25) 2>/dev/null; then
    services_ready=1
    break
  fi
  sleep 5
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "addy.io services did not become ready (check: journalctl -u addy-io -n 50; docker compose -p addy-io logs)"
  exit 1
fi
msg_ok "addy.io services are ready"

msg_info "Next steps: create the first addy.io user (interactive, inside this container): docker compose -p addy-io --project-directory /opt/addy-io exec addy anonaddy anonaddy:create-user \"<username>\" \"<email>\" - then publish the DNS records for your domain (MX pointing at this host, SPF, DKIM and reverse DNS/PTR; see the frontend notes) before sending or receiving mail."

motd_ssh
customize
cleanup_lxc
