#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/panteLx/BetterShift

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# BetterShift (Next.js 16 + SQLite shift calendar) is deployed exactly as
# upstream documents production: the official GHCR image
# ghcr.io/pantelx/bettershift with a compose file, data volume and .env.
# Upstream publishes that image for linux/amd64 only since v3.0.0 (v2.2.1
# was the last arm64 build), so refuse other architectures instead of
# failing obscurely at pull time. Docker runs inside the LXC (nested);
# the app itself needs only the published amd64 image.
case "$(uname -m)" in
x86_64 | amd64) ;;
*)
  msg_error "BetterShift upstream images are linux/amd64 only (since v3.0.0); unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

BETTERSHIFT_DIR="/opt/bettershift"
BETTERSHIFT_IMAGE="ghcr.io/pantelx/bettershift"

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

# --- Configuration inputs (prompt only when unset, cf. CONTRIBUTING.md) ---
# var_bettershift_tz / var_bettershift_version are exported by ct/bettershift.sh
# so they survive lxc-attach; exported values are honoured unattended.
if [[ -z "${var_bettershift_tz:-}" ]]; then
  read -r -p "${TAB3}Timezone (e.g. Europe/Berlin) [Europe/Berlin]: " var_bettershift_tz || true
fi
var_bettershift_tz="${var_bettershift_tz:-Europe/Berlin}"
# TZ lands in .env and is read by the app for shift times. Reject anything
# outside a conservative allowlist (IANA shape) so a stray newline or shell
# metacharacter can never break out of the env file.
if [[ ! "${var_bettershift_tz}" =~ ^[A-Za-z0-9_+\-]{1,64}(/[A-Za-z0-9_+\-]{1,64}){0,2}$ ]]; then
  msg_error "Invalid timezone: ${var_bettershift_tz} (expect an IANA name such as Europe/Berlin or UTC)"
  exit 1
fi

BETTERSHIFT_VERSION="${var_bettershift_version:-latest}"
if [[ "${BETTERSHIFT_VERSION}" != "latest" ]]; then
  BETTERSHIFT_VERSION="v${BETTERSHIFT_VERSION#v}"
fi
if [[ "${BETTERSHIFT_VERSION}" != "latest" && ! "${BETTERSHIFT_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid BetterShift version: ${var_bettershift_version:-} (expect 'latest' or vX.Y.Z)"
  exit 1
fi

# --- Updater ----------------------------------------------------------------
# bettershift-update [latest | vX.Y.Z]: rewrites the pinned image tag in the
# compose file, pulls and recreates the container through the systemd unit,
# and rolls the tag back if the new release never becomes healthy. The
# image entrypoint runs the Drizzle migrations before the server starts, so
# a version bump migrates the SQLite database in place; a timestamped copy
# of the database is taken first and kept for manual recovery.
msg_info "Creating BetterShift Updater"
cat <<'BSUPDATE' >/usr/local/bin/bettershift-update
#!/usr/bin/env bash
# Usage: bettershift-update [latest | vX.Y.Z]
set -euo pipefail

BETTERSHIFT_DIR="${BETTERSHIFT_DIR:-/opt/bettershift}"
COMPOSE_FILE="${BETTERSHIFT_DIR}/docker-compose.yml"
IMAGE_REPO="ghcr.io/pantelx/bettershift"

# Serialize concurrent updater invocations before any compose rewrite:
# two runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (see core/atomicity discipline: unlinking would let a concurrent run
# open a fresh inode and win flock on a different file); process exit
# closes fd 9 and releases the lock.
exec 9>"${BETTERSHIFT_LOCK_FILE:-/var/lock/bettershift-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another bettershift-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" ]] || {
  echo "ERROR: no BetterShift installation found at ${COMPOSE_FILE}" >&2
  exit 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/panteLx/BetterShift/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid BetterShift release tag: ${tag}" >&2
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
  # Rewrite only the bettershift service image line; the tag is validated
  # above (vX.Y.Z), so it carries no regex metacharacters.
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
  echo "BetterShift ${tag} already installed; nothing to do."
  exit 0
fi

backup_file=""
backup_candidate=""
# Set once the running service may have been disturbed (a stop was
# attempted) or the pinned tag changed; only then does rollback
# restart the service. A failed pull leaves the old release serving,
# and restarting it (compose down/up) would interrupt it for nothing.
recovery_needed=0
data_dir="${BETTERSHIFT_DIR}/data"

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image tag to ${previous_tag:-<none>}" >&2
  if [[ -n "${previous_tag}" ]]; then
    compose_set_tag "${previous_tag}" || true
    if [[ "${recovery_needed}" == "1" ]]; then
      systemctl restart bettershift 2>/dev/null || true
    fi
  fi
  if [[ -n "${backup_file}" ]]; then
    echo "Pre-update database backup retained at ${backup_file} for manual recovery." >&2
  elif [[ -n "${backup_candidate}" && -e "${backup_candidate}" ]]; then
    echo "Incomplete pre-update database copy at ${backup_candidate} (not a usable snapshot); retained for inspection." >&2
  fi
}

