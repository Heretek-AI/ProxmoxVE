#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/postalserver/postal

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

# Postal is published by upstream only as the
# ghcr.io/postalserver/postal container image, deployed through the
# postalserver/install helper: a docker-compose stack (web, smtp and
# worker services, plus a tools-profile runner) on network_mode: host,
# a separate MariaDB container published on 127.0.0.1:3306, and a
# separate Caddy container on --network host terminating TLS in front
# of the web service on 127.0.0.1:5000 (re-verified 2026-12-15 against
# templates/docker-compose.v3.yml, examples/postal.v3.yml,
# examples/Caddyfile and prerequisites/install-ubuntu.v3.sh in
# postalserver/install). This installer deploys that same full stack
# with Docker Compose inside the LXC — network_mode: host then means
# the LXC's own network namespace, not the Proxmox host's — with every
# image pinned by version and digest, persistent bind mounts under
# /opt/postal, and per-install generated secrets. There is no trimmed
# variant: without MariaDB and Caddy the upstream stack does not run.
POSTAL_DIR="/opt/postal"
POSTAL_CONFIG_DIR="${POSTAL_DIR}/config"
# Pinned to the Postal 3.5.0 release (the newest upstream release at
# the time of writing; the GHCR stable tag carries the same digest).
# Re-verify the digest against
# https://ghcr.io/v2/postalserver/postal/manifests/3.5.0 before bumping.
POSTAL_PINNED_VERSION="3.5.0"
POSTAL_PINNED_DIGEST="sha256:b49888939e60708a2e0020538bde5dd0799578a93936ce372ae856e59bc4649b"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Postal hostname ---------------------------------------------------------
# POSTAL_HOSTNAME is both the web hostname (web_hostname, Caddy site)
# and the SMTP hostname (smtp_hostname, HELO/EHLO and the 220 banner).
# Upstream's bootstrap requires the operator to pass the hostname the
# web interface will be reached at; override at create time with
# var_postal_hostname=<fqdn-you-own> (its DNS A record must point at
# this container so Caddy can obtain a certificate). Without it the
# container's first IPv4 address is used: Caddy then serves a
# certificate from its internal authority and the derived DNS records
# in postal.yml are placeholders under postal.local to edit later.
POSTAL_HOSTNAME="${var_postal_hostname:-}"
if [[ -z "${POSTAL_HOSTNAME}" ]]; then
  POSTAL_HOSTNAME="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
fi
if [[ -z "${POSTAL_HOSTNAME}" ]]; then
  msg_error "Could not determine this container's IP address; set var_postal_hostname to a hostname or IP and re-create."
  exit 1
fi

