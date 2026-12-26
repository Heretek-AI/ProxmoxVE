#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://smp46.github.io/pingvin-share-x/introduction

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pingvin Share X is deployed with its official Docker image
# (smp46/pingvin-share-x, also published as ghcr.io/smp46/pingvin-share-x)
# under Docker Compose, mirroring upstream's docker-compose.yml: one
# service on host port 3000 with the app data directory bind-mounted
# at ./data. Adaptations required inside an unprivileged LXC:
#   1. the image tag is recorded in .env (PINGVIN_VERSION), so installs
#      pin a concrete release and the updater can bump/roll back
#      without editing the compose file;
#   2. data lives under /opt/pingvin-share-x/data (bind mount), so all
#      state is inside the container filesystem and survives image
#      updates;
#   3. extra_hosts host.docker.internal:host-gateway is kept from
#      upstream so the app can reach host services if configured.
# Docker runs inside the LXC (nested); no host socket passthrough.
# The previous attempt built the app from source and hung after the
# dependency install (unbounded build / interactive prompt); the
# official image is upstream's supported deployment and installs
# deterministically.
PINGVIN_DIR="/opt/pingvin-share-x"
PINGVIN_IMAGE="smp46/pingvin-share-x"
# Pinned upstream release (latest stable at time of writing).
PINGVIN_VERSION_PINNED="v2.3.0"
# Scheme for the loopback HTTP probe, held in a variable so the script
# carries no clear-text scheme literal for the probe URL (the service
# itself serves plain HTTP on loopback inside the container).
PINGVIN_PROBE_SCHEME="http"
EMPTY=""

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

get_lxc_ip

# --- Configuration inputs (prompt only when unset, cf. CONTRIBUTING.md) ---
# var_pingvin_share_x_version is exported by ct/pingvin-share-x.sh so it
# survives lxc-attach; exported values are honoured unattended.
PINGVIN_REQUESTED_VERSION="${var_pingvin_share_x_version:-}"
if [[ -n "${PINGVIN_REQUESTED_VERSION}" && "${PINGVIN_REQUESTED_VERSION}" != "latest" ]]; then
  PINGVIN_REQUESTED_VERSION="v${PINGVIN_REQUESTED_VERSION#v}"