# Recovery is armed before the service is stopped or any file is
# copied, so a snapshot failure (e.g. disk full) restarts the unchanged
# release instead of leaving it stopped. The lock-failure and earlier
# validation exits above intentionally have no trap: nothing has been
# touched yet.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running service: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "${IMAGE_REPO}:${tag}"

# The entrypoint migrates the SQLite database in place on first start of
# the new image. Snapshot it (stopped, so the copy is consistent) before
# starting the new image; the snapshot is kept for manual recovery,
# never auto-restored (a downgrade cannot read newer schema, and
# auto-restore would silently discard writes accepted by the new
# version). A failed stop aborts before the copy: never snapshot a live
# database. The armed trap restarts the unchanged release.
if [[ -f "${data_dir}/sqlite.db" ]]; then
  # Candidate path only: backup_file is assigned after the copy
  # succeeds, so a failed stop/copy never reports a snapshot that
  # does not (fully) exist. recovery_needed is armed before the stop
  # so stop and snapshot failures still restart the old release.
  backup_candidate="${data_dir}/sqlite.db.pre-update-${previous_tag:-unknown}-$(date +%Y%m%d%H%M%S)"
  recovery_needed=1
  systemctl stop bettershift
  cp -a "${data_dir}/sqlite.db" "${backup_candidate}"
  backup_file="${backup_candidate}"
  echo "Database backup: ${backup_file}"
fi

compose_set_tag "${tag}"
# The pinned tag changed on disk: any failure from here needs the
# rollback restart (covers installs with no database snapshot, where
# no stop was attempted above).
recovery_needed=1
systemctl restart bettershift

# Type=simple + compose: `systemctl restart` returns once the compose
# shim exits, not once Next.js serves. Poll the app's own health endpoint
# on loopback (upstream ships GET /api/health) before declaring success;
# on timeout the EXIT trap rolls the tag back and restarts the old image.
healthy=0
health_tries="${BETTERSHIFT_HEALTH_TRIES:-60}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1:3000/api/health >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: BetterShift ${tag} did not become healthy on port 3000" >&2
  exit 1
fi

trap - EXIT
echo "${tag}" >"${BETTERSHIFT_DIR}/VERSION"
echo "Installed BetterShift ${tag}"
BSUPDATE
chmod +x /usr/local/bin/bettershift-update
msg_ok "Created BetterShift Updater"

msg_info "Installing BetterShift ${BETTERSHIFT_VERSION}"
mkdir -p "${BETTERSHIFT_DIR}/data" "${BETTERSHIFT_DIR}/uploads"

# Resolve the concrete release tag first so the compose file pins it (the
# updater's rollback and no-op detection compare tags, not "latest").
if [[ "${BETTERSHIFT_VERSION}" == "latest" ]]; then
  BETTERSHIFT_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/panteLx/BetterShift/releases/latest | jq -r '.tag_name')"
