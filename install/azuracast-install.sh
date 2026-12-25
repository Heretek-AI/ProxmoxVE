#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/AzuraCast/AzuraCast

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

# AzuraCast is published by upstream only as the all-in-one
# ghcr.io/azuracast/azuracast container image (web UI, MariaDB, Redis,
# Icecast/Shoutcast and Liquidsoap stations run inside that one
# container), deployed through upstream's docker-compose.sample.yml: a
# web service publishing 80/443/2022 plus the enumerated per-station
# broadcast ports, ten named volumes, and an updater service
# (ghcr.io/azuracast/updater, a Watchtower with a /var/run/docker.sock
# mount and the watchtower scope label on web; its periodic polling is
# disabled in the image — it only updates when triggered through its
# HTTP API, which is how the AzuraCast UI drives it, verified against
# the pinned image's startup log) — re-verified 2026-12-15
# against docker-compose.sample.yml and azuracast.sample.env in
# AzuraCast/AzuraCast. This installer deploys that same shape with
# Docker Compose inside the LXC, with every image pinned by digest,
# the upstream AUTO_ASSIGN_PORT_MIN/MAX station range 8000-8499
# published as one range (upstream enumerates its auto-assigned ports
# instead; the documented range is the same), and per-install generated
# secrets. There is no trimmed variant: the single web image is the
# upstream deployment unit.
AZURACAST_DIR="/opt/azuracast"
# Pinned to the upstream rolling "latest" channel (upstream's compose
# default: ${AZURACAST_VERSION:-latest}). Re-verify both digests
# against https://ghcr.io/v2/azuracast/azuracast/manifests/latest and
# https://ghcr.io/v2/azuracast/updater/manifests/latest before bumping.
AZURACAST_PINNED_DIGEST="sha256:ba4a17100d0784788adafc7efb4ebf93b76e731fe97325f18348a05ddfd45900"
UPDATER_PINNED_DIGEST="sha256:91a7c9cb31bf34f9cf019a718d427df1c665f33595721bccafbe850e1ffedd05"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- AzuraCast version pin ---------------------------------------------------
# Empty var_azuracast_version installs the pinned latest digest above.
# Any other value (latest|stable|<x.y.z> release tag) is structure-
# checked here and its GHCR digest is resolved live at install time;
# it cannot be pre-verified against a recorded digest the way the pin
# is, and says so.
AZURACAST_VERSION="${var_azuracast_version:-latest}"
if [[ ! "${AZURACAST_VERSION}" =~ ^(latest|stable|[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  msg_error "Invalid var_azuracast_version: ${AZURACAST_VERSION} (expected latest, stable, or a release tag such as 0.24.1)"
  exit 1
fi

resolve_ghcr_digest() {
  local repository="$1" tag="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repository}/manifests/${tag}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ -z "${var_azuracast_version:-}" ]]; then
  AZURACAST_DIGEST="${AZURACAST_PINNED_DIGEST}"
  UPDATER_DIGEST="${UPDATER_PINNED_DIGEST}"
else
  msg_warn "var_azuracast_version overrides the pinned latest digest; resolving the ${AZURACAST_VERSION} digest live from GHCR (no recorded digest exists for it)"
  AZURACAST_DIGEST="$(resolve_ghcr_digest 'azuracast/azuracast' "${AZURACAST_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for AzuraCast ${AZURACAST_VERSION}; refusing to install unpinned"
    exit 1
  }
  UPDATER_DIGEST="$(resolve_ghcr_digest 'azuracast/updater' 'latest')" || {
    msg_error "Could not resolve the GHCR digest for the AzuraCast updater; refusing to install unpinned"
    exit 1
  }
fi

# Sleep-free bounded probe: curl the published HTTP port on loopback
# until any HTTP response comes back (the AzuraCast root redirects to
# the login/setup wizard, so any status code counts as "up"). First
# boot runs the in-image installer and database migrations, so the
# budget is generous; each probe keeps its own timeouts.
azuracast_wait_for_http() {
  local deadline http_port="$1" code=""
  deadline=$(($(date +%s) + 600))
  while (($(date +%s) < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${http_port}/" 2>/dev/null || true)"
    if [[ -n "${code}" && "${code}" != "000" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing AzuraCast ${AZURACAST_VERSION}"
install -d -m 0755 "${AZURACAST_DIR}"

# Per-install secret: the internal MariaDB password the all-in-one
# image creates its azuracast user with on first init. Upstream's
# azuracast.sample.env ships a known default; this installer never
# uses it. The password is baked into the db_data volume at first
# init, so it must never be rotated on an existing install.
mysql_password="$(openssl rand -hex 32)"

# Image channel/digest pins and the published app ports, consumed by
# Compose interpolation (and by the web container's nginx templating)
# and bumped by the update path (azuracast-update). No secret lives
# here, but the file is still mode 0600 alongside azuracast.env.
{
  printf 'AZURACAST_VERSION=%s\n' "${AZURACAST_VERSION}"
  printf 'AZURACAST_DIGEST=%s\n' "${AZURACAST_DIGEST}"
  printf 'UPDATER_DIGEST=%s\n' "${UPDATER_DIGEST}"
  printf 'AZURACAST_HTTP_PORT=80\n'
  printf 'AZURACAST_HTTPS_PORT=443\n'
  printf 'AZURACAST_SFTP_PORT=2022\n'
} >"${AZURACAST_DIR}/.env"
chmod 0600 "${AZURACAST_DIR}/.env"

# Application environment, mirroring upstream's azuracast.sample.env
# with the generated database password. MYSQL_RANDOM_ROOT_PASSWORD=yes
# is upstream's sample default: the entrypoint generates the MariaDB
# root password on first init and shows it in the web container logs.
{
  printf 'APPLICATION_ENV=production\n'
  printf 'MYSQL_PASSWORD=%s\n' "${mysql_password}"
  printf 'MYSQL_RANDOM_ROOT_PASSWORD=yes\n'
  printf 'AUTO_ASSIGN_PORT_MIN=8000\n'
  printf 'AUTO_ASSIGN_PORT_MAX=8499\n'
} >"${AZURACAST_DIR}/azuracast.env"
chmod 0600 "${AZURACAST_DIR}/azuracast.env"

# Upstream's docker-compose.sample.yml shape with the pins wired in:
# the all-in-one web service (digest-pinned, watchtower scope label,
# app ports 80/443/2022 same-port mappings exactly as upstream, the
# 8000-8499 station range published so auto-assigned station ports are
# reachable at this container's address, upstream's ten named volumes,
# ulimits and logging limits) plus the updater service (digest-pinned,
# docker.sock mount, reachable only on the Compose network — its
# Watchtower HTTP API port is not published). Compose interpolation
# reads AZURACAST_VERSION/AZURACAST_DIGEST/UPDATER_DIGEST and the port
# variables from /opt/azuracast/.env.
cat >"${AZURACAST_DIR}/docker-compose.yml" <<'EOF'
name: azuracast

services:
  web:
    container_name: azuracast
    image: "ghcr.io/azuracast/azuracast:${AZURACAST_VERSION}@${AZURACAST_DIGEST}"
    labels:
      - "com.centurylinklabs.watchtower.scope=azuracast"
    ports:
      - '${AZURACAST_HTTP_PORT:-80}:${AZURACAST_HTTP_PORT:-80}'
      - '${AZURACAST_HTTPS_PORT:-443}:${AZURACAST_HTTPS_PORT:-443}'
      - '${AZURACAST_SFTP_PORT:-2022}:${AZURACAST_SFTP_PORT:-2022}'
      - '8000-8499:8000-8499'
    # No env_file interpolation surprises: azuracast.env holds the
    # generated database secret; .env holds the pins and ports.
    env_file:
      - /opt/azuracast/azuracast.env
      - /opt/azuracast/.env
    volumes:
      - station_data:/var/azuracast/stations
      - backups:/var/azuracast/backups
      - db_data:/var/lib/mysql
      - www_uploads:/var/azuracast/storage/uploads
      - shoutcast2_install:/var/azuracast/storage/shoutcast2
      - stereo_tool_install:/var/azuracast/storage/stereo_tool
      - rsas_install:/var/azuracast/storage/rsas
      - geolite_install:/var/azuracast/storage/geoip
      - sftpgo_data:/var/azuracast/storage/sftpgo
      - acme:/var/azuracast/storage/acme
    restart: unless-stopped
    ulimits:
      nofile:
        soft: 65536
        hard: 65536
    logging:
      options:
        max-size: "1m"
        max-file: "5"

  updater:
    container_name: azuracast_updater
    image: "ghcr.io/azuracast/updater:latest@${UPDATER_DIGEST}"
    restart: unless-stopped
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
    logging:
      options:
        max-size: "1m"
        max-file: "5"

volumes:
  db_data: { }
  acme: { }
  shoutcast2_install: { }
  stereo_tool_install: { }
  rsas_install: { }
  geolite_install: { }
  sftpgo_data: { }
  station_data: { }
  www_uploads: { }
  backups: { }
EOF
chmod 0644 "${AZURACAST_DIR}/docker-compose.yml"
msg_ok "Installed AzuraCast ${AZURACAST_VERSION} configuration"

msg_info "Creating AzuraCast Updater"
# azuracast-update is the one path install and /usr/bin/update share:
# it resolves the target AzuraCast and updater digests, moves only the
# pins in /opt/azuracast/.env, pulls the new images BEFORE recreating
# anything (a failed pull restores the old pin and leaves the running
# stack untouched), recreates the stack, and verifies the web
# interface answers. The generated azuracast.env and every Docker
# volume are never rewritten. Once the new web container has started,
# its entrypoint database migrations are one-way: from that point a
# failure leaves the new pin live with recovery instructions instead
# of silently downgrading the tag.
cat <<'EOF' >/usr/local/bin/azuracast-update
#!/usr/bin/env bash
# Usage: azuracast-update [latest | stable | <x.y.z>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
azuracast_dir="/opt/azuracast"
compose_file="${azuracast_dir}/docker-compose.yml"
env_file="${azuracast_dir}/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no AzuraCast Compose installation found under ${azuracast_dir}" >&2
  exit 1
}
current_version="$(sed -n 's/^AZURACAST_VERSION=//p' "${env_file}" | head -n 1)"
current_digest="$(sed -n 's/^AZURACAST_DIGEST=//p' "${env_file}" | head -n 1)"
current_updater_digest="$(sed -n 's/^UPDATER_DIGEST=//p' "${env_file}" | head -n 1)"
http_port="$(sed -n 's/^AZURACAST_HTTP_PORT=//p' "${env_file}" | head -n 1)"
http_port="${http_port:-80}"
[[ "${current_digest}" =~ ^sha256:[0-9a-f]{64}$ &&
  "${current_updater_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read the installed AzuraCast digests from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p azuracast --project-directory "${azuracast_dir}" -f "${compose_file}" "$@"
}

wait_for_web() {
  local deadline code=""
  deadline=$(($(date +%s) + 600))
  while (($(date +%s) < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${http_port}/" 2>/dev/null || true)"
    if [[ -n "${code}" && "${code}" != "000" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

resolve_ghcr_digest() {
  local repository="$1" tag="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repository}/manifests/${tag}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${requested}" == "latest" ]]; then
  version="latest"
fi
[[ "${version}" =~ ^(latest|stable|[0-9]+\.[0-9]+\.[0-9]+)$ ]] || {
  echo "ERROR: could not resolve an AzuraCast channel or release tag from '${requested}'; refusing to update" >&2
  exit 1
}

# Upstream database upgrades are one-way: never move to an older
# release tag than the one installed (e.g. after a manual pin).
if [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
  "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
  "$(printf '%s\n%s\n' "${current_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved AzuraCast ${version} is older than installed ${current_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve both new digests before touching the running stack;
# anything unparseable fails closed and leaves the installed pins
# running.
digest="$(resolve_ghcr_digest 'azuracast/azuracast' "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for AzuraCast ${version}; leaving the current pins unchanged" >&2
  exit 1
}
updater_digest="$(resolve_ghcr_digest 'azuracast/updater' 'latest')" || {
  echo "ERROR: could not resolve the GHCR digest for the AzuraCast updater; leaving the current pins unchanged" >&2
  exit 1
}

if [[ "${digest}" == "${current_digest}" && "${updater_digest}" == "${current_updater_digest}" ]]; then
  # The pins can already match after an update that failed its final
  # check (that path leaves the new pins live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here. The channel tag is re-stamped alongside
  # the digests below, never here, so a same-digest channel switch
  # (latest -> stable pointing at one build) still applies.
  if [[ "${version}" != "${current_version}" ]]; then
    sed -i -E "s|^AZURACAST_VERSION=.*|AZURACAST_VERSION=${version}|" "${env_file}"
  fi
  if systemctl is-active --quiet azuracast 2>/dev/null; then
    if ! wait_for_web; then
      echo "AzuraCast (${version}) is installed but the web interface is not answering; restarting once"
      systemctl restart azuracast || {
        echo "ERROR: restarting the azuracast service failed; see journalctl -u azuracast" >&2
        exit 1
      }
      wait_for_web || {
        echo "ERROR: AzuraCast (${version}) did not become ready after restart; see journalctl -u azuracast" >&2
        exit 1
      }
    fi
    echo "AzuraCast (${version}) is already installed and ready"
  else
    echo "AzuraCast (${version}) is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pins() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the previous AzuraCast pins in ${env_file}" >&2
}

echo "Updating AzuraCast (${current_version} -> ${version})"
sed -i -E "s|^AZURACAST_VERSION=.*|AZURACAST_VERSION=${version}|; s|^AZURACAST_DIGEST=.*|AZURACAST_DIGEST=${digest}|; s|^UPDATER_DIGEST=.*|UPDATER_DIGEST=${updater_digest}|" \
  "${env_file}"
grep -qxF "AZURACAST_VERSION=${version}" "${env_file}" &&
  grep -qxF "AZURACAST_DIGEST=${digest}" "${env_file}" &&
  grep -qxF "UPDATER_DIGEST=${updater_digest}" "${env_file}" || {
    restore_pins
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

# Pull before recreating anything: while the pull is the only step
# taken, the running stack is untouched and a failure restores the
# old pins exactly.
if ! compose pull; then
  restore_pins
  echo "ERROR: pulling AzuraCast ${version} failed; the previous release is still running" >&2
  exit 1
fi

# From here the new web container starts and its entrypoint runs
# database migrations, which are one-way: if recreation or readiness
# fails, leave the new pins live and point at the pre-update backup
# instead of silently downgrading the tag under a migrated database.
if systemctl is-active --quiet azuracast 2>/dev/null; then
  systemctl restart azuracast || {
    echo "ERROR: restarting the azuracast service on ${version} failed; see journalctl -u azuracast. If the new web container already started, its entrypoint migrations are one-way: restore the azuracast_db_data volume (and the rest of the stack) from your pre-update backup before downgrading the pins in ${env_file} manually" >&2
    exit 1
  }
else
  compose up -d --remove-orphans || {
    echo "ERROR: starting AzuraCast ${version} failed; see journalctl -u azuracast. If the new web container already started, its entrypoint migrations are one-way: restore the azuracast_db_data volume (and the rest of the stack) from your pre-update backup before downgrading the pins in ${env_file} manually" >&2
    exit 1
  }
fi
wait_for_web || {
  echo "ERROR: AzuraCast ${version} did not become ready on port ${http_port}; see journalctl -u azuracast and docker compose -f ${compose_file} logs. Its entrypoint migrations are one-way: restore the azuracast_db_data volume (and the rest of the stack) from your pre-update backup before downgrading the pins in ${env_file} manually" >&2
  exit 1
}
echo "Updated AzuraCast to ${version}"
EOF
chmod +x /usr/local/bin/azuracast-update
msg_ok "Created AzuraCast Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/azuracast.service <<'EOF'
[Unit]
Description=AzuraCast radio suite (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/azuracast
ExecStart=/usr/bin/docker compose -p azuracast up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p azuracast down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling AzuraCast Docker Images"
cd "${AZURACAST_DIR}" || exit 1
$STD docker compose -p azuracast pull
msg_ok "Pulled AzuraCast Docker Images"

msg_info "Starting AzuraCast Service"
$STD systemctl enable --now azuracast
msg_ok "Started AzuraCast Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until the
# web interface answers on the published HTTP port before claiming
# success; first boot runs the in-image installer and migrations.
msg_info "Waiting for AzuraCast web interface"
if ! azuracast_wait_for_http 80; then
  msg_error "AzuraCast did not become ready (check: journalctl -u azuracast -n 50; docker compose -p azuracast logs web)"
  exit 1
fi
msg_ok "AzuraCast web interface is ready"

msg_info "Next step: open this container's address on port 80 and complete the AzuraCast setup wizard to create the first administrator (no default credentials are shipped), then create a station; its broadcast port is auto-assigned from 8000-8499."

motd_ssh
customize
cleanup_lxc
