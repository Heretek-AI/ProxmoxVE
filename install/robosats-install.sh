#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/RoboSats/robosats

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh, install/sim-studio-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here. The
# COMMUNITY_SCRIPTS_URL default below keeps this file aligned with the
# fixed new-installer header (AGENTS.md) without sourcing the
# host-side build.func inside the container, where lxc/platform.func
# detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# RoboSats is a Tor-first, Lightning-escrowed peer-to-peer bitcoin
# exchange. Upstream ships two different things under that name, and
# this installer deploys exactly one of them:
#
#   Client (what this script installs, the Umbrel-equivalent reading
#   of Heretek-AI/ProxmoxVE issue 355): upstream's sovereign-node
#   client (nodeapp/) is an Alpine Docker image running nginx plus
#   socat forwards that expose each public coordinator's onion API
#   over HTTP on localhost through a Tor SOCKS proxy, while nginx
#   serves the static frontend with a self-signed TLS certificate on
#   port 12596. The example orchestration
#   (nodeapp/docker-compose-example.yml) is two services: the client
#   image with network_mode set to service:tor, and a Tor sidecar
#   that owns the network namespace and publishes 12596. This
#   installer runs that same shape inside the LXC with Docker
#   Compose, with only these adaptations:
#     1. the client image is pinned by tag AND digest (upstream's
#        example floats recksato/robosats-client:latest); the
#        tag/digest live in .env so the updater can bump and roll
#        back the pin without editing the compose file;
#     2. upstream publishes no Tor image: both the nodeapp example
#        and RoboSats/robosats-deploy build their Tor sidecar from a
#        local docker/tor context. This installer embeds that same
#        context (Dockerfile, entrypoint.sh, torrc, mirroring
#        upstream verbatim except the base) under /opt/robosats/tor
#        and builds it locally, with the Alpine base pinned by
#        digest instead of upstream's floating alpine:3;
#     3. the only published port is the client HTTPS port 12596
#        (ROBOSATS_PUBLISH in .env, bound on the Tor service exactly
#        as upstream's example does because the client shares Tor's
#        network namespace). Tor SOCKS (9050) and the socat bridges
#        stay inside that namespace and are never published;
#     4. Tor state lives in the named volume tor_data and the TLS
#        certificate the client generates on first start lives in
#        the named volume robosats_ssl, both preserved across
#        updates. (Named volumes rather than upstream's ./ssl bind
#        directory: a bind mount breaks when the host directory's
#        owner differs from the container root under user-namespace
#        mapping, which the first-start openssl certificate write
#        surfaces immediately - proven in the pre-PR smoke test.) The client shape has no application
#        secrets (no wallet, no coordinator credentials): .env
#        holds only the image pins and the publish port, mode 0600
#        like every other Heretek Docker installer.
#
#   Coordinator (deliberately NOT installed): upstream's supported
#   production coordinator (RoboSats/robosats-deploy) is a
#   fifteen-plus-service stack sharing Tor's network namespace -
#   Django, PostgreSQL, Redis, Celery workers, nginx, Bitcoin Core
#   and a funded mainnet LND/CLN node whose wallet the coordinator
#   spends from (federation minimums: 6M sats capacity, 3 channels,
#   a direct channel to the DevFund node), plus dispute-resolution
#   and jurisdiction duties for the operator. That is a
#   funds-at-risk operator role, not a default-on LXC app, so this
#   script refuses by design to deploy it: run it manually on a VM
#   per RoboSats/robosats-deploy if you accept that role. There
#   is intentionally no coordinator opt-in variable here.
#
# Docker runs inside this unprivileged LXC (nesting/keyctl are
# enabled by ct/robosats.sh); no host Docker socket is passed
# through.
ROBOSATS_DIR="/opt/robosats"
# Single definition for the repeated empty-string literal below (and
# in the embedded updater): hoisting it keeps the shell SonarCloud-
# clean (no repeated empty-string literals) while preserving the
# exact fail-closed semantics of every assignment that uses it.
ROBOSATS_EMPTY=""

# Pinned to RoboSats v0.8.9-alpha (the newest upstream release at the
# time of writing, resolved live 2026-12-16: the Docker Hub
# recksato/robosats-client v0.8.9-alpha tag carried this digest, and
# the upstream nodeapp Dockerfile confines the client to
# alpine:3.23). Re-verify before bumping:
#   recksato/robosats-client:v0.8.9-alpha (Docker Hub);
#   the Tor sidecar base alpine:3.23 (Docker Hub, library/alpine).
CLIENT_VERSION="v0.8.9-alpha"
CLIENT_PINNED_DIGEST="sha256:f6b86eeacdc4349f660a68c88266f7581c603f0e232f129fffbfa00e64756c3e"
ALPINE_PINNED_DIGEST="sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2"