else
  BETTERSHIFT_TAG="${BETTERSHIFT_VERSION}"
fi
[[ "${BETTERSHIFT_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid BetterShift release tag (got: ${BETTERSHIFT_TAG:-<empty>})"
  exit 1
}

# Upstream's docker-compose.yml verbatim shape (image + named bind mounts +
# env_file), pinned to the resolved tag. The database lives in ./data and
# uploads in ./uploads, exactly as upstream's README documents.
cat >"${BETTERSHIFT_DIR}/docker-compose.yml" <<EOF
services:
  bettershift:
    image: ${BETTERSHIFT_IMAGE}:${BETTERSHIFT_TAG}
    container_name: bettershift
    restart: unless-stopped
    ports:
      - "3000:3000"
    volumes:
      - ./data:/app/data
      - ./uploads:/app/public/uploads
    env_file:
      - .env
EOF
msg_ok "Installed BetterShift ${BETTERSHIFT_TAG}"

msg_info "Creating BetterShift Config"
# BETTER_AUTH_SECRET signs every session; generate a fresh 256-bit secret
# per install (never committed, never reused). Rotating it later logs out
# every user. The file is created under a restrictive umask so it is
# never briefly world-readable, and stays mode 600: compose reads it as
# the env_file, systemd never sees it.
if [[ ! -e "${BETTERSHIFT_DIR}/.env" ]]; then
  BETTER_AUTH_SECRET_VALUE="$(openssl rand -base64 32)"
  [[ "${BETTER_AUTH_SECRET_VALUE}" =~ ^[A-Za-z0-9+/]{40,}={0,2}$ ]] || {
    msg_error "Failed to generate the BetterShift session secret"
    exit 1
  }
  (
    umask 077
    cat <<EOF2 >"${BETTERSHIFT_DIR}/.env"
BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET_VALUE}
BETTER_AUTH_URL=http://${LOCAL_IP}:3000
TZ=${var_bettershift_tz}
AUTH_ENABLED=true
ALLOW_USER_REGISTRATION=true
TELEMETRY_ENABLED=false
TRUSTED_PROXY_HEADER=none
EOF2
  )
  chmod 600 "${BETTERSHIFT_DIR}/.env"
fi
chmod 600 "${BETTERSHIFT_DIR}/.env"
msg_ok "Created BetterShift Config"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/bettershift.service
[Unit]
Description=BetterShift shift management (official Docker image)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${BETTERSHIFT_DIR}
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
systemctl enable -q bettershift
msg_ok "Created Service"

msg_info "Pulling BetterShift ${BETTERSHIFT_TAG}"
$STD docker pull "${BETTERSHIFT_IMAGE}:${BETTERSHIFT_TAG}"
msg_ok "Pulled BetterShift ${BETTERSHIFT_TAG}"

msg_info "Starting BetterShift Service"
systemctl start bettershift || {
  msg_error "BetterShift failed to start; inspect: journalctl -u bettershift -n 100 --no-pager"
  exit 1
}
# Poll the app's own health endpoint on loopback (compose up returns long
# before Next.js serves). Fail the install loudly instead of reporting a
# broken container as success.
health_ready=0
for _ in $(seq 1 60); do
  if curl -fsS --max-time 5 http://127.0.0.1:3000/api/health >/dev/null 2>&1; then
    health_ready=1
    break
  fi
  sleep 2
done
if [[ "${health_ready}" != "1" ]]; then
  msg_error "BetterShift did not answer on http://127.0.0.1:3000/api/health (check: journalctl -u bettershift -n 50)"
  exit 1
fi
printf '%s\n' "${BETTERSHIFT_TAG}" >"${BETTERSHIFT_DIR}/VERSION"
msg_ok "Started BetterShift Service"

motd_ssh
customize
cleanup_lxc
