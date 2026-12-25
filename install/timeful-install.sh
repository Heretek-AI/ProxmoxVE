#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/schej-it/timeful | Site: https://timeful.app

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3)

# Upstream publishes no release assets, tags or container images; its
# documented production path (DEPLOYMENT.md) is Docker Compose built
# from source: MongoDB 7, a Vue 2 frontend build copied into a shared
# volume, and the Go server on port 3002 serving both the API and the
# frontend dist. The install is therefore pinned to an exact upstream
# commit, fetched with git and verified by rev-parse before anything
# from it is built; /usr/bin/update re-resolves main the same way.
TIMEFUL_COMMIT="743f3c6f1e29d068f29fc8417479f6278478abcd"
TIMEFUL_REPO="https://github.com/schej-it/timeful.git"
TIMEFUL_DIR="/opt/timeful"
TIMEFUL_ENV_FILE="${TIMEFUL_DIR}/server/.env"
TIMEFUL_MARKER="${TIMEFUL_DIR}/.timeful-commit"
TIMEFUL_PORT="3002"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  tar
msg_ok "Installed Dependencies"

# Docker Engine + Compose plugin from the distribution repository (core
# helper). Upstream's deployment is Docker Compose, so the stack runs
# in containers inside this LXC; the unprivileged container receives
# nesting from the core container builder by default.
msg_info "Installing Docker"
setup_docker || {
  msg_error "Docker installation failed!"
  exit 1
}
$STD systemctl enable --now docker || {
  msg_error "Failed to enable Docker!"
  exit 1
}
msg_ok "Installed Docker"

# Fetch and verify the pinned upstream source before building anything:
# a failed fetch or commit mismatch aborts the install outright.
TIMEFUL_TMP="$(mktemp -d)"
# Chain the temp cleanup with core's on_exit instead of replacing its
# trap: on_exit must run last, with $? primed to the captured code
# (cf. ct/humhub.sh).
tm_install_cleanup() {
  local ec=$?
  set +e
  rm -rf "$TIMEFUL_TMP"
  (exit "$ec")
  on_exit
}
trap tm_install_cleanup EXIT
mkdir -p "$TIMEFUL_TMP/src"
msg_info "Downloading Timeful ${TIMEFUL_COMMIT}"
if ! (
  cd "$TIMEFUL_TMP/src" || exit 1
  git init -q .
  git remote add origin "$TIMEFUL_REPO"
  git fetch -q --depth 1 origin "$TIMEFUL_COMMIT"
  git checkout -q FETCH_HEAD
); then
  msg_error "Download of the Timeful source failed!"
  exit 1
