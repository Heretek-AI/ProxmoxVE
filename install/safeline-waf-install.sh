#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chaitin/SafeLine

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SafeLine WAF (chaitin/SafeLine) is deployed exactly as upstream documents
# it: the official seven-container Docker Compose stack. tengine (the WAF
# data plane) runs with network_mode: host and therefore owns ports 80/443
# of this container's network namespace; the management console is
# published on 9443. Upstream only publishes CE (-g) images for
# linux/amd64 and the detection engine requires SSSE3, so refuse other
# hosts up front instead of failing obscurely at pull or start time:
# ARM64 needs upstream Pro images, which this script does not deploy.
# Docker is installed inside the LXC — nested, no host socket
# passthrough. The ct script defaults to an unprivileged container for
# least privilege; when run privileged (var_unprivileged=0) tengine's
# host networking gets the full network namespace. Either way nested
# Docker is best-effort inside an LXC and tengine's host networking may
# not come up unprivileged — the management console on 9443 is published
# by compose and does not need host networking.
case "$(uname -m)" in
x86_64 | amd64) ;;
*)
  msg_error "SafeLine CE images are linux/amd64 only; unsupported architecture: $(uname -m) (ARM64 requires upstream Pro images)"
  exit 1
  ;;
esac
if ! grep -qw ssse3 /proc/cpuinfo; then
  msg_error "SafeLine requires an x86_64 CPU with SSSE3 (upstream engine requirement); not found in /proc/cpuinfo"
  exit 1
fi

SAFELINE_DIR="/opt/safeline-waf"
SAFELINE_DEFAULT_VERSION="9.4.7"

# --- Configuration inputs (prompt only when unset, cf. CONTRIBUTING.md) ---
# var_safeline_waf_version is exported by ct/safeline-waf.sh so it survives
# lxc-attach; an exported value is honoured unattended. SafeLine image
# tags carry no "v" prefix (9.4.7); a leading v is stripped.
SAFELINE_VERSION="${var_safeline_waf_version:-}"
if [[ -z "${SAFELINE_VERSION}" ]]; then
  SAFELINE_VERSION="${SAFELINE_DEFAULT_VERSION}"
fi
if [[ "${SAFELINE_VERSION}" != "latest" ]]; then
  SAFELINE_VERSION="${SAFELINE_VERSION#v}"