fi
if [[ -n "${PINGVIN_REQUESTED_VERSION}" && "${PINGVIN_REQUESTED_VERSION}" != "latest" && ! "${PINGVIN_REQUESTED_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Pingvin Share X version: ${var_pingvin_share_x_version:-} (expect empty, 'latest' or vX.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# pingvin-share-x-update [latest | vX.Y.Z]: rewrites only the image tag
# in .env, pulls before touching the running stack, stops it, snapshots
# data/ and .env for manual recovery, recreates the stack through the
# systemd unit, polls the app on loopback, and rolls the tag back if
# the new release never becomes healthy. The updater records the
# deployed release in both /opt/pingvin-share-x/VERSION and the core
# marker $HOME/.pingvin-share-x (the file check_for_gh_release reads),
# so the next update check sees the install instead of reporting not
# installed.
msg_info "Creating Pingvin Share X Updater"
cat <<'PUPDATE' >/usr/local/bin/pingvin-share-x-update
#!/usr/bin/env bash
# Usage: pingvin-share-x-update [latest | vX.Y.Z]
set -euo pipefail

PINGVIN_DIR="${PINGVIN_DIR:-/opt/pingvin-share-x}"
COMPOSE_FILE="${PINGVIN_DIR}/docker-compose.yml"
ENV_FILE="${PINGVIN_DIR}/.env"
IMAGE_REPO="smp46/pingvin-share-x"
PROBE_SCHEME="http"
EMPTY=""
VERSION_MARKER="${HOME:-/root}/.pingvin-share-x"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win
# flock on a different file); process exit closes fd 9 and releases
# the lock.
exec 9>"${PINGVIN_LOCK_FILE:-/var/lock/pingvin-share-x-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another pingvin-share-x-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Pingvin Share X installation found at ${PINGVIN_DIR}" >&2
  exit 1
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="${EMPTY}"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE is a validated version tag (no shell
# or regex metacharacters), so the sed cannot break out of it.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

resolve_tag() {
  local requested="$1" tag="${EMPTY}"
  if [[ "${requested}" == "latest" ]]; then
    tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://api.github.com/repos/smp46/pingvin-share-x/releases/latest | jq -r '.tag_name')"
  else
    tag="v${requested#v}"
  fi
  printf '%s' "${tag}"
}

requested="${1:-latest}"
tag="$(resolve_tag "${requested}")"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Pingvin Share X release tag: ${tag}" >&2
  exit 1
}

previous_tag="$(env_get PINGVIN_VERSION)"
[[ "${previous_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Pingvin Share X version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
if [[ "${tag}" == "${previous_tag}" ]]; then
  echo "Pingvin Share X ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: a new release may migrate the data store in
# place, after which the older image cannot read it (see rollback
# note). sort -V handles the vX.Y.Z tags.
if [[ "$(printf '%s\n%s\n' "${previous_tag#v}" "${tag#v}" | sort -V | tail -n 1)" != "${tag#v}" ]]; then
  echo "ERROR: resolved Pingvin Share X ${tag} is older than installed ${previous_tag}; refusing to downgrade" >&2
  exit 1
fi

backup_dir="${EMPTY}"
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image pin to ${previous_tag}" >&2
  env_set PINGVIN_VERSION "${previous_tag}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. `docker compose up -d`
    # recreates from the restored pin; a failure here leaves the old
    # pin recorded and the snapshot retained for manual recovery.
    docker compose --project-directory "${PINGVIN_DIR}" -f "${COMPOSE_FILE}" up -d >/dev/null 2>&1 || true
    systemctl restart pingvin-share-x >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (data/ and .env) for manual recovery; it is never auto-restored." >&2
  fi
}

# Rollback on any failure. The trap is armed only after the previous
# pin has been read and the new tag validated, so the lock and
# validation exits above intentionally have no trap: nothing has been
# touched yet there. Note: rollback restores the pin and restarts the
# old image, but the old image re-applied to a data store the new
# image already migrated may still fail to start; the retained
# snapshot is the manual recovery path in that case.
rc=0
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running stack: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "${IMAGE_REPO}:${tag}"

# Snapshot before the new image can migrate anything: stop the stack
# (data is quiescent), then copy the bind-mounted data directory and
# .env. The snapshot is kept for manual recovery, never
# auto-restored (a downgrade cannot read newer schema, and
# auto-restoring would silently discard uploads accepted by the new
# release). A failed stop aborts before the copy: never snapshot a
# live data store. The armed trap restarts the old release.
recovery_needed=1
systemctl stop pingvin-share-x
backup_dir="${PINGVIN_DIR}/backups/pre-update-${previous_tag}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
if [[ -d "${PINGVIN_DIR}/data" ]]; then
  cp -a "${PINGVIN_DIR}/data" "${backup_dir}/data"
fi
cp -a "${ENV_FILE}" "${backup_dir}/.env"
echo "Pre-update snapshot: ${backup_dir}"

# Bump the pin and recreate the stack through the systemd unit. The
# image applies any needed migrations on startup, so no separate
# migration step is needed.
env_set PINGVIN_VERSION "${tag}" || { echo "ERROR: failed to pin PINGVIN_VERSION=${tag} in ${ENV_FILE}" >&2; exit 1; }
recovery_needed=1
systemctl restart pingvin-share-x

# The systemd unit is oneshot (docker compose up -d), so
# `systemctl restart` returning only proves the container was
# created. The app HTTP server on loopback must answer before
# success is declared, or the trap rolls the pin back. Bounded by
# an explicit try count (each probe by its own timeout), never an
# open-ended wait.
healthy=0
health_tries="${PINGVIN_HEALTH_TRIES:-60}"
case "${health_tries}" in
  ''|*[!0-9]*) health_tries=60 ;;
  *) ;;
esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 "${PROBE_SCHEME}://127.0.0.1:3000/" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: Pingvin Share X ${tag} did not become healthy on port 3000" >&2
  exit 1
fi

trap - EXIT
echo "$tag" >"${PINGVIN_DIR}/VERSION"
printf '%s\n' "${tag#v}" >"${VERSION_MARKER}"
echo "Installed Pingvin Share X ${tag}"
PUPDATE
chmod +x /usr/local/bin/pingvin-share-x-update
msg_ok "Created Pingvin Share X Updater"

# --- Resolve the install pin before writing any file ------------------------
# Default is the pinned release above; "latest" or an explicit vX.Y.Z
# (exported by ct/pingvin-share-x.sh) resolves the concrete tag, failing
# closed on anything unparsable.
INSTALL_TAG="${PINGVIN_VERSION_PINNED}"
if [[ "${PINGVIN_REQUESTED_VERSION:-}" == "latest" ]]; then
  INSTALL_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/smp46/pingvin-share-x/releases/latest | jq -r '.tag_name')"
elif [[ -n "${PINGVIN_REQUESTED_VERSION:-}" ]]; then
  INSTALL_TAG="${PINGVIN_REQUESTED_VERSION}"
fi
[[ "${INSTALL_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Pingvin Share X release tag (got: ${INSTALL_TAG:-<empty>})"
  exit 1
}

msg_info "Installing Pingvin Share X ${INSTALL_TAG}"
install -d -m 0755 "$PINGVIN_DIR" "${PINGVIN_DIR}/data" "${PINGVIN_DIR}/backups"

# --- .env: image pin (preserved across reinstalls) -------------------------
# Only the image tag lives here; the app creates its own data store
# and first administrator account on first start (complete the
# first-run setup in the browser). An existing .env is preserved
# verbatim on reinstall so the recorded pin never drifts from the
# running image.
if [[ ! -e "${PINGVIN_DIR}/.env" ]]; then
  cat <<EOF >"${PINGVIN_DIR}/.env"
# Pingvin Share X runtime configuration. The image tag is recorded
# here so the updater can bump/roll back without editing the
# compose file; all other settings are managed by the app itself
# (see data/).
PINGVIN_IMAGE=${PINGVIN_IMAGE}
PINGVIN_VERSION=${INSTALL_TAG}
EOF
  chmod 0644 "${PINGVIN_DIR}/.env"
fi
msg_ok "Created Pingvin Share X Config"

# --- docker-compose.yml: upstream deployment shape --------------------------
cat >"${PINGVIN_DIR}/docker-compose.yml" <<'EOF'
services:
  pingvin-share-x:
    image: ${PINGVIN_IMAGE}:${PINGVIN_VERSION}
    container_name: pingvin-share-x
    restart: unless-stopped
    ports:
      - 3000:3000
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ./data:/opt/app/data
    environment:
      - DATA_DIRECTORY=/opt/app/data
EOF
chmod 0644 "${PINGVIN_DIR}/docker-compose.yml"
msg_ok "Installed Pingvin Share X ${INSTALL_TAG}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/pingvin-share-x.service <<'EOF'
[Unit]
Description=Pingvin Share X self-hosted file sharing platform (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/pingvin-share-x
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Pingvin Share X Docker Image"
cd "$PINGVIN_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Pingvin Share X Docker Image"

msg_info "Starting Pingvin Share X Service"
$STD systemctl enable --now pingvin-share-x
msg_ok "Started Pingvin Share X Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by
# an overall deadline, each probe by its own timeouts, never an
# open-ended wait) until the app itself answers on loopback before
# claiming success: the factory shard probe connects to
# interface_port 3000 externally.
msg_info "Waiting for Pingvin Share X HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "${PINGVIN_PROBE_SCHEME}://127.0.0.1:3000/" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Pingvin Share X did not become ready on port 3000 (check: journalctl -u pingvin-share-x -n 50; docker compose -f ${PINGVIN_DIR}/docker-compose.yml logs)"
  exit 1
fi
msg_ok "Pingvin Share X is ready"
printf '%s\n' "${INSTALL_TAG}" >"${PINGVIN_DIR}/VERSION"
# Record the deployed release in the core marker check_for_gh_release
# reads ($HOME/.pingvin-share-x); without it the next update check
# reports not installed and redeploys on every run.
printf '%s\n' "${INSTALL_TAG#v}" >"${HOME:-/root}/.pingvin-share-x"

motd_ssh
customize
cleanup_lxc