is_valid_ipv4() {
  local octet
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a parts=()
  local old_ifs="${IFS}"
  IFS='.'
  read -ra parts <<<"$1"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

POSTAL_HOSTNAME_IS_IP=0
if is_valid_ipv4 "${POSTAL_HOSTNAME}"; then
  POSTAL_HOSTNAME_IS_IP=1
elif [[ ! "${POSTAL_HOSTNAME}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]; then
  msg_error "Invalid var_postal_hostname: ${POSTAL_HOSTNAME} (expected a bare DNS hostname or IPv4 address, no scheme, port or path)"
  exit 1
fi

# Base under which the derived DNS records (mx./spf./rp./routes./track.)
# are generated, following upstream's example layout
# (mx.postal.yourdomain.com for web host postal.yourdomain.com).
if [[ "${POSTAL_HOSTNAME_IS_IP}" -eq 1 ]]; then
  POSTAL_DNS_BASE="postal.local"
  msg_warn "var_postal_hostname is unset and the container IP ${POSTAL_HOSTNAME} is used: edit the hostnames and DNS section of ${POSTAL_CONFIG_DIR}/postal.yml (and the Caddyfile site) before production use, then restart postal."
else
  POSTAL_DNS_BASE="${POSTAL_HOSTNAME}"
fi

# --- Postal version pin ------------------------------------------------------
# Empty var_postal_version installs the pinned release above. Any other
# version is structure-checked here and its GHCR digest is resolved
# live at install time; it cannot be pre-verified against a recorded
# digest the way the pin is, and says so.
POSTAL_VERSION="${var_postal_version:-${POSTAL_PINNED_VERSION}}"
if [[ ! "${POSTAL_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_postal_version: ${POSTAL_VERSION} (expected a Postal release version such as ${POSTAL_PINNED_VERSION})"
  exit 1
fi

resolve_postal_digest() {
  local version="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://ghcr.io/token?service=ghcr.io&scope=repository:postalserver/postal:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/postalserver/postal/manifests/${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${POSTAL_VERSION}" == "${POSTAL_PINNED_VERSION}" ]]; then
  POSTAL_DIGEST="${POSTAL_PINNED_DIGEST}"
else
  msg_warn "var_postal_version overrides the pinned Postal ${POSTAL_PINNED_VERSION}; resolving the ${POSTAL_VERSION} digest live from GHCR (no recorded digest exists for it)"
  POSTAL_DIGEST="$(resolve_postal_digest "${POSTAL_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for Postal ${POSTAL_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Postal ${POSTAL_VERSION}"

# The Postal image runs its processes as uid 999 (user "postal" in the
# image, created by upstream's Dockerfile). Mirror that user here so
# the bind-mounted config can stay owner-only instead of world-readable
# the way upstream's bootstrap chmod 0644 signing.key allows. If uid
# 999 is already taken in this container, fall back to the upstream
# permissions rather than failing the install.
install -d -m 0755 "${POSTAL_DIR}" "${POSTAL_CONFIG_DIR}" \
  "${POSTAL_DIR}/caddy-data" "${POSTAL_DIR}/mariadb-data"
if ! id postal >/dev/null 2>&1; then
  useradd --system --uid 999 --home-dir "${POSTAL_DIR}" --shell /bin/bash postal 2>/dev/null ||
    useradd --system --home-dir "${POSTAL_DIR}" --shell /bin/bash postal
fi
POSTAL_CONFIG_MODE="0640"
POSTAL_KEY_MODE="0600"
# caddy-data may be written by the Caddy image's caddy user (uid 1000)
# instead of root; ownership by uid 1000 is fine for a root-run Caddy.
chown 1000:1000 "${POSTAL_DIR}/caddy-data" 2>/dev/null || true
if [[ "$(id -u postal)" == "999" ]]; then
  chown postal:postal "${POSTAL_CONFIG_DIR}" 2>/dev/null || true
else
  msg_warn "Uid 999 is taken by another account; Postal config files fall back to upstream's world-readable modes (0644) so the container's postal user can read them - restrict access to this container accordingly"
  POSTAL_CONFIG_MODE="0644"
  POSTAL_KEY_MODE="0644"
fi

# Per-install secrets, mirroring postal bootstrap: a random MariaDB
# root password, the Rails secret_key (openssl rand -hex 128), and a
# fresh RSA signing key. Upstream's bootstrap generates the signing
# key at 1024 bits; 2048 is used here (any RSA size the Signer accepts
# works, and 1024-bit keys are below current baseline expectations).
mariadb_root_password="$(openssl rand -hex 32)"
rails_secret_key="$(openssl rand -hex 128)"

# Version pin and the MariaDB password, consumed by Compose
# interpolation and bumped by the update path (postal-update). The
# MariaDB password is a secret, so this file is mode 0600 root:root.
{
  printf 'POSTAL_VERSION=%s\n' "${POSTAL_VERSION}"
  printf 'POSTAL_DIGEST=%s\n' "${POSTAL_DIGEST}"
  printf 'MARIADB_ROOT_PASSWORD=%s\n' "${mariadb_root_password}"
} >"${POSTAL_DIR}/.env"
chmod 0600 "${POSTAL_DIR}/.env"

cat >"${POSTAL_CONFIG_DIR}/postal.yml" <<EOF
version: 2

postal:
  web_hostname: ${POSTAL_HOSTNAME}
  web_protocol: https
  smtp_hostname: ${POSTAL_HOSTNAME}
  signing_key_path: /config/signing.key

main_db:
  host: 127.0.0.1
  username: root
  password: ${mariadb_root_password}
  database: postal

message_db:
  host: 127.0.0.1
  username: root
  password: ${mariadb_root_password}
  database_name_prefix: postal

smtp_server:
  default_bind_address: "::"

dns:
  mx_records:
    - mx.${POSTAL_DNS_BASE}
  spf_include: spf.${POSTAL_DNS_BASE}
  return_path_domain: rp.${POSTAL_DNS_BASE}
  route_domain: routes.${POSTAL_DNS_BASE}
  track_domain: track.${POSTAL_DNS_BASE}

smtp:
  host: 127.0.0.1
  port: 25
  from_name: Postal
  from_address: postal@${POSTAL_DNS_BASE}

rails:
  secret_key: ${rails_secret_key}
EOF
openssl genrsa -out "${POSTAL_CONFIG_DIR}/signing.key" 2048 >/dev/null 2>&1 || {
  msg_error "Failed to generate the Postal signing key"
  exit 1
}
cat >"${POSTAL_CONFIG_DIR}/Caddyfile" <<EOF
${POSTAL_HOSTNAME} {
  reverse_proxy 127.0.0.1:5000
}
EOF
chmod "${POSTAL_CONFIG_MODE}" "${POSTAL_CONFIG_DIR}/postal.yml"
chmod "${POSTAL_KEY_MODE}" "${POSTAL_CONFIG_DIR}/signing.key"
chmod 0644 "${POSTAL_CONFIG_DIR}/Caddyfile"
if [[ "$(id -u postal)" == "999" ]]; then
  chown postal:postal "${POSTAL_CONFIG_DIR}/postal.yml" \
    "${POSTAL_CONFIG_DIR}/signing.key" "${POSTAL_CONFIG_DIR}/Caddyfile"
fi

# The full upstream v3 stack in one Compose file (see the header
# comment): Postal's web/smtp/worker/runner services verbatim from
# templates/docker-compose.v3.yml with the version replaced by the
# .env pin, MariaDB and Caddy promoted from upstream's separate
# `docker run` commands into pinned services with persistent bind
# mounts (upstream's MariaDB command publishes 127.0.0.1:3306 with no
# volume; the data would live in an anonymous volume, so the data
# directory is bound explicitly here for backup and inspection).
# MariaDB is started with innodb_log_file_size=256M because upstream's
# prerequisites require at least 10x the largest message (the default
# maximum message size is 14 MB, so at least 140 MB).
cat >"${POSTAL_DIR}/docker-compose.yml" <<'EOF'
services:
  mariadb:
    image: mariadb:11.8.10@sha256:f9c8e1499321d4fef75cd16828bfa6e64a108710ab50c27a27e27812f22afc24
    container_name: postal-mariadb
    restart: unless-stopped
    command: ["--innodb-log-file-size=256M"]
    environment:
      MARIADB_DATABASE: postal
      MARIADB_ROOT_PASSWORD: ${MARIADB_ROOT_PASSWORD}
    ports:
      - "127.0.0.1:3306:3306"
    volumes:
      - /opt/postal/mariadb-data:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 5s
      timeout: 5s
      retries: 20
      start_period: 30s

  web:
    image: ghcr.io/postalserver/postal:${POSTAL_VERSION}@${POSTAL_DIGEST}
    container_name: postal-web
    command: postal web-server
    network_mode: host
    depends_on:
      mariadb:
        condition: service_healthy
    volumes:
      - /opt/postal/config:/config
    restart: unless-stopped

  smtp:
    image: ghcr.io/postalserver/postal:${POSTAL_VERSION}@${POSTAL_DIGEST}
    container_name: postal-smtp
    command: postal smtp-server
    network_mode: host
    cap_add:
      - NET_BIND_SERVICE
    depends_on:
      mariadb:
        condition: service_healthy
    volumes:
      - /opt/postal/config:/config
    restart: unless-stopped

  worker:
    image: ghcr.io/postalserver/postal:${POSTAL_VERSION}@${POSTAL_DIGEST}
    container_name: postal-worker
    command: postal worker
    network_mode: host
    depends_on:
      mariadb:
        condition: service_healthy
    volumes:
      - /opt/postal/config:/config
    restart: unless-stopped

  runner:
    profiles: ["tools"]
    image: ghcr.io/postalserver/postal:${POSTAL_VERSION}@${POSTAL_DIGEST}
    container_name: postal-runner
    command: postal
    network_mode: host
    volumes:
      - /opt/postal/config:/config

  caddy:
    image: caddy:2.11.9@sha256:ba5419d52b77fc3e52d78418342ed27f009d9d36dbae790d12a5dfbbde1b4ab7
    container_name: postal-caddy
    network_mode: host
    cap_add:
      - NET_BIND_SERVICE
    volumes:
      - /opt/postal/config/Caddyfile:/etc/caddy/Caddyfile:ro
      - /opt/postal/caddy-data:/data
    restart: unless-stopped
EOF
chmod 0644 "${POSTAL_DIR}/docker-compose.yml"
msg_ok "Installed Postal ${POSTAL_VERSION} configuration"

msg_info "Creating Postal Updater"
# postal-update is the one path install and /usr/bin/update share: it
# resolves the target Postal release and its GHCR digest, moves only
# the POSTAL_VERSION/POSTAL_DIGEST pin in /opt/postal/.env, pulls,
# runs the database upgrade through the runner service (upstream's
# `postal upgrade`), and restarts the stack, verifying that the web
# service answers afterwards. /opt/postal/config (postal.yml,
# signing.key, Caddyfile) is never rewritten.
cat <<'EOF' >/usr/local/bin/postal-update
#!/usr/bin/env bash
# Usage: postal-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
compose_file="/opt/postal/docker-compose.yml"
env_file="/opt/postal/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Postal Compose installation found under /opt/postal" >&2
  exit 1
}
current="$(sed -n 's/^POSTAL_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Postal version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p postal --project-directory /opt/postal -f "${compose_file}" "$@"
}

wait_for_web() {
  local _attempt
  for _attempt in {1..60}; do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:5000/ 2>/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

wait_for_mariadb() {
  local _attempt
  for _attempt in {1..60}; do
    if compose exec -T mariadb healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/postalserver/postal/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Postal release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet postal 2>/dev/null; then
    if ! wait_for_web; then
      echo "Postal ${version} is installed but the web service is not answering; restarting once"
      systemctl restart postal || {
        echo "ERROR: restarting the postal service failed; see journalctl -u postal" >&2
        exit 1
      }
      wait_for_web || {
        echo "ERROR: Postal ${version} did not become ready after restart; see journalctl -u postal" >&2
        exit 1
      }
    fi
    echo "Postal ${version} is already installed and ready"
  else
    echo "Postal ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Upstream database upgrades are one-way: never move to an older tag
# than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Postal ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new image digest before touching the running stack;
# anything unparseable fails closed and leaves the installed version
# running.
token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 60 \
  'https://ghcr.io/token?service=ghcr.io&scope=repository:postalserver/postal:pull' |
  jq -r '.token // empty')" || {
    echo "ERROR: could not obtain a GHCR pull token; leaving ${current} unchanged" >&2
    exit 1
  }
digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 60 \
  -H "Authorization: Bearer ${token}" \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://ghcr.io/v2/postalserver/postal/manifests/${version}" |
  grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || {
    echo "ERROR: could not read the GHCR manifest for Postal ${version}; leaving ${current} unchanged" >&2
    exit 1
  }
[[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: unexpected GHCR digest for Postal ${version}; leaving ${current} unchanged" >&2
  exit 1
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Postal ${current} pin in ${env_file}" >&2
}

echo "Updating Postal ${current} -> ${version}"
sed -i -E "s|^POSTAL_VERSION=.*|POSTAL_VERSION=${version}|; s|^POSTAL_DIGEST=.*|POSTAL_DIGEST=${digest}|" \
  "${env_file}"
grep -qxF "POSTAL_VERSION=${version}" "${env_file}" &&
  grep -qxF "POSTAL_DIGEST=${digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

if ! compose pull; then
  restore_pin
  echo "ERROR: pulling Postal ${version} failed" >&2
  exit 1
fi

# From here the database upgrade runs, and a migrated database cannot
# be read by the older release: if it or the restart fails, leave the
# new pin live and point at the pre-update backup instead of silently
# downgrading the tag.
if ! compose up -d mariadb; then
  restore_pin
  echo "ERROR: starting the MariaDB service for the upgrade failed" >&2
  exit 1
fi
wait_for_mariadb || {
  restore_pin
  echo "ERROR: MariaDB did not become ready for the upgrade" >&2
  exit 1
}
if ! compose --profile tools run --rm runner postal upgrade; then
  echo "ERROR: the Postal ${version} database upgrade failed; the new pin is left in ${env_file} because a partially migrated database cannot be assumed readable by ${current} - restore /opt/postal/mariadb-data (and /opt/postal/config) from your pre-update backup before downgrading the pin manually" >&2
  exit 1
fi

if systemctl is-active --quiet postal 2>/dev/null; then
  systemctl restart postal || {
    echo "ERROR: restarting the postal service on ${version} failed; see journalctl -u postal" >&2
    exit 1
  }
else
  compose up -d || {
    echo "ERROR: starting Postal ${version} failed; see journalctl -u postal" >&2
    exit 1
  }
fi
wait_for_web || {
  echo "ERROR: Postal ${version} did not become ready on port 5000; see journalctl -u postal and docker compose -f ${compose_file} logs" >&2
  exit 1
}
echo "Updated Postal to ${version}"
EOF
chmod +x /usr/local/bin/postal-update
msg_ok "Created Postal Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/postal.service <<'EOF'
[Unit]
Description=Postal mail server (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/postal
ExecStart=/usr/bin/docker compose -p postal up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p postal down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Postal Docker Images"
cd "${POSTAL_DIR}" || exit 1
$STD docker compose -p postal pull
msg_ok "Pulled Postal Docker Images"

# Initialize the database schema before the long-running services
# start, mirroring upstream's `postal initialize` (pull, then run the
# runner's `postal initialize`). The runner talks to MariaDB on
# 127.0.0.1:3306, so MariaDB must be accepting connections first.
msg_info "Starting MariaDB"
$STD docker compose -p postal up -d mariadb
msg_ok "Started MariaDB"

msg_info "Waiting for MariaDB"
db_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if docker compose -p postal exec -T mariadb healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1; then
    db_ready=1
    break
  fi
  sleep 5
done
if [[ "${db_ready}" != "1" ]]; then
  msg_error "MariaDB did not become ready (check: docker compose -p postal logs mariadb)"
  exit 1
fi
msg_ok "MariaDB is ready"

msg_info "Initializing Postal Database"
$STD docker compose -p postal --profile tools run --rm runner postal initialize
msg_ok "Initialized Postal Database"

msg_info "Starting Postal Service"
$STD systemctl enable --now postal
msg_ok "Started Postal Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the web
# service answers on 127.0.0.1:5000 and both loopback health servers
# (worker 9090, smtp 9091) report OK before claiming success.
msg_info "Waiting for Postal services"
services_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:5000/ 2>/dev/null &&
    curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9090/health >/dev/null 2>&1 &&
    curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9091/health >/dev/null 2>&1; then
    services_ready=1
    break
  fi
  sleep 5
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "Postal services did not become ready (check: journalctl -u postal -n 50; docker compose -p postal logs)"
  exit 1
fi
msg_ok "Postal services are ready"

msg_info "Next step: create the first Postal administrator (interactive, inside this container): docker compose -p postal --project-directory /opt/postal --profile tools run --rm runner postal make-user"

motd_ssh
customize
cleanup_lxc