fi
if [[ "${SAFELINE_VERSION}" != "latest" && ! "${SAFELINE_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid SafeLine version: ${var_safeline_waf_version:-} (expect 'latest' or X.Y.Z)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- Updater ----------------------------------------------------------------
# safeline-waf-update [latest | X.Y.Z]: rewrites only IMAGE_TAG in
# /opt/safeline-waf/.env, pulls the new images, restarts the stack through
# the systemd unit and polls the management API's own health endpoint;
# the tag is rolled back (and the previous release restarted) when the
# new release never becomes healthy. The database lives in
# resources/postgres/data and is untouched by an image bump within the
# pinned postgres:15.2 major; take your own backup of that directory
# (and .env) before crossing versions.
msg_info "Creating SafeLine WAF Updater"
cat <<'SLUPDATE' >/usr/local/bin/safeline-waf-update
#!/usr/bin/env bash
# Usage: safeline-waf-update [latest | X.Y.Z]
set -euo pipefail

SAFELINE_DIR="${SAFELINE_DIR:-/opt/safeline-waf}"
ENV_FILE="${SAFELINE_DIR}/.env"
COMPOSE_FILE="${SAFELINE_DIR}/compose.yaml"

# Serialize concurrent updater invocations before any .env rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (see core/atomicity discipline: unlinking would let a concurrent run
# open a fresh inode and win flock on a different file); process exit
# closes fd 9 and releases the lock.
exec 9>"${SAFELINE_LOCK_FILE:-/var/lock/safeline-waf-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another safeline-waf-update is already running" >&2
  exit 1
fi

[[ -f "${ENV_FILE}" && -f "${COMPOSE_FILE}" ]] || {
  echo "ERROR: no SafeLine WAF installation found at ${SAFELINE_DIR}" >&2
  exit 1
}

requested="${1:-latest}"
tag="${requested}"
if [[ "${tag}" != "latest" ]]; then
  tag="${tag#v}"
fi
if [[ "${tag}" != "latest" && ! "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: invalid SafeLine image tag: ${requested} (expect 'latest' or X.Y.Z)" >&2
  exit 1
fi

env_get() {
  sed -n "s/^$1=//p" "${ENV_FILE}" | tail -n 1
}

previous_tag="$(env_get IMAGE_TAG)"
[[ -n "${previous_tag}" ]] || {
  echo "ERROR: no IMAGE_TAG found in ${ENV_FILE}" >&2
  exit 1
}
if [[ "${previous_tag}" == "${tag}" ]]; then
  echo "SafeLine ${tag} already installed; nothing to do."
  exit 0
fi

# Health endpoint port: the operator's MGT_PORT from .env, falling back
# to the upstream default 9443 when unset or malformed.
mgt_port="$(env_get MGT_PORT)"
if [[ ! "${mgt_port}" =~ ^[0-9]+$ ]] || ((10#${mgt_port} < 1 || 10#${mgt_port} > 65535)); then
  mgt_port="9443"
fi

set_tag() {
  local new_tag="$1" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")"
  # Rewrite only the IMAGE_TAG line; the tag is validated above
  # (latest or X.Y.Z), so it carries no sed replacement metacharacters.
  if grep -q '^IMAGE_TAG=' "${ENV_FILE}"; then
    sed "s/^IMAGE_TAG=.*/IMAGE_TAG=${new_tag}/" "${ENV_FILE}" >"${tmp}"
  else
    cat "${ENV_FILE}" >"${tmp}"
    printf 'IMAGE_TAG=%s\n' "${new_tag}" >>"${tmp}"
  fi
  chmod --reference="${ENV_FILE}" "${tmp}"
  mv -f "${tmp}" "${ENV_FILE}"
}

# Set once the running stack may have been disturbed (the restart was
# attempted); only then does rollback restart it. A failed pull leaves
# the old release serving, and restarting it would interrupt it for
# nothing.
recovery_needed=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back IMAGE_TAG to ${previous_tag}" >&2
  set_tag "${previous_tag}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    systemctl restart safeline-waf 2>/dev/null || true
  fi
}

trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

set_tag "${tag}"
# Pull before restarting anything: a failed pull (unknown tag, registry
# outage) leaves the running stack untouched; the EXIT trap restores
# IMAGE_TAG on disk without restarting it.
docker compose --project-directory "${SAFELINE_DIR}" --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" pull

recovery_needed=1
systemctl restart safeline-waf

# Type=simple + compose: `systemctl restart` returns once the compose
# shim exits, not once the management container serves. Poll the stack's
# own health endpoint (mgt ships GET /api/open/health) before declaring
# success; on timeout the EXIT trap rolls the tag back and restarts.
healthy=0
health_tries="${SAFELINE_HEALTH_TRIES:-90}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=90 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -kfsS --max-time 5 "https://127.0.0.1:${mgt_port}/api/open/health" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: SafeLine ${tag} did not become healthy on port ${mgt_port}" >&2
  exit 1
fi

trap - EXIT
printf '%s\n' "${tag}" >"${SAFELINE_DIR}/VERSION"
echo "Installed SafeLine ${tag}"
SLUPDATE
chmod +x /usr/local/bin/safeline-waf-update
msg_ok "Created SafeLine WAF Updater"

msg_info "Installing SafeLine WAF ${SAFELINE_VERSION}"
mkdir -p \
  "${SAFELINE_DIR}/resources/postgres/data" \
  "${SAFELINE_DIR}/resources/mgt" \
  "${SAFELINE_DIR}/resources/sock" \
  "${SAFELINE_DIR}/resources/nginx" \
  "${SAFELINE_DIR}/resources/detector" \
  "${SAFELINE_DIR}/resources/chaos" \
  "${SAFELINE_DIR}/resources/luigi" \
  "${SAFELINE_DIR}/resources/cache" \
  "${SAFELINE_DIR}/logs/nginx" \
  "${SAFELINE_DIR}/logs/detector"

# Upstream compose.yaml verbatim (chaitin/SafeLine main at the time of
# writing), so the deployed stack is exactly the one upstream ships —
# including tengine's host networking. Image names are parameterised by
# .env (IMAGE_PREFIX/REGION/ARCH_SUFFIX/IMAGE_TAG); the defaults there
# resolve to the international edition (chaitin/safeline-*-g:<version>).
# Paths below stay literal (/opt/safeline-waf/...) rather than expanding
# ${SAFELINE_DIR} so the file is identical to upstream's and remains a
# drop-in replacement; compose only interpolates the variables upstream
# itself parameterises.
cat <<'SLCOMPOSE' >"${SAFELINE_DIR}/compose.yaml"
networks:
  safeline-ce:
    name: safeline-ce
    driver: bridge
    ipam:
      driver: default
      config:
        - gateway: ${SUBNET_PREFIX:?SUBNET_PREFIX required}.1
          subnet: ${SUBNET_PREFIX}.0/24
    driver_opts:
      com.docker.network.bridge.name: safeline-ce

services:
  postgres:
    container_name: safeline-pg
    restart: always
    image: ${IMAGE_PREFIX}/safeline-postgres${ARCH_SUFFIX}:15.2
    volumes:
      - /opt/safeline-waf/resources/postgres/data:/var/lib/postgresql/data
      - /etc/localtime:/etc/localtime:ro
    environment:
      - POSTGRES_USER=safeline-ce
      - POSTGRES_PASSWORD=${POSTGRES_PASSWORD:?postgres password required}
    networks:
      safeline-ce:
        ipv4_address: ${SUBNET_PREFIX}.2
    command: [postgres, -c, max_connections=600]
    healthcheck:
      test: pg_isready -U safeline-ce -d safeline-ce
  mgt:
    container_name: safeline-mgt
    restart: always
    image: ${IMAGE_PREFIX}/safeline-mgt${REGION}${ARCH_SUFFIX}${RELEASE}:${IMAGE_TAG:?image tag required}
    volumes:
      - /etc/localtime:/etc/localtime:ro
      - /opt/safeline-waf/resources/mgt:/app/data
      - /opt/safeline-waf/logs/nginx:/app/log/nginx:z
      - /opt/safeline-waf/resources/sock:/app/sock
      - /var/run:/app/run
    ports:
      - ${MGT_PORT:-9443}:1443
    healthcheck:
      test: curl -k -f https://localhost:1443/api/open/health
    environment:
      - MGT_PG=postgres://safeline-ce:${POSTGRES_PASSWORD}@safeline-pg/safeline-ce?sslmode=disable
      # Optional override for the control channel token that tcontrollerd has to
      # present before it may subscribe. Leave it empty to use
      # /opt/safeline-waf/resources/sock/mgt_grpc_token, which this container
      # creates and the tengine container reads.
      - MGT_GRPC_TOKEN=${MGT_GRPC_TOKEN:-}
      # Token required on GET /api/OTPUrl as X-Bootstrap-Token. Leave empty
      # to let the process generate one into
      # /opt/safeline-waf/resources/sock/tfa_bootstrap_token (0600) and log the
      # path. The console must send that value; until it does, bind with curl.
      - MGT_BOOTSTRAP_TOKEN=${MGT_BOOTSTRAP_TOKEN:-}
      # How long the account may be bound without a credential, measured from
      # the moment the installation was set up (or from `mgt -reset_user
      # admin`, which opens it again). Defaults to 30m; set it to 0 to leave
      # the bootstrap open until the first login, which is what older releases
      # did. A console that is bound after the window closed answers with an
      # error that names the command to reopen it, and never rejects a pending
      # secret that is already bound to the address that asks for it.
      - MGT_BOOTSTRAP_WINDOW=${MGT_BOOTSTRAP_WINDOW:-}
    depends_on:
      - postgres
      - fvm
    logging:
      driver: "json-file"
      options:
        max-size: "100m"
        max-file: "5"
    networks:
      safeline-ce:
        ipv4_address: ${SUBNET_PREFIX}.4
  detect:
    container_name: safeline-detector
    restart: always
    image: ${IMAGE_PREFIX}/safeline-detector${REGION}${ARCH_SUFFIX}${RELEASE}:${IMAGE_TAG}
    volumes:
      - /opt/safeline-waf/resources/detector:/resources/detector
      - /opt/safeline-waf/logs/detector:/logs/detector
      - /etc/localtime:/etc/localtime:ro
    environment:
      - LOG_DIR=/logs/detector
    networks:
      safeline-ce:
        ipv4_address: ${SUBNET_PREFIX}.5
  tengine:
    container_name: safeline-tengine
    restart: always
    image: ${IMAGE_PREFIX}/safeline-tengine${REGION}${ARCH_SUFFIX}${RELEASE}:${IMAGE_TAG}
    volumes:
      - /etc/localtime:/etc/localtime:ro
      - /etc/resolv.conf:/etc/resolv.conf:ro
      - /opt/safeline-waf/resources/nginx:/etc/nginx
      - /opt/safeline-waf/resources/detector:/resources/detector
      - /opt/safeline-waf/resources/chaos:/resources/chaos
      - /opt/safeline-waf/logs/nginx:/var/log/nginx:z
      - /opt/safeline-waf/resources/cache:/usr/local/nginx/cache
      - /opt/safeline-waf/resources/sock:/app/sock
    environment:
      - TCD_MGT_API=https://${SUBNET_PREFIX}.4:1443/api/open/publish/server
      - TCD_SNSERVER=${SUBNET_PREFIX}.5:8000
      # Optional override for the control channel token; empty means the token
      # file in /opt/safeline-waf/resources/sock is used.
      - TCD_MGT_TOKEN=${MGT_GRPC_TOKEN:-}
      # deprecated
      - SNSERVER_ADDR=${SUBNET_PREFIX}.5:8000
      - CHAOS_ADDR=${SUBNET_PREFIX}.10
    ulimits:
      nofile: 131072
    network_mode: host
  luigi:
    container_name: safeline-luigi
    restart: always
    image: ${IMAGE_PREFIX}/safeline-luigi${REGION}${ARCH_SUFFIX}${RELEASE}:${IMAGE_TAG}
    environment:
      - MGT_IP=${SUBNET_PREFIX}.4
      - LUIGI_PG=postgres://safeline-ce:${POSTGRES_PASSWORD}@safeline-pg/safeline-ce?sslmode=disable
    volumes:
      - /etc/localtime:/etc/localtime:ro
      - /opt/safeline-waf/resources/luigi:/app/data
    logging:
      driver: "json-file"
      options:
        max-size: "100m"
        max-file: "5"
    depends_on:
      - detect
      - mgt
    networks:
      safeline-ce:
        ipv4_address: ${SUBNET_PREFIX}.7
  fvm:
    container_name: safeline-fvm
    restart: always
    image: ${IMAGE_PREFIX}/safeline-fvm${REGION}${ARCH_SUFFIX}${RELEASE}:${IMAGE_TAG}
    volumes:
      - /etc/localtime:/etc/localtime:ro
    logging:
      driver: "json-file"
      options:
        max-size: "100m"
        max-file: "5"
    networks:
      safeline-ce:
        ipv4_address: ${SUBNET_PREFIX}.8
  chaos:
    container_name: safeline-chaos
    restart: always
    image: ${IMAGE_PREFIX}/safeline-chaos${REGION}${ARCH_SUFFIX}${RELEASE}:${IMAGE_TAG}
    logging:
      driver: "json-file"
      options:
        max-size: "100m"
        max-file: "10"
    environment:
      - DB_ADDR=postgres://safeline-ce:${POSTGRES_PASSWORD}@safeline-pg/safeline-ce?sslmode=disable
    volumes:
      - /opt/safeline-waf/resources/sock:/app/sock
      - /opt/safeline-waf/resources/chaos:/app/chaos
    networks:
      safeline-ce:
        ipv4_address: ${SUBNET_PREFIX}.10
SLCOMPOSE
msg_ok "Installed SafeLine WAF ${SAFELINE_VERSION}"

msg_info "Creating SafeLine WAF Config"
# POSTGRES_PASSWORD is generated fresh per install (never committed,
# never reused) and the .env file is created under a restrictive umask
# so it is never briefly world-readable; it stays mode 600. An existing
# .env (reinstall) is preserved untouched: its password owns the
# initialized PostgreSQL data directory.
if [[ ! -e "${SAFELINE_DIR}/.env" ]]; then
  SAFELINE_PG_PASSWORD="$(openssl rand -hex 32)"
  [[ "${SAFELINE_PG_PASSWORD}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the SafeLine PostgreSQL password"
    exit 1
  }
  (
    umask 077
    cat <<EOF2 >"${SAFELINE_DIR}/.env"
SAFELINE_DIR=${SAFELINE_DIR}
IMAGE_PREFIX=chaitin
REGION=-g
ARCH_SUFFIX=
RELEASE=
IMAGE_TAG=${SAFELINE_VERSION}
MGT_PORT=9443
POSTGRES_PASSWORD=${SAFELINE_PG_PASSWORD}
SUBNET_PREFIX=172.22.222
EOF2
  )
fi
chmod 600 "${SAFELINE_DIR}/.env"
msg_ok "Created SafeLine WAF Config"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/safeline-waf.service
[Unit]
Description=SafeLine WAF (official Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${SAFELINE_DIR}
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=600
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
systemctl enable -q safeline-waf
msg_ok "Created Service"

msg_info "Pulling SafeLine WAF ${SAFELINE_VERSION}"
$STD docker compose --project-directory "${SAFELINE_DIR}" --env-file "${SAFELINE_DIR}/.env" -f "${SAFELINE_DIR}/compose.yaml" pull
msg_ok "Pulled SafeLine WAF ${SAFELINE_VERSION}"

msg_info "Starting SafeLine WAF Service"
systemctl start safeline-waf || {
  msg_error "SafeLine WAF failed to start; inspect: journalctl -u safeline-waf -n 100 --no-pager"
  exit 1
}
# Poll the management API's own health endpoint on loopback (compose up
# returns long before mgt serves). Fail the install loudly instead of
# reporting a broken stack as success.
health_ready=0
for _ in $(seq 1 90); do
  if curl -kfsS --max-time 5 https://127.0.0.1:9443/api/open/health >/dev/null 2>&1; then
    health_ready=1
    break
  fi
  sleep 2
done
if [[ "${health_ready}" != "1" ]]; then
  msg_error "SafeLine management API did not answer on https://127.0.0.1:9443/api/open/health (check: journalctl -u safeline-waf -n 50)"
  exit 1
fi
SAFELINE_INSTALLED_TAG="$(sed -n 's/^IMAGE_TAG=//p' "${SAFELINE_DIR}/.env" | tail -n 1)"
printf '%s\n' "${SAFELINE_INSTALLED_TAG}" >"${SAFELINE_DIR}/VERSION"
msg_ok "Started SafeLine WAF Service"

motd_ssh
customize
cleanup_lxc
