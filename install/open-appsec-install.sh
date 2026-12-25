#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openappsec/openappsec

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

# open-appsec integrated with NGINX Proxy Manager is published by upstream
# only as container images, deployed through the upstream compose file at
# deployment/docker-compose/nginx-proxy-manager-centrally-managed in
# openappsec/openappsec (re-verified 2026-12-15): the open-appsec agent
# (ghcr.io/openappsec/agent) and a custom NGINX Proxy Manager image with
# the open-appsec NGINX attachment baked in
# (ghcr.io/openappsec/nginx-proxy-manager-centrally-managed-attachment),
# both with ipc: host so the agent and the NGINX worker share memory, plus
# — under the standalone profile — the three SmartSync services
# (smartsync, smartsync-shared-files, smartsync-tuning) and a PostgreSQL
# database for the tuning service. This installer deploys that same stack
# with Docker Compose inside the LXC with every openappsec image pinned by
# release version and digest, persistent bind mounts under
# /opt/open-appsec, and per-install generated secrets. ipc: host then means
# this container's own IPC namespace, not the Proxmox host's.
APPSEC_DIR="/opt/open-appsec"
# Pinned to the open-appsec 1.1.38 release (the newest upstream release at
# the time of writing; the GHCR latest tag carries the same digests).
# Re-verify each digest against the matching GHCR manifest before bumping,
# for example https://ghcr.io/v2/openappsec/agent/manifests/1.1.38.
OPENAPPSEC_PINNED_VERSION="1.1.38"
OPENAPPSEC_AGENT_DIGEST="sha256:e8f2ef2b33a6d96ad22a3289bceb44e5364d25691e82a8d881f682c3f015433a"
OPENAPPSEC_ATTACHMENT_DIGEST="sha256:9f667a43263511521e8b801670e529236b72c7f0973dac544190b31a5ee507da"
OPENAPPSEC_SMARTSYNC_DIGEST="sha256:0ba558677417346d539b3a447552b803c232bfaae9a7f968c999376ede9afb2c"
OPENAPPSEC_SHARED_DIGEST="sha256:f892be8a9168369f8ebc3e15f9e7cc1db30b24fb6e6991a7b34f0af2a1de034a"
OPENAPPSEC_TUNING_DIGEST="sha256:d67c2fc73e6847af3b03888c67ba7f726bf52633a802be0cbdd77a4f6bcfc2cf"
msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- open-appsec version pin -------------------------------------------------
# Empty var_openappsec_version installs the pinned release above. Any other
# version is structure-checked here and the GHCR digests of all five
# openappsec images are resolved live at install time; they cannot be
# pre-verified against a recorded digest the way the pin is, and the
# installer says so.
OPENAPPSEC_VERSION="${var_openappsec_version:-${OPENAPPSEC_PINNED_VERSION}}"
if [[ ! "${OPENAPPSEC_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_openappsec_version: ${OPENAPPSEC_VERSION} (expected an open-appsec release version such as ${OPENAPPSEC_PINNED_VERSION})"
  exit 1
fi

resolve_openappsec_digest() {
  local repository="$1" version="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repository}/manifests/${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

OPENAPPSEC_AGENT_DIGEST_RESOLVED="${OPENAPPSEC_AGENT_DIGEST}"
OPENAPPSEC_ATTACHMENT_DIGEST_RESOLVED="${OPENAPPSEC_ATTACHMENT_DIGEST}"
OPENAPPSEC_SMARTSYNC_DIGEST_RESOLVED="${OPENAPPSEC_SMARTSYNC_DIGEST}"
OPENAPPSEC_SHARED_DIGEST_RESOLVED="${OPENAPPSEC_SHARED_DIGEST}"
OPENAPPSEC_TUNING_DIGEST_RESOLVED="${OPENAPPSEC_TUNING_DIGEST}"
if [[ "${OPENAPPSEC_VERSION}" != "${OPENAPPSEC_PINNED_VERSION}" ]]; then
  msg_warn "var_openappsec_version overrides the pinned open-appsec ${OPENAPPSEC_PINNED_VERSION}; resolving the ${OPENAPPSEC_VERSION} GHCR digests live (no recorded digests exist for it)"
  OPENAPPSEC_AGENT_DIGEST_RESOLVED="$(resolve_openappsec_digest openappsec/agent "${OPENAPPSEC_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for openappsec/agent ${OPENAPPSEC_VERSION}; refusing to install unpinned"
    exit 1
  }
  OPENAPPSEC_ATTACHMENT_DIGEST_RESOLVED="$(resolve_openappsec_digest openappsec/nginx-proxy-manager-centrally-managed-attachment "${OPENAPPSEC_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for the NGINX Proxy Manager attachment ${OPENAPPSEC_VERSION}; refusing to install unpinned"
    exit 1
  }
  OPENAPPSEC_SMARTSYNC_DIGEST_RESOLVED="$(resolve_openappsec_digest openappsec/smartsync "${OPENAPPSEC_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for openappsec/smartsync ${OPENAPPSEC_VERSION}; refusing to install unpinned"
    exit 1
  }
  OPENAPPSEC_SHARED_DIGEST_RESOLVED="$(resolve_openappsec_digest openappsec/smartsync-shared-files "${OPENAPPSEC_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for openappsec/smartsync-shared-files ${OPENAPPSEC_VERSION}; refusing to install unpinned"
    exit 1
  }
  OPENAPPSEC_TUNING_DIGEST_RESOLVED="$(resolve_openappsec_digest openappsec/smartsync-tuning "${OPENAPPSEC_VERSION}")" || {
    msg_error "Could not resolve the GHCR digest for openappsec/smartsync-tuning ${OPENAPPSEC_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# --- Central (SaaS) management vs standalone ---------------------------------
# Upstream's centrally-managed compose file talks to the central open-appsec
# WebUI when APPSEC_AGENT_TOKEN names a profile created there; its .env
# states that without a token the standalone profile must be enabled so
# learning is shared locally and tuning works from the local CLI. Mirror
# that here: a token (with the account email upstream also passes to the
# agent) selects central management and leaves COMPOSE_PROFILES empty,
# while no token enables the standalone profile and the full local stack.
# Both values are validated to a charset that cannot break out of the .env
# file they are written into.
OPENAPPSEC_AGENT_TOKEN="${var_openappsec_agent_token:-}"
OPENAPPSEC_USER_EMAIL="${var_openappsec_user_email:-}"
if [[ -n "${OPENAPPSEC_AGENT_TOKEN}" ]]; then
  if [[ ! "${OPENAPPSEC_AGENT_TOKEN}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{2,127}$ ]]; then
    msg_error "Invalid var_openappsec_agent_token (expected the profile token issued by the central open-appsec WebUI, letters/digits plus dot, underscore or dash)"
    exit 1
  fi
  if [[ -z "${OPENAPPSEC_USER_EMAIL}" ]]; then
    msg_error "var_openappsec_user_email is required together with var_openappsec_agent_token (upstream passes both to the agent)"
    exit 1
  fi
fi
if [[ -n "${OPENAPPSEC_USER_EMAIL}" && ! "${OPENAPPSEC_USER_EMAIL}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
  msg_error "Invalid var_openappsec_user_email: ${OPENAPPSEC_USER_EMAIL} (expected a bare email address)"
  exit 1
fi
OPENAPPSEC_COMPOSE_PROFILES="standalone"
if [[ -n "${OPENAPPSEC_AGENT_TOKEN}" ]]; then
  OPENAPPSEC_COMPOSE_PROFILES=""
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing open-appsec ${OPENAPPSEC_VERSION} with NGINX Proxy Manager"

# Bind-mounted state exactly as named in upstream's .env (APPSEC_CONFIG,
# APPSEC_DATA, APPSEC_LOGS, APPSEC_LOCALCONFIG, APPSEC_SMART_SYNC_STORAGE,
# APPSEC_POSTGRES_STORAGE, NPM_DATA, NPM_LETSENCRYPT), rooted under
# /opt/open-appsec so one directory is the whole backup unit. The injected
# LXC runs these containers as root/shared-storage-as-root exactly as
# upstream's compose does, so no ownership remapping is applied here.
install -d -m 0755 "${APPSEC_DIR}" \
  "${APPSEC_DIR}/appsec-config" \
  "${APPSEC_DIR}/appsec-data" \
  "${APPSEC_DIR}/appsec-logs" \
  "${APPSEC_DIR}/appsec-localconfig" \
  "${APPSEC_DIR}/appsec-smartsync-storage" \
  "${APPSEC_DIR}/appsec-postgres-data" \
  "${APPSEC_DIR}/data" \
  "${APPSEC_DIR}/letsencrypt"

# Per-install secret: the PostgreSQL password for the standalone tuning
# database, generated here and never committed anywhere. The version and
# digest pins live in the same file because Compose interpolates them and
# the update path moves only those pins; APPSEC_AGENT_TOKEN joins them
# only when the operator supplied one at create time.
openappsec_db_password="$(openssl rand -hex 32)"
cat >"${APPSEC_DIR}/.env" <<EOF
APPSEC_VERSION=${OPENAPPSEC_VERSION}
APPSEC_AGENT_DIGEST=${OPENAPPSEC_AGENT_DIGEST_RESOLVED}
APPSEC_ATTACHMENT_DIGEST=${OPENAPPSEC_ATTACHMENT_DIGEST_RESOLVED}
APPSEC_SMARTSYNC_DIGEST=${OPENAPPSEC_SMARTSYNC_DIGEST_RESOLVED}
APPSEC_SHARED_DIGEST=${OPENAPPSEC_SHARED_DIGEST_RESOLVED}
APPSEC_TUNING_DIGEST=${OPENAPPSEC_TUNING_DIGEST_RESOLVED}
APPSEC_AUTO_POLICY_LOAD=false
APPSEC_HTTPS_PROXY=
APPSEC_USER_EMAIL=${OPENAPPSEC_USER_EMAIL}
APPSEC_AGENT_TOKEN=${OPENAPPSEC_AGENT_TOKEN}
APPSEC_DB_PASSWORD=${openappsec_db_password}
APPSEC_DB_USER=postgres
APPSEC_DB_HOST=appsec-db
COMPOSE_PROFILES=${OPENAPPSEC_COMPOSE_PROFILES}
EOF
chmod 0600 "${APPSEC_DIR}/.env"

# Upstream's nginx-proxy-manager-centrally-managed compose file with the
# version replaced by the .env pin plus per-image digests, the host paths
# from upstream's .env rooted under /opt/open-appsec, and the optional
# juiceshop demo service dropped (upstream marks it usable only for
# testing in a lab; this installer never deploys a deliberately vulnerable
# backend). The obsolete top-level version key is dropped as current
# Compose warns on it. Service names, environment wiring, ipc: host,
# ports 80/443/81 and the standalone profile grouping are upstream's. The
# standalone database follows upstream's postgres:18, pinned below by the
# digest that tag resolved to when this installer was written and
# deliberately not moved by the updater — bump it in docker-compose.yml
# manually (the same treatment Postal gives its MariaDB and Caddy pins).
cat >"${APPSEC_DIR}/docker-compose.yml" <<'EOF'
services:
  appsec-agent:
    image: ghcr.io/openappsec/agent:${APPSEC_VERSION}@${APPSEC_AGENT_DIGEST}
    container_name: appsec-agent
    ipc: host
    restart: unless-stopped
    environment:
      - SHARED_STORAGE_HOST=appsec-shared-storage
      - LEARNING_HOST=appsec-smartsync
      - TUNING_HOST=appsec-tuning-svc
      - https_proxy=${APPSEC_HTTPS_PROXY}
      - user_email=${APPSEC_USER_EMAIL}
      - AGENT_TOKEN=${APPSEC_AGENT_TOKEN}
      - autoPolicyLoad=${APPSEC_AUTO_POLICY_LOAD}
      - nginxproxymanager=true
    volumes:
      - /opt/open-appsec/appsec-config:/etc/cp/conf
      - /opt/open-appsec/appsec-data:/etc/cp/data
      - /opt/open-appsec/appsec-logs:/var/log/nano_agent
      - /opt/open-appsec/appsec-localconfig:/ext/appsec
    command: /cp-nano-agent

  appsec-nginx-proxy-manager:
    container_name: appsec-nginx-proxy-manager
    image: ghcr.io/openappsec/nginx-proxy-manager-centrally-managed-attachment:${APPSEC_VERSION}@${APPSEC_ATTACHMENT_DIGEST}
    ipc: host
    restart: unless-stopped
    ports:
      - 80:80
      - 443:443
      - 81:81
    volumes:
      - /opt/open-appsec/data:/data
      - /opt/open-appsec/letsencrypt:/etc/letsencrypt

  appsec-smartsync:
    profiles:
      - standalone
    image: ghcr.io/openappsec/smartsync:${APPSEC_VERSION}@${APPSEC_SMARTSYNC_DIGEST}
    container_name: appsec-smartsync
    environment:
      - SHARED_STORAGE_HOST=appsec-shared-storage
    restart: unless-stopped
    depends_on:
      - appsec-shared-storage

  appsec-shared-storage:
    profiles:
      - standalone
    image: ghcr.io/openappsec/smartsync-shared-files:${APPSEC_VERSION}@${APPSEC_SHARED_DIGEST}
    container_name: appsec-shared-storage
    ipc: host
    restart: unless-stopped
    user: root
    volumes:
      - /opt/open-appsec/appsec-smartsync-storage:/db:z

  appsec-tuning-svc:
    profiles:
      - standalone
    image: ghcr.io/openappsec/smartsync-tuning:${APPSEC_VERSION}@${APPSEC_TUNING_DIGEST}
    container_name: appsec-tuning-svc
    environment:
      - SHARED_STORAGE_HOST=appsec-shared-storage
      - QUERY_DB_PASSWORD=${APPSEC_DB_PASSWORD}
      - QUERY_DB_HOST=${APPSEC_DB_HOST}
      - QUERY_DB_USER=${APPSEC_DB_USER}
    restart: unless-stopped
    volumes:
      - /opt/open-appsec/appsec-config:/etc/cp/conf
    depends_on:
      - appsec-shared-storage
      - appsec-db

  appsec-db:
    profiles:
      - standalone
    image: postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328
    container_name: appsec-db
    restart: unless-stopped
    environment:
      - POSTGRES_PASSWORD=${APPSEC_DB_PASSWORD}
      - POSTGRES_USER=${APPSEC_DB_USER}
    volumes:
      - /opt/open-appsec/appsec-postgres-data:/var/lib/postgresql
EOF
chmod 0644 "${APPSEC_DIR}/docker-compose.yml"
msg_ok "Installed open-appsec ${OPENAPPSEC_VERSION} configuration"

msg_info "Creating open-appsec Updater"
# openappsec-update is the one path install and /usr/bin/update share: it
# resolves the target release and all five GHCR digests before touching
# anything, moves only the version/digest pins in /opt/open-appsec/.env,
# pulls every image while the running stack is still up, and only then
# restarts the stack and probes the NGINX Proxy Manager admin port. A
# failed pull, restart or probe restores the previous pin (the previous
# images are still in the local Docker image store) and restarts on it,
# so an update never leaves a half-moved pin behind. The PostgreSQL pin
# is static on purpose; bump it in docker-compose.yml manually. Generated
# secrets and data under /opt/open-appsec are never rewritten.
cat <<'EOF' >/usr/local/bin/openappsec-update
#!/usr/bin/env bash
# Usage: openappsec-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
compose_file="/opt/open-appsec/docker-compose.yml"
env_file="/opt/open-appsec/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no open-appsec Compose installation found under /opt/open-appsec" >&2
  exit 1
}
current="$(sed -n 's/^APPSEC_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed open-appsec version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p open-appsec --project-directory /opt/open-appsec -f "${compose_file}" "$@"
}

wait_for_admin() {
  local _attempt
  for _attempt in {1..60}; do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:81/ 2>/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

resolve_digest() {
  local repository="$1" target_version="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repository}/manifests/${target_version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/openappsec/openappsec/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve an open-appsec release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final check
  # (that path restores the previous pin, so this is the healthy no-op).
  # A deliberately stopped service must stay stopped, so only an
  # active-but-unhealthy stack is recreated once here.
  if systemctl is-active --quiet open-appsec 2>/dev/null; then
    if ! wait_for_admin; then
      echo "open-appsec ${version} is installed but the NGINX Proxy Manager admin port is not answering; recreating the stack once"
      compose up -d || {
        echo "ERROR: recreating the open-appsec stack failed; see journalctl -u open-appsec" >&2
        exit 1
      }
      wait_for_admin || {
        echo "ERROR: open-appsec ${version} did not become ready after recreation; see journalctl -u open-appsec" >&2
        exit 1
      }
    fi
    echo "open-appsec ${version} is already installed and ready"
  else
    echo "open-appsec ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved open-appsec ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new image digest before touching the running stack;
# anything unparseable fails closed and leaves the installed version
# running.
agent_digest="$(resolve_digest openappsec/agent "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for openappsec/agent ${version}; leaving ${current} unchanged" >&2
  exit 1
}
attachment_digest="$(resolve_digest openappsec/nginx-proxy-manager-centrally-managed-attachment "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for the NGINX Proxy Manager attachment ${version}; leaving ${current} unchanged" >&2
  exit 1
}
smartsync_digest="$(resolve_digest openappsec/smartsync "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for openappsec/smartsync ${version}; leaving ${current} unchanged" >&2
  exit 1
}
shared_digest="$(resolve_digest openappsec/smartsync-shared-files "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for openappsec/smartsync-shared-files ${version}; leaving ${current} unchanged" >&2
  exit 1
}
tuning_digest="$(resolve_digest openappsec/smartsync-tuning "${version}")" || {
  echo "ERROR: could not resolve the GHCR digest for openappsec/smartsync-tuning ${version}; leaving ${current} unchanged" >&2
  exit 1
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the open-appsec ${current} pin in ${env_file}" >&2
}

restart_stack() {
  if systemctl is-active --quiet open-appsec 2>/dev/null; then
    systemctl restart open-appsec
  else
    compose up -d
  fi
}

rollback() {
  restore_pin
  echo "Rolling back to open-appsec ${current} (previous images are still in the local Docker image store)" >&2
  if ! restart_stack; then
    echo "ERROR: the rollback restart also failed; the previous pin is restored in ${env_file} — fix the stack with journalctl -u open-appsec and docker compose -f ${compose_file} logs, then restart open-appsec manually" >&2
  fi
}

echo "Updating open-appsec from ${current} to ${version}"
sed -i -E "s|^APPSEC_VERSION=.*|APPSEC_VERSION=${version}|; s|^APPSEC_AGENT_DIGEST=.*|APPSEC_AGENT_DIGEST=${agent_digest}|; s|^APPSEC_ATTACHMENT_DIGEST=.*|APPSEC_ATTACHMENT_DIGEST=${attachment_digest}|; s|^APPSEC_SMARTSYNC_DIGEST=.*|APPSEC_SMARTSYNC_DIGEST=${smartsync_digest}|; s|^APPSEC_SHARED_DIGEST=.*|APPSEC_SHARED_DIGEST=${shared_digest}|; s|^APPSEC_TUNING_DIGEST=.*|APPSEC_TUNING_DIGEST=${tuning_digest}|" \
  "${env_file}"
grep -qxF "APPSEC_VERSION=${version}" "${env_file}" &&
  grep -qxF "APPSEC_AGENT_DIGEST=${agent_digest}" "${env_file}" &&
  grep -qxF "APPSEC_ATTACHMENT_DIGEST=${attachment_digest}" "${env_file}" &&
  grep -qxF "APPSEC_SMARTSYNC_DIGEST=${smartsync_digest}" "${env_file}" &&
  grep -qxF "APPSEC_SHARED_DIGEST=${shared_digest}" "${env_file}" &&
  grep -qxF "APPSEC_TUNING_DIGEST=${tuning_digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

# Pull every new image while the previous stack is still running; a failed
# pull never stops service and simply restores the previous pin.
if ! compose pull; then
  restore_pin
  echo "ERROR: pulling open-appsec ${version} failed; the previous stack was left running unchanged" >&2
  exit 1
fi

if ! restart_stack; then
  rollback
  echo "ERROR: restarting the open-appsec stack on ${version} failed; rolled back to ${current}" >&2
  exit 1
fi
wait_for_admin || {
  rollback
  echo "ERROR: open-appsec ${version} did not become ready on port 81; rolled back to ${current} — see journalctl -u open-appsec and docker compose -f ${compose_file} logs" >&2
  exit 1
}
echo "Updated open-appsec to ${version}"
EOF
chmod +x /usr/local/bin/openappsec-update
msg_ok "Created open-appsec Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/open-appsec.service <<'EOF'
[Unit]
Description=open-appsec with NGINX Proxy Manager (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/open-appsec
ExecStart=/usr/bin/docker compose -p open-appsec up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p open-appsec down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling open-appsec Docker Images"
cd "${APPSEC_DIR}" || exit 1
$STD docker compose -p open-appsec pull
msg_ok "Pulled open-appsec Docker Images"

msg_info "Starting open-appsec Service"
$STD systemctl enable --now open-appsec
msg_ok "Started open-appsec Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until the NGINX Proxy
# Manager admin interface answers on 127.0.0.1:81 before claiming success.
msg_info "Waiting for NGINX Proxy Manager admin interface"
services_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:81/ 2>/dev/null; then
    services_ready=1
    break
  fi
  sleep 5
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "NGINX Proxy Manager admin interface did not become ready on port 81 (check: journalctl -u open-appsec -n 50; docker compose -p open-appsec logs)"
  exit 1
fi
msg_ok "NGINX Proxy Manager admin interface is ready"

if [[ -n "${OPENAPPSEC_AGENT_TOKEN}" ]]; then
  msg_info "Next step: the agent is registered with the central open-appsec WebUI profile named by APPSEC_AGENT_TOKEN in ${APPSEC_DIR}/.env; create the first NGINX Proxy Manager administrator at port 81, then create proxy hosts."
else
  msg_info "Next step: create the first NGINX Proxy Manager administrator at port 81, then create proxy hosts. To manage this agent from the central open-appsec WebUI instead of locally, set APPSEC_AGENT_TOKEN and APPSEC_USER_EMAIL in ${APPSEC_DIR}/.env, set COMPOSE_PROFILES= (empty) there, and restart open-appsec."
fi

motd_ssh
customize
cleanup_lxc