fi
CLONED_COMMIT="$(git -C "$TIMEFUL_TMP/src" rev-parse HEAD)"
if [[ "${CLONED_COMMIT}" != "${TIMEFUL_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned Timeful commit ${TIMEFUL_COMMIT}!"
  exit 1
fi
for required in compose.yaml server/Dockerfile frontend/Dockerfile server/.env.template; do
  if [[ ! -f "${TIMEFUL_TMP}/src/${required}" ]]; then
    msg_error "Pinned Timeful source is missing ${required}!"
    exit 1
  fi
done
msg_ok "Downloaded Timeful ${TIMEFUL_COMMIT}"

# Stage the verified tree into place. Upstream binds the server to
# 127.0.0.1:3002 behind a host Caddy; inside this container there is
# no host proxy, so the port is published on all interfaces instead
# (front it with TLS at your own reverse proxy). The guard fails the
# install if upstream's compose port line ever stops matching.
msg_info "Installing Timeful Source"
mkdir -p "$TIMEFUL_DIR"
cp -a "${TIMEFUL_TMP}/src/." "$TIMEFUL_DIR/" || {
  msg_error "Failed to stage the Timeful source!"
  exit 1
}
rm -rf "${TIMEFUL_DIR}/.git"
if ! grep -q '"127.0.0.1:3002:3002"' "${TIMEFUL_DIR}/compose.yaml"; then
  msg_error "Upstream compose.yaml no longer binds 127.0.0.1:3002:3002; refusing to guess the port mapping!"
  exit 1
fi
sed -i 's|"127.0.0.1:3002:3002"|"3002:3002"|' "${TIMEFUL_DIR}/compose.yaml"
grep -q '"3002:3002"' "${TIMEFUL_DIR}/compose.yaml" || {
  msg_error "Failed to publish Timeful on port ${TIMEFUL_PORT}!"
  exit 1
}
msg_ok "Installed Timeful Source"

# Server configuration: SESSION_SECRET (>= 32 chars; the server refuses
# to start without it) and ENCRYPTION_KEY (exactly 32 bytes for
# AES-256) are generated here, guest-locally, into the mode-600 env
# file and never printed. Google/Microsoft OAuth credentials are left
# empty unless preset through var_timeful_*; without them the poll
# pages still work but calendar sign-in does not (see catalogue notes).
msg_info "Configuring Timeful"
TM_ENCRYPTION_KEY="$(openssl rand -hex 16)"
TM_SESSION_SECRET="$(openssl rand -hex 32)"
for secret in "$TM_ENCRYPTION_KEY" "$TM_SESSION_SECRET"; do
  if [[ ! "$secret" =~ ^[0-9a-f]+$ ]]; then
    msg_error "Failed to generate Timeful secrets!"
    exit 1
  fi
done
cat >"$TIMEFUL_ENV_FILE" <<EOF
# Timeful server configuration (generated at install; mode 600).
# Google OAuth is required for calendar integration: create a "web
# application" OAuth client in Google Cloud Console (Google Calendar
# API, People API, Admin SDK API enabled) with the redirect URI
# <host>:${TIMEFUL_PORT}/api/auth/callback, then fill in:
CLIENT_ID=${var_timeful_google_client_id:-}
CLIENT_SECRET=${var_timeful_google_client_secret:-}
MICROSOFT_CLIENT_ID=${var_timeful_microsoft_client_id:-}
MICROSOFT_CLIENT_SECRET=${var_timeful_microsoft_client_secret:-}
# AES-256 key (32 bytes, hex) protecting stored credentials:
ENCRYPTION_KEY=${TM_ENCRYPTION_KEY}
# Session cookie secret (>= 32 chars):
SESSION_SECRET=${TM_SESSION_SECRET}
EOF
unset TM_ENCRYPTION_KEY TM_SESSION_SECRET
chmod 600 "$TIMEFUL_ENV_FILE"
msg_ok "Configured Timeful"

# Host-side updater used by /usr/bin/update (ct/timeful.sh). It
# resolves upstream's current main commit via the GitHub API and
# fetches + verifies that source BEFORE stopping anything; only then
# does it back up server/.env and a MongoDB archive, stop the stack,
# swap the source (keeping .env and the Docker volumes), rebuild and
# probe. Any failure after the stop restores the previous source and
# restarts the service via the EXIT trap.
msg_info "Installing Timeful Updater"
cat >/usr/local/bin/timeful-update <<'EOF'
#!/usr/bin/env bash
# Timeful updater: delegated to by ct/timeful.sh via /usr/bin/update.

TM_DIR="/opt/timeful"
TM_ENV_FILE="${TM_DIR}/server/.env"
TM_MARKER="${TM_DIR}/.timeful-commit"
TM_PORT="3002"
TM_REPO="https://github.com/schej-it/timeful.git"
TM_CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3)
TM_UPDATE_TMP=""

tm_update_cleanup_tmp() {
  local ec=$?
  set +e
  if [[ -n "${TM_UPDATE_TMP}" && -d "${TM_UPDATE_TMP}" ]]; then
    rm -rf "$TM_UPDATE_TMP"
  fi
  if [[ "$ec" -ne 0 && "${_tm_updater_stopped:-0}" == "1" ]]; then
    systemctl start timeful >/dev/null 2>&1 || true
  fi
  exit "$ec"
}
_tm_updater_stopped=0
trap tm_update_cleanup_tmp EXIT

if [[ ! -f "${TM_ENV_FILE}" || ! -f "${TM_DIR}/compose.yaml" ]]; then
  echo "No Timeful installation found!" >&2
  exit 1
fi
if [[ ! -f "${TM_MARKER}" ]]; then
  echo "Timeful install marker ${TM_MARKER} is missing; refusing to guess the current version!" >&2
  exit 1
fi
TM_CURRENT="$(cat "${TM_MARKER}")"

# Resolve upstream's current main commit (HTTPS only).
TM_LATEST_JSON="$(curl -fsSL "${TM_CURL_HTTPS_OPTS[@]}" "https://api.github.com/repos/schej-it/timeful/commits/main")" || {
  echo "Failed to resolve the latest Timeful commit!" >&2
  exit 1
}
TM_LATEST="$(printf '%s' "$TM_LATEST_JSON" | jq -r '.sha // empty')"
if [[ ! "${TM_LATEST}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Could not resolve a valid latest Timeful commit!" >&2
  exit 1
fi
if [[ "${TM_LATEST}" == "${TM_CURRENT}" ]]; then
  echo "Timeful is already at ${TM_LATEST}."
  exit 0
fi

# Fetch and verify the new source BEFORE stopping anything.
TM_UPDATE_TMP="$(mktemp -d)"
mkdir -p "${TM_UPDATE_TMP}/src" "${TM_UPDATE_TMP}/backup"
if ! (
  cd "${TM_UPDATE_TMP}/src" || exit 1
  git init -q .
  git remote add origin "$TM_REPO"
  git fetch -q --depth 1 origin "$TM_LATEST"
  git checkout -q FETCH_HEAD
); then
  echo "Download of Timeful ${TM_LATEST} failed!" >&2
  exit 1
fi
CLONED_COMMIT="$(git -C "${TM_UPDATE_TMP}/src" rev-parse HEAD)"
if [[ "${CLONED_COMMIT}" != "${TM_LATEST}" ]]; then
  echo "Cloned commit ${CLONED_COMMIT} does not match resolved Timeful commit ${TM_LATEST}!" >&2
  exit 1
fi
for required in compose.yaml server/Dockerfile frontend/Dockerfile server/.env.template; do
  if [[ ! -f "${TM_UPDATE_TMP}/src/${required}" ]]; then
    echo "New Timeful source is missing ${required}!" >&2
    exit 1
  fi
done
if ! grep -q '"127.0.0.1:3002:3002"' "${TM_UPDATE_TMP}/src/compose.yaml"; then
  echo "New compose.yaml no longer binds 127.0.0.1:3002:3002; refusing to guess the port mapping!" >&2
  exit 1
fi
sed -i 's|"127.0.0.1:3002:3002"|"3002:3002"|' "${TM_UPDATE_TMP}/src/compose.yaml"

# Back up the env file and a MongoDB archive while the stack is still
# up; a failed backup aborts before anything is stopped. The Docker
# volumes (mongo_data) are untouched by the source swap.
cp "${TM_ENV_FILE}" "${TM_UPDATE_TMP}/backup/.env" || {
  echo "Failed to back up ${TM_ENV_FILE}!" >&2
  exit 1
}
if ! docker compose --project-directory "$TM_DIR" -f "${TM_DIR}/compose.yaml" exec -T mongo mongodump --db=schej-it --archive >"${TM_UPDATE_TMP}/backup/mongo.archive" 2>/dev/null; then
  echo "MongoDB backup failed; aborting update before stopping anything!" >&2
  exit 1
fi
# Snapshot the live source (minus .git) for rollback.
mkdir -p "${TM_UPDATE_TMP}/rollback"
cp -a "${TM_DIR}/server" "${TM_DIR}/frontend" "${TM_DIR}/compose.yaml" "${TM_UPDATE_TMP}/rollback/" || {
  echo "Failed to snapshot the current Timeful source!" >&2
  exit 1
}

tm_compose() {
  docker compose --project-directory "$TM_DIR" -f "${TM_DIR}/compose.yaml" "$@"
}

tm_probe() {
  local _
  for _ in $(seq 1 45); do
    if curl -fsS --max-time 3 --connect-timeout 2 "http://127.0.0.1:${TM_PORT}/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Stop only now that the replacement is fetched, verified and backed up.
if ! systemctl stop timeful; then
  echo "Failed to stop the timeful service; aborting update!" >&2
  exit 1
fi
_tm_updater_stopped=1
tm_compose down >/dev/null 2>&1 || true

# Swap the source, keeping the backed-up env file (mode 600).
rm -rf "${TM_DIR}/server" "${TM_DIR}/frontend" "${TM_DIR}/compose.yaml"
cp -a "${TM_UPDATE_TMP}/src/server" "${TM_UPDATE_TMP}/src/frontend" "${TM_UPDATE_TMP}/src/compose.yaml" "$TM_DIR/" || {
  echo "Failed to stage the new Timeful source!" >&2
  exit 1
}
cp "${TM_UPDATE_TMP}/backup/.env" "${TM_ENV_FILE}"
chmod 600 "${TM_ENV_FILE}"

if ! tm_compose up -d --build; then
  echo "Building/starting the new Timeful stack failed; rolling back!" >&2
  rm -rf "${TM_DIR}/server" "${TM_DIR}/frontend" "${TM_DIR}/compose.yaml"
  cp -a "${TM_UPDATE_TMP}/rollback/server" "${TM_UPDATE_TMP}/rollback/frontend" "${TM_UPDATE_TMP}/rollback/compose.yaml" "$TM_DIR/"
  cp "${TM_UPDATE_TMP}/backup/.env" "${TM_ENV_FILE}"
  chmod 600 "${TM_ENV_FILE}"
  tm_compose up -d --build >/dev/null 2>&1 || true
  exit 1
fi

if ! tm_probe; then
  tm_compose restart server >/dev/null 2>&1 || true
fi
if ! tm_probe; then
  echo "Timeful did not answer on port ${TM_PORT} after the update; rolling back!" >&2
  tm_compose down >/dev/null 2>&1 || true
  rm -rf "${TM_DIR}/server" "${TM_DIR}/frontend" "${TM_DIR}/compose.yaml"
  cp -a "${TM_UPDATE_TMP}/rollback/server" "${TM_UPDATE_TMP}/rollback/frontend" "${TM_UPDATE_TMP}/rollback/compose.yaml" "$TM_DIR/"
  cp "${TM_UPDATE_TMP}/backup/.env" "${TM_ENV_FILE}"
  chmod 600 "${TM_ENV_FILE}"
  tm_compose up -d >/dev/null 2>&1 || true
  exit 1
fi

# Completion marker: written only after the new stack answers, so a
# failed update is retried instead of being seen as current.
printf '%s\n' "${TM_LATEST}" >"${TM_MARKER}"
_tm_updater_stopped=0
echo "Timeful updated to ${TM_LATEST}."
EOF
chmod 0755 /usr/local/bin/timeful-update
bash -n /usr/local/bin/timeful-update || {
  msg_error "Timeful updater failed its syntax check!"
  exit 1
}
msg_ok "Installed Timeful Updater"

msg_info "Creating Timeful Service"
cat <<EOF >/etc/systemd/system/timeful.service
[Unit]
Description=Timeful (Docker Compose stack)
After=docker.service network-online.target
Wants=docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${TIMEFUL_DIR}
ExecStart=/usr/bin/docker compose --project-directory ${TIMEFUL_DIR} -f ${TIMEFUL_DIR}/compose.yaml up -d
ExecStop=/usr/bin/docker compose --project-directory ${TIMEFUL_DIR} -f ${TIMEFUL_DIR}/compose.yaml down
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Service"

msg_info "Building and Starting Timeful (Patience)"
if ! (cd "$TIMEFUL_DIR" && docker compose up -d --build); then
  msg_error "Building/starting the Timeful stack failed!"
  exit 1
fi
$STD systemctl enable -q timeful
msg_ok "Started Timeful"

# Bounded verification probe: upstream has no /api/health route (its
# compose healthcheck only passes via the SPA catch-all), so probe
# the served frontend at / with capped attempts. If the server raced
# the frontend volume copy on first boot, restart it once and probe
# again. The completion marker is written only after a verified
# answer, so update_script never treats a dead stack as installed.
msg_info "Verifying Timeful"
tm_verify_ok=0
for _ in $(seq 1 45); do
  if curl -fsS --max-time 3 --connect-timeout 2 "http://127.0.0.1:${TIMEFUL_PORT}/" >/dev/null 2>&1; then
    tm_verify_ok=1
    break
  fi
  sleep 2
done
if [[ "${tm_verify_ok}" != "1" ]]; then
  (cd "$TIMEFUL_DIR" && docker compose restart server >/dev/null 2>&1 || true)
  for _ in $(seq 1 45); do
    if curl -fsS --max-time 3 --connect-timeout 2 "http://127.0.0.1:${TIMEFUL_PORT}/" >/dev/null 2>&1; then
      tm_verify_ok=1
      break
    fi
    sleep 2
  done
fi
if [[ "${tm_verify_ok}" != "1" ]]; then
  msg_error "Timeful did not answer on port ${TIMEFUL_PORT}!"
  exit 1
fi
printf '%s\n' "${TIMEFUL_COMMIT}" >"$TIMEFUL_MARKER"
msg_ok "Verified Timeful"

motd_ssh
customize
cleanup_lxc