# Bounded probe: the client root over HTTPS (self-signed certificate,
# hence -k) must answer 2xx or 3xx before success is claimed. The
# static frontend is served by nginx immediately; full coordinator
# reachability additionally needs Tor bootstrap and the socat
# bridges to the public coordinators' onion services, which no
# loopback probe can prove.
robosats_wait_for_client() {
  local deadline=$((SECONDS + 180)) code
  while ((SECONDS < deadline)); do
    code="$(curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 https://127.0.0.1:12596/ 2>/dev/null || true)"
    if [[ "${code}" =~ ^[23][0-9][0-9]$ ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- RoboSats client version input -------------------------------------------
# var_robosats_version is exported by ct/robosats.sh so it reaches
# this script through lxc-attach. The initial install always
# installs the pinned release above (its digest is recorded here and
# verified); a non-empty var_robosats_version is honoured later by
# /usr/bin/update (robosats-update resolves that release and its
# digest live), never silently ignored. A malformed value fails the
# install here instead of failing obscurely at update time.
if [[ -n "${var_robosats_version:-}" && "${var_robosats_version}" != "latest" ]]; then
  if [[ ! "${var_robosats_version}" =~ ^v?[0-9][0-9A-Za-z._-]{0,62}$ ]]; then
    msg_error "Invalid var_robosats_version: ${var_robosats_version} (expected empty, 'latest' or a release tag such as v0.8.9-alpha)"
    exit 1
  fi
  msg_warn "var_robosats_version=${var_robosats_version} is honoured by /usr/bin/update after install; this install always deploys the pinned RoboSats client ${CLIENT_VERSION}, then run update to move"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing RoboSats Client ${CLIENT_VERSION} (client only - no coordinator, no wallet)"
install -d -m 0755 "${ROBOSATS_DIR}" "${ROBOSATS_DIR}/backups" "${ROBOSATS_DIR}/tor"

# --- .env: image pins (mode 0600, preserved across reinstalls) ---------------
# The client shape carries no application secrets: there is no
# account database, no API key and no wallet credential to generate
# (the TLS private key is generated by the client image itself on
# first start into the robosats_ssl volume). .env therefore
# holds only the client
# image pin and the published port, written under a restrictive
# umask and kept mode 0600 like every Heretek Docker installer's env
# file; an existing .env is preserved verbatim on reinstall and only
# chmodded, so a deliberate manual pin is never clobbered.
if [[ ! -e "${ROBOSATS_DIR}/.env" ]]; then
  (
    umask 077
    cat <<EOF >"${ROBOSATS_DIR}/.env"
# RoboSats client runtime configuration (image pins only - the
# client shape has no application secrets; keep mode 0600 anyway).
ROBOSATS_CLIENT_TAG=${CLIENT_VERSION}
ROBOSATS_CLIENT_DIGEST=${CLIENT_PINNED_DIGEST}
ROBOSATS_PUBLISH=12596
EOF
  )
  chmod 0600 "${ROBOSATS_DIR}/.env"
fi
chmod 0600 "${ROBOSATS_DIR}/.env"
msg_ok "Created RoboSats Client Config"

# --- Tor sidecar build context -------------------------------------------------
# Upstream publishes no Tor image (the nodeapp example and
# robosats-deploy both build a local docker/tor context), so the
# context is embedded here mirroring upstream's docker/tor files:
# Dockerfile (only the base differs - alpine:3.23 pinned by digest
# instead of floating alpine:3), entrypoint.sh and torrc verbatim.
# The tor package itself is resolved by apk from the Alpine 3.23
# release repositories at build time, exactly as upstream builds it.
# The shadow/sudo packages are installed in the same apk transaction
# as tor (one cache-free layer) so a mirror that serves a stale or
# partial index cannot split the build into a tor-only layer that
# later fails for missing user-management tools.
cat >"${ROBOSATS_DIR}/tor/Dockerfile" <<EOF
FROM alpine:3.23@${ALPINE_PINNED_DIGEST}

RUN apk --no-cache --no-progress add tor=~0.4 shadow=~4 sudo=~1

EXPOSE 9001 9050

# hadolint ignore=DL3002
USER root
ARG LOCAL_USER_ID=9999
ENV TOR_DATA=/var/lib/tor

# Add useradd and usermod
# Create user account (UID will be changed in entrypoint script)
RUN useradd -u \${LOCAL_USER_ID} --shell /bin/sh -m alice && \
  usermod -g alice tor

COPY entrypoint.sh /root/entrypoint.sh
COPY torrc /tmp/torrc

ENTRYPOINT [ "/root/entrypoint.sh" ]
EOF

cat >"${ROBOSATS_DIR}/tor/entrypoint.sh" <<'EOF'
#!/bin/sh
set -e

# Create torrc if it doesn't exist
if [ ! -f "/etc/tor/torrc" ]; then
    cp /tmp/torrc /etc/tor/torrc
fi

# Change local user id and group
usermod -u "${LOCAL_USER_ID:?}" alice
groupmod -g "${LOCAL_GROUP_ID:?}" alice

# Set correct owners on volumes
chown -R tor:alice "${TOR_DATA}"
chown -R :alice /etc/tor
chown -R alice:alice /home/alice

exec sudo -u tor /usr/bin/tor
EOF

cat >"${ROBOSATS_DIR}/tor/torrc" <<'EOF'
Log notice file /var/log/tor/notices.log

## The directory for keeping all the keys/etc. By default, we store
## things in $HOME/.tor on Unix, and in Application Data\tor on Windows.
DataDirectory /var/lib/tor
DataDirectoryGroupReadable 1

## Enable ControlPort
ControlPort 9051
CookieAuthentication 1
CookieAuthFileGroupReadable 1
CookieAuthFile /var/lib/tor/control_auth_cookie
EOF
chmod 0755 "${ROBOSATS_DIR}/tor/entrypoint.sh"
chmod 0644 "${ROBOSATS_DIR}/tor/Dockerfile" "${ROBOSATS_DIR}/tor/torrc"
msg_ok "Created Tor Sidecar Build Context"

# The upstream nodeapp/docker-compose-example.yml shape (see the
# header comment for the four documented adaptations). The client
# runs in Tor's network namespace (network_mode: service:tor)
# exactly as upstream defines it, so the single published port
# 12596 lives on the tor service; Tor SOCKS and the socat bridges
# are reachable only inside that namespace. Tor state persists in
# the named volume tor_data; the self-signed TLS certificate the
# client generates on first start persists in the named volume
# robosats_ssl (replace server.crt/server.key in /etc/nginx/ssl
# inside the container with your own certificate and restart to
# use one).
cat >"${ROBOSATS_DIR}/docker-compose.yml" <<'EOF'
# RoboSats sovereign-node client (upstream nodeapp shape, client
# image digest-pinned - see install script header). Client only:
# no coordinator, wallet or Lightning node is deployed here.
services:
  tor:
    build: ./tor
    image: robosats-tor:local
    restart: unless-stopped
    environment:
      LOCAL_USER_ID: "1000"
      LOCAL_GROUP_ID: "1000"
    # The client shares this namespace (network_mode: service:tor),
    # so the client HTTPS port is published here, as upstream's
    # example does. It is the only published port.
    ports:
      - '${ROBOSATS_PUBLISH:-12596}:12596'
    volumes:
      - tor_data:/var/lib/tor

  robosats:
    image: recksato/robosats-client:${ROBOSATS_CLIENT_TAG}@${ROBOSATS_CLIENT_DIGEST}
    restart: unless-stopped
    environment:
      TOR_PROXY_IP: 127.0.0.1
      TOR_PROXY_PORT: 9050
    network_mode: service:tor
    volumes:
      - robosats_ssl:/etc/nginx/ssl
    depends_on:
      - tor

volumes:
  tor_data:
  robosats_ssl:
EOF
chmod 0644 "${ROBOSATS_DIR}/docker-compose.yml"

# Fail closed if any pinned constant lost its shape while editing
# this script: an unpinned upstream "latest" client image must
# never be deployed by this installer.
for _digest in "${CLIENT_PINNED_DIGEST}" "${ALPINE_PINNED_DIGEST}"; do
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Invalid pinned image digest constant: ${_digest}"
    exit 1
  }
done
if ! grep -q "alpine:3.23@${ALPINE_PINNED_DIGEST}" "${ROBOSATS_DIR}/tor/Dockerfile"; then
  msg_error "Tor Dockerfile lost its pinned Alpine base digest, refusing to start"
  exit 1
fi
msg_ok "Installed RoboSats Client ${CLIENT_VERSION} configuration"

msg_info "Creating RoboSats Updater"
# robosats-update is the one path install and /usr/bin/update share:
# it resolves the target RoboSats client release and the Docker Hub
# digest of its image, pulls the new image BEFORE touching the
# running stack, stops the stack, snapshots .env/docker-compose.yml,
# moves only the tag/digest pins in .env, and restarts the stack,
# verifying that the client root answers 2xx/3xx over HTTPS
# afterwards. On failure after the pin moved, the previous pin is
# restored and the stack is brought back best-effort. The tor_data
# volume and the robosats_ssl volume are preserved untouched (never
# copied, never removed, no down -v anywhere). The locally built Tor
# sidecar image is deliberately not moved by the updater: its base
# is pinned in /opt/robosats/tor/Dockerfile and is bumped manually
# after review, exactly as upstream rebuilds its tor context.
cat <<'SUPDATE' >/usr/local/bin/robosats-update
#!/usr/bin/env bash
# Usage: robosats-update [latest | [v]X.Y.Z[-alpha]]
set -euo pipefail

ROBOSATS_DIR="/opt/robosats"
ROBOSATS_EMPTY=""
COMPOSE_FILE="${ROBOSATS_DIR}/docker-compose.yml"
ENV_FILE="${ROBOSATS_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/robosats-update.lock"
if ! flock -n 9; then
  echo "ERROR: another robosats-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no RoboSats client installation found at ${ROBOSATS_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p robosats --project-directory "${ROBOSATS_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${ROBOSATS_EMPTY}"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated release tag or sha256 digest), so the sed below
# cannot break out of the value.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

# resolve_dockerhub_digest REPO TAG: manifest digest of
# docker.io/REPO:TAG via the public registry token flow (anonymous
# pull token -> manifest HEAD). Fails closed: any
# unparsable/missing digest aborts.
resolve_dockerhub_digest() {
  local repo="$1" tag="$2" token="${ROBOSATS_EMPTY}"
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | tr '[:upper:]' '[:lower:]' | sed -n 's|^docker-content-digest:[[:space:]]*||p' | head -n 1
}

# Bounded probe: the client root over HTTPS (self-signed
# certificate, hence -k) must answer 2xx or 3xx.
wait_for_client() {
  local deadline=$((SECONDS + 180)) code
  while ((SECONDS < deadline)); do
    code="$(curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 https://127.0.0.1:12596/ 2>/dev/null || true)"
    if [[ "${code}" =~ ^[23][0-9][0-9]$ ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_version="$(env_get ROBOSATS_CLIENT_TAG)"
previous_digest="$(env_get ROBOSATS_CLIENT_DIGEST)"
[[ "${previous_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || {
  echo "ERROR: cannot read the installed RoboSats client version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    https://api.github.com/repos/RoboSats/robosats/releases/latest |
    jq -r '.tag_name // empty')" || version="${ROBOSATS_EMPTY}"
fi
case "${version}" in
v*) ;;
[0-9]*) version="v${version}" ;;
*) ;;
esac
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || {
  echo "ERROR: could not resolve a RoboSats client release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet robosats 2>/dev/null; then
    if ! wait_for_client; then
      echo "RoboSats client ${version} is installed but the client root is not answering; restarting once"
      systemctl restart robosats || {
        echo "ERROR: restarting the robosats service failed; see journalctl -u robosats" >&2
        exit 1
      }
      wait_for_client || {
        echo "ERROR: RoboSats client ${version} did not become ready after restart; see journalctl -u robosats" >&2
        exit 1
      }
    fi
    echo "RoboSats client ${version} is already installed and ready"
  else
    echo "RoboSats client ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin).
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved RoboSats client ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new digest BEFORE touching the running stack; anything
# unparsable fails closed and leaves the installed release serving.
new_digest="$(resolve_dockerhub_digest recksato/robosats-client "${version}")" || new_digest="${ROBOSATS_EMPTY}"
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for RoboSats client ${version}; leaving ${previous_version} unchanged" >&2
  exit 1
}

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating RoboSats client ${previous_version} -> ${version}"
new_image="recksato/robosats-client:${version}@${new_digest}"
if ! docker pull "${new_image}"; then
  echo "ERROR: pulling ${new_image} failed; leaving ${previous_version} unchanged" >&2
  exit 1
fi

backup_dir="${ROBOSATS_EMPTY}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the RoboSats client pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old image.
  env_set ROBOSATS_CLIENT_TAG "${previous_version}" || true
  env_set ROBOSATS_CLIENT_DIGEST "${previous_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart robosats >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The tor_data and robosats_ssl volumes were preserved and never removed." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digest validated and the image pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the pin moves: stop the stack, then copy the
# config files (.env, compose file). Honest scope: this snapshot
# does NOT contain Tor state - that lives in the tor_data named
# volume, preserved untouched (never copied here, never removed, no
# down -v anywhere), and the TLS certificate lives in the
# robosats_ssl volume, likewise untouched. A failed stop aborts before the
# copy: never snapshot a live stack.
recovery_needed=1
systemctl stop robosats
backup_dir="${ROBOSATS_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (tor_data and robosats_ssl volumes preserved, not copied)"

# Move only the pins. .env carries no secrets to rewrite.
env_set ROBOSATS_CLIENT_TAG "${version}" || { echo "ERROR: failed to pin ROBOSATS_CLIENT_TAG in ${ENV_FILE}" >&2; exit 1; }
env_set ROBOSATS_CLIENT_DIGEST "${new_digest}" || { echo "ERROR: failed to pin ROBOSATS_CLIENT_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart robosats || {
  echo "ERROR: restarting the robosats service on ${version} failed; see journalctl -u robosats" >&2
  exit 1
}
wait_for_client || {
  echo "ERROR: RoboSats client ${version} did not become ready on port 12596; see journalctl -u robosats and docker compose -p robosats --project-directory ${ROBOSATS_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated RoboSats client to ${version}"
SUPDATE
chmod +x /usr/local/bin/robosats-update
msg_ok "Created RoboSats Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/robosats.service <<'EOF'
[Unit]
Description=RoboSats client (Docker Compose stack: Tor sidecar plus client)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/robosats
ExecStart=/usr/bin/docker compose -p robosats --project-directory /opt/robosats -f /opt/robosats/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p robosats --project-directory /opt/robosats -f /opt/robosats/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling and Building RoboSats Client Docker Images"
# Pull the client image and build the Tor sidecar explicitly before
# first start so a registry or build failure aborts the install
# here (with the compose files already on disk for debugging)
# instead of surfacing as a half-started systemd unit. The pull is
# scoped to the robosats (client) service only: the tor service has
# no remote image to pull (it is built from ./tor below).
$STD docker compose -p robosats --project-directory "${ROBOSATS_DIR}" -f "${ROBOSATS_DIR}/docker-compose.yml" pull robosats
$STD docker compose -p robosats --project-directory "${ROBOSATS_DIR}" -f "${ROBOSATS_DIR}/docker-compose.yml" build tor
# `compose config` renders the merged stack (env substitution,
# network_mode: service:tor, the single published port) without
# starting anything; fail the install here if the embedded compose
# file does not render, rather than at first `systemctl start`.
if ! docker compose -p robosats --project-directory "${ROBOSATS_DIR}" -f "${ROBOSATS_DIR}/docker-compose.yml" config -q; then
  msg_error "Embedded RoboSats compose stack failed to render (docker compose config); refusing to start a broken stack"
  exit 1
fi
msg_ok "Pulled and Built RoboSats Docker Images"

msg_info "Starting RoboSats Service"
$STD systemctl enable --now robosats
msg_ok "Started RoboSats Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the client root answers 2xx/3xx over HTTPS before claiming
# success. Tor bootstrap may lag behind this probe; that affects
# coordinator reachability through the socat bridges, not the local
# frontend being served.
msg_info "Waiting for RoboSats client on port 12596"
if ! robosats_wait_for_client; then
  msg_error "RoboSats client did not become ready on port 12596 (check: journalctl -u robosats -n 50; docker compose -p robosats --project-directory ${ROBOSATS_DIR} logs)"
  exit 1
fi
msg_ok "RoboSats client is ready"

msg_info "Open https://$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || echo localhost):12596 in your browser (self-signed certificate warning is expected on first visit). This is the client only: it proxies to public RoboSats coordinators over Tor - no wallet, no custody, nothing to fund. Coordinator reachability additionally needs Tor bootstrap to finish inside the tor container."
msg_warn "Coordinator not included: running your own RoboSats coordinator (funded mainnet Lightning node, roughly fifteen services, dispute-resolution duty) is a manual operator deployment on a VM per https://github.com/RoboSats/robosats-deploy - this installer deliberately does not deploy it."

motd_ssh
customize
cleanup_lxc
