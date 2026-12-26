#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/appsmithorg/appsmith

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

# Appsmith is published upstream only as the appsmith/appsmith-ce container
# image: a single-container supervisord appliance with embedded MongoDB
# (replica set), embedded PostgreSQL and embedded Redis, fronted by its
# own Caddy. Upstream's deploy/docker/docker-compose.yml is exactly one
# service (appsmith-ce, digest-pinnable here), publishing 8080:80 and
# binding ./stacks to /appsmith-stacks (re-verified 2026-12-15 against
# deploy/docker/docker-compose.yml, deploy/docker/fs/opt/appsmith/
# entrypoint.sh and healthcheck.sh, and the root Dockerfile's
# EXPOSE 80/443 + HEALTHCHECK CMD /opt/appsmith/healthcheck.sh at
# v2.8.1). There is no tap-package variant to consume: one image is the
# whole application, so this installer deploys that service with Docker
# Compose inside the LXC, pinned by version and digest, with the stacks
# directory bound explicitly under /opt/appsmith/stacks and the
# encryption secrets seeded per-install (mode 0600, never committed).
APPSMITH_DIR="/opt/appsmith"
APPSMITH_STACKS="${APPSMITH_DIR}/stacks"
# Pinned to the Appsmith v2.8.1 release (the newest upstream release at
# the time of writing, 2026-12-15; Docker Hub tags carry the leading v,
# unlike the bare GitHub version numbers). APPSMITH_PINNED_DIGEST is the
# multi-arch index digest of appsmith/appsmith-ce:v2.8.1. Re-verify
# against https://hub.docker.com/v2/repositories/appsmith/appsmith-ce/tags/v2.8.1
# (or the registry manifest HEAD for manifests/v2.8.1) before bumping.
APPSMITH_PINNED_TAG="v2.8.1"
APPSMITH_PINNED_DIGEST="sha256:2a15f4f9ade46a3da4882bc92b9c54f50d0899aeeae6e28164c2b3bee47975ce"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# The embedded MongoDB 7.0 in the Appsmith image requires an AVX-capable
# CPU; upstream's entrypoint warns "Appsmith's embedded MongoDB may not
# start" otherwise and points at running an external MongoDB instead.
# This installer deploys the embedded stack only (that is the upstream
# single-container appliance), so a missing AVX flag is a loud warning,
# not a silent failure discovered at first boot.
if [[ -f /proc/cpuinfo ]] && ! grep -qw avx /proc/cpuinfo; then
  msg_warn "No AVX flag found in /proc/cpuinfo: Appsmith's embedded MongoDB 7.0 requires AVX and may not start on this CPU. This installer runs the embedded MongoDB only (upstream's external-MongoDB mode is not bundled here); move the instance to an AVX-capable host or VM if the container fails to become healthy."
fi

# --- Appsmith version pin ----------------------------------------------------
# Empty VAR_APPSMITH_VERSION installs the pinned release above. A version
# may be given with or without the leading v (Docker Hub tags are
# v-prefixed, GitHub release numbers are usually quoted bare); it is
# normalized to the Docker tag form here. Any non-pinned version has its
# digest resolved live at install time and cannot be pre-verified
# against a recorded digest the way the pin is, and says so.
normalize_appsmith_tag() {
  local candidate="$1"
  case "${candidate}" in
  v*) printf '%s\n' "${candidate}" ;;
  *) printf 'v%s\n' "${candidate}" ;;
  esac
}

APPSMITH_VERSION_INPUT="${VAR_APPSMITH_VERSION:-${APPSMITH_PINNED_TAG}}"
if [[ ! "${APPSMITH_VERSION_INPUT}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid VAR_APPSMITH_VERSION: ${APPSMITH_VERSION_INPUT} (expected a release version such as ${APPSMITH_PINNED_TAG}, with or without the leading v)"
  exit 1
fi
APPSMITH_TAG="$(normalize_appsmith_tag "${APPSMITH_VERSION_INPUT}")"

resolve_appsmith_digest() {
  local tag="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:appsmith/appsmith-ce:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/appsmith/appsmith-ce/manifests/${tag}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${APPSMITH_TAG}" == "${APPSMITH_PINNED_TAG}" ]]; then
  APPSMITH_DIGEST="${APPSMITH_PINNED_DIGEST}"
else
  msg_warn "VAR_APPSMITH_VERSION overrides the pinned Appsmith ${APPSMITH_PINNED_TAG}; resolving the ${APPSMITH_TAG} digest live from Docker Hub (no recorded digest exists for it)"
  APPSMITH_DIGEST="$(resolve_appsmith_digest "${APPSMITH_TAG}")" || {
    msg_error "Could not resolve the Docker Hub digest for Appsmith ${APPSMITH_TAG}; refusing to install unpinned"
    exit 1
  }
fi

# --- Encryption secrets --------------------------------------------------------
# Upstream's compose file seeds APPSMITH_ENCRYPTION_PASSWORD and
# APPSMITH_ENCRYPTION_SALT as plain service environment (with placeholder
# values in the repo copy). The image entrypoint snapshots externally
# supplied values before generating anything (pre-define.json) and
# applies them over the docker.env it generates into
# /appsmith-stacks/configuration/docker.env on first boot, so seeded
# values are stable for the life of the installation while the
# entrypoint-generated MongoDB/Redis credentials live in stacks
# docker.env. These two values encrypt every credential Appsmith stores
# for your datasources: they must never change after first boot, or
# those stored credentials become unreadable. Generated here per
# install (openssl rand -hex 32) unless the operator presets
# VAR_APPSMITH_ENCRYPTION_PASSWORD / VAR_APPSMITH_ENCRYPTION_SALT at
# create time; presets are restricted to a printable, whitespace-free
# alphabet so the values survive .env interpolation verbatim. They land
# only in /opt/appsmith/.env (mode 0600) and are never printed.
validate_appsmith_secret() {
  local name="$1" value="$2"
  if [[ ! "${value}" =~ ^[A-Za-z0-9._~+\-]{8,128}$ ]]; then
    msg_error "Invalid ${name}: expected 8-128 characters from [A-Za-z0-9._~+-] (no whitespace or shell/interpolation metacharacters)"
    exit 1
  fi
}

APPSMITH_ENCRYPTION_PASSWORD="${VAR_APPSMITH_ENCRYPTION_PASSWORD:-}"
if [[ -n "${APPSMITH_ENCRYPTION_PASSWORD}" ]]; then
  validate_appsmith_secret "VAR_APPSMITH_ENCRYPTION_PASSWORD" "${APPSMITH_ENCRYPTION_PASSWORD}"
else
  APPSMITH_ENCRYPTION_PASSWORD="$(openssl rand -hex 32)"
fi
APPSMITH_ENCRYPTION_SALT="${VAR_APPSMITH_ENCRYPTION_SALT:-}"
if [[ -n "${APPSMITH_ENCRYPTION_SALT}" ]]; then
  validate_appsmith_secret "VAR_APPSMITH_ENCRYPTION_SALT" "${APPSMITH_ENCRYPTION_SALT}"
else
  APPSMITH_ENCRYPTION_SALT="$(openssl rand -hex 32)"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Appsmith ${APPSMITH_TAG}"

# The stacks bind mount is where the entrypoint initializes everything
# persistent: configuration/docker.env (generated MongoDB/Redis and
# fallback encryption values), data/mongodb (embedded replica set),
# data/postgres and data/redis. The container's entrypoint runs as
# root and creates/chowns what it needs inside it.
install -d -m 0755 "${APPSMITH_DIR}" "${APPSMITH_STACKS}"

# Version pin and the encryption secrets, consumed by Compose
# interpolation (the image pin and the service environment) and moved
# only at the pin lines by the update path (appsmith-update). The
# encryption password/salt are secrets, so this file is mode 0600
# root:root, written via a mode-0600 mktemp file and renamed into
# place. Never commit it, never change the two secret lines after
# first boot (see the encryption-secrets comment above).
env_tmp="$(mktemp "${APPSMITH_DIR}/.env.tmp.XXXXXXXX")" || {
  msg_error "Could not create a temporary file in ${APPSMITH_DIR}"
  exit 1
}
{
  printf 'APPSMITH_VERSION=%s\n' "${APPSMITH_TAG}"
  printf 'APPSMITH_DIGEST=%s\n' "${APPSMITH_DIGEST}"
  printf 'APPSMITH_ENCRYPTION_PASSWORD=%s\n' "${APPSMITH_ENCRYPTION_PASSWORD}"
  printf 'APPSMITH_ENCRYPTION_SALT=%s\n' "${APPSMITH_ENCRYPTION_SALT}"
} >"${env_tmp}"
chmod 0600 "${env_tmp}"
mv "${env_tmp}" "${APPSMITH_DIR}/.env"

# Upstream's single service verbatim from deploy/docker/docker-compose.yml
# (8080:80 publish, ./stacks:/appsmith-stacks volume, the two encryption
# environment variables) with the floating :release tag and placeholder
# secrets replaced by the .env pin and the per-install generated values,
# a restart policy, and an explicit healthcheck: the image already
# defines HEALTHCHECK CMD /opt/appsmith/healthcheck.sh but with a 45s
# start period, which first boot (embedded MongoDB replica-set and
# PostgreSQL initialization, then the Java backend) routinely exceeds,
# so the start period is widened here for an honest health state.
# Publishing 443 directly (or 80:80) is the documented alternative in
# upstream's deploy/docker/README.md; the default stays upstream's
# compose contract, 8080:80, with TLS expected from a reverse proxy in
# front of it.
cat >"${APPSMITH_DIR}/docker-compose.yml" <<'EOF'
services:
  appsmith:
    image: appsmith/appsmith-ce:${APPSMITH_VERSION}@${APPSMITH_DIGEST}
    container_name: appsmith
    restart: unless-stopped
    ports:
      - "8080:80"
    environment:
      APPSMITH_ENCRYPTION_PASSWORD: ${APPSMITH_ENCRYPTION_PASSWORD:?APPSMITH_ENCRYPTION_PASSWORD must be set in /opt/appsmith/.env}
      APPSMITH_ENCRYPTION_SALT: ${APPSMITH_ENCRYPTION_SALT:?APPSMITH_ENCRYPTION_SALT must be set in /opt/appsmith/.env}
    volumes:
      - /opt/appsmith/stacks:/appsmith-stacks
    healthcheck:
      test: ["CMD", "/opt/appsmith/healthcheck.sh"]
      interval: 15s
      timeout: 15s
      retries: 20
      start_period: 120s
EOF
chmod 0644 "${APPSMITH_DIR}/docker-compose.yml"
msg_ok "Installed Appsmith ${APPSMITH_TAG} configuration"

msg_info "Creating Appsmith Updater"
# appsmith-update is the one path install and /usr/bin/update share: it
# resolves the target Appsmith release and its Docker Hub digest, pulls
# the new image BEFORE stopping or recreating the running stack
# (restoring the previous pin untouched if the pull fails), moves only
# the APPSMITH_VERSION/APPSMITH_DIGEST pin in /opt/appsmith/.env,
# restarts the container and gates on Appsmith's own in-container
# healthcheck (/opt/appsmith/healthcheck.sh: supervisor editor/rts/
# backend RUNNING plus the editor and /api/v1/health probes). The
# stacks volume and the encryption secret lines are never rewritten.
# If the new release already booted and then fails readiness,
# migrations (or the embedded MongoDB 7.0 featureCompatibilityVersion
# floor) may have run: the updater restores the old pin and stops the
# stack, but starting the old release against that stacks data is the
# operator's call after restoring /opt/appsmith/stacks from a
# pre-update backup — never an automatic downgrade onto migrated data.
cat <<'EOF' >/usr/local/bin/appsmith-update
#!/usr/bin/env bash
# Usage: appsmith-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
compose_file="/opt/appsmith/docker-compose.yml"
env_file="/opt/appsmith/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Appsmith Compose installation found under /opt/appsmith" >&2
  exit 1
}
current="$(sed -n 's/^APPSMITH_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Appsmith version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p appsmith --project-directory /opt/appsmith -f "${compose_file}" "$@"
}

appsmith_healthy() {
  # timeout(1) can only exec a program, not the compose() shell
  # function above (that fails with exit 127), so spell the docker
  # compose invocation out here like the install-time probe does.
  timeout 30 docker compose -p appsmith --project-directory /opt/appsmith -f "${compose_file}" exec -T appsmith /opt/appsmith/healthcheck.sh >/dev/null 2>&1
}

stop_stack() {
  # Stop the Compose containers explicitly and independently of the
  # unit stop. systemctl stop appsmith succeeds as a no-op when the
  # unit is inactive, so chaining systemctl stop with compose stop
  # via || would never stop containers started outside systemd (as
  # an earlier updater path did with a bare compose up -d). Run the
  # Compose stop first, then the unit stop (whose ExecStop tears the
  # project down), and only report success when both succeeded.
  local compose_stopped=0 unit_stopped=0
  if compose stop >/dev/null 2>&1; then
    compose_stopped=1
  fi
  if systemctl stop appsmith >/dev/null 2>&1; then
    unit_stopped=1
  fi
  [[ "${compose_stopped}" == 1 && "${unit_stopped}" == 1 ]]
}

wait_for_ready() {
  local deadline
  deadline="$(($(date +%s) + 900))"
  while (($(date +%s) < deadline)); do
    if appsmith_healthy; then
      return 0
    fi
    sleep 10
  done
  return 1
}

version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  # Resolve through the official GitHub API first. If that call fails
  # outright (network error, or the unauthenticated API rate limit
  # tripped on a shared egress IP), fall back to the
  # releases/latest redirect, which needs no API quota: answer the
  # HEAD request and read the tag out of its Location header. Both
  # probes are guarded so a failed resolution stays a reported,
  # handled failure below instead of a silent set -e exit from the
  # unassigned command substitution. When neither probe yields a
  # release, the run is a no-op success on the installed pin rather
  # than a failed update: nothing has been touched yet, and the
  # installed release keeps serving.
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/appsmithorg/appsmith/releases/latest |
    jq -r '.tag_name // empty' 2>/dev/null)" || version=""
  if [[ ! "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    version="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/appsmithorg/appsmith/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 |
      sed -E 's|.*/tag/([^[:space:]]+).*|\1|' | tr -d '\r')" || version=""
  fi
  if [[ ! "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Could not resolve the latest Appsmith release; leaving ${current} unchanged"
    exit 0
  fi
else
  case "${version}" in
    v*) : ;;
    *) version="v${version}" ;;
  esac
fi
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve an Appsmith release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path restores the old pin, so this is normally only
  # the "already up to date" case). A deliberately stopped service
  # (inactive and not failed) must stay stopped, so only an
  # active-but-unhealthy stack is restarted once here. An
  # inactive-but-failed service is not deliberately stopped: a
  # previous attempt left this pin installed without a running stack,
  # so restart it once instead of reporting success for a stack that
  # is not running.
  if systemctl is-active --quiet appsmith 2>/dev/null && ! appsmith_healthy; then
    echo "Appsmith ${version} is installed but not healthy; restarting once"
    systemctl restart appsmith || {
      echo "ERROR: restarting the appsmith service failed; see journalctl -u appsmith" >&2
      exit 1
    }
    wait_for_ready || {
      echo "ERROR: Appsmith ${version} did not become healthy after restart; see journalctl -u appsmith" >&2
      exit 1
    }
    echo "Appsmith ${version} is already installed and healthy"
  elif systemctl is-active --quiet appsmith 2>/dev/null; then
    echo "Appsmith ${version} is already installed and healthy"
  elif systemctl is-failed --quiet appsmith 2>/dev/null; then
    echo "Appsmith ${version} is installed but the service is in a failed state; restarting once"
    systemctl restart appsmith || {
      echo "ERROR: restarting the appsmith service failed; see journalctl -u appsmith" >&2
      exit 1
    }
    wait_for_ready || {
      echo "ERROR: Appsmith ${version} did not become healthy after restart; see journalctl -u appsmith" >&2
      exit 1
    }
    echo "Appsmith ${version} is already installed and healthy"
  else
    echo "Appsmith ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Appsmith upgrades are forward-only (database migrations plus the
# embedded MongoDB featureCompatibilityVersion floor): never move to
# an older tag than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Appsmith ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new image digest before touching the running stack;
# anything unparsable fails closed and leaves the installed version
# running.
token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 60 \
  'https://auth.docker.io/token?service=registry.docker.io&scope=repository:appsmith/appsmith-ce:pull' |
  jq -r '.token // empty' 2>/dev/null)" || token=""
if [[ -z "${token}" ]]; then
  echo "ERROR: could not obtain a Docker Hub pull token; leaving ${current} unchanged" >&2
  exit 1
fi
digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 60 \
  -H "Authorization: Bearer ${token}" \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/appsmith/appsmith-ce/manifests/${version}" |
  grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || digest=""
[[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not read a valid Docker Hub digest for Appsmith ${version}; leaving ${current} unchanged" >&2
  exit 1
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Appsmith ${current} pin in ${env_file}" >&2
}

echo "Updating Appsmith ${current} -> ${version}"
sed -i -E "s|^APPSMITH_VERSION=.*|APPSMITH_VERSION=${version}|; s|^APPSMITH_DIGEST=.*|APPSMITH_DIGEST=${digest}|" \
  "${env_file}"
grep -qxF "APPSMITH_VERSION=${version}" "${env_file}" &&
  grep -qxF "APPSMITH_DIGEST=${digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

# Pull before stop: the running stack is still serving ${current} here,
# so a pull failure restores the pin and changes nothing else.
if ! compose pull; then
  restore_pin
  echo "ERROR: pulling Appsmith ${version} failed; the running ${current} stack is untouched" >&2
  exit 1
fi

# Preserve deliberate stoppage across the upgrade: only a stack that
# was active (or in a failed state, which is not a deliberate stop —
# see the same-version branch above) is restarted and gated on
# readiness here. A deliberately stopped stack gets the new pin and
# image only and stays stopped until the operator starts it, exactly
# like the same-version case.
start_after_update=0
if systemctl is-active --quiet appsmith 2>/dev/null || systemctl is-failed --quiet appsmith 2>/dev/null; then
  start_after_update=1
fi

if [[ "${start_after_update}" == 1 ]] && ! systemctl restart appsmith; then
  # The pin already points at the new release; restore the old one
  # so a retry of this target re-enters the upgrade path instead of
  # stranding the target pin on a service that never started. This
  # branch is only reached when start_after_update is 1, so the
  # restart failure is the sole reason control is here.
  stop_note="the stack was stopped"
  if ! stop_stack; then
    stop_note="stopping the stack failed (the new release may still be running)"
  fi
  restore_pin
  echo "ERROR: restarting the appsmith service on ${version} failed; ${stop_note} and the ${current} pin restored in ${env_file}; see journalctl -u appsmith" >&2
  exit 1
fi
if [[ "${start_after_update}" == 1 ]]; then
  if ! wait_for_ready; then
    # The new release booted far enough to be restarted but never became
    # healthy. Stop it so it cannot keep writing (Compose containers
    # explicitly, independently of the unit stop — see stop_stack),
    # restore the old pin, and leave the downgrade decision to the
    # operator: its migrations (and the embedded MongoDB 7.0 FCV floor)
    # may already have run, in which case the previous release cannot
    # read the stacks data. Only claim the stack was stopped when the
    # cleanup actually succeeded.
    stop_note="the stack was stopped and the ${current} pin restored in ${env_file}"
    if ! stop_stack; then
      stop_note="stopping the stack failed (the new release may still be running) and the ${current} pin was restored in ${env_file}; stop the stack manually with: docker compose -f ${compose_file} stop"
    fi
    restore_pin
    echo "ERROR: Appsmith ${version} did not become healthy; ${stop_note}. Do NOT start ${current} against the current /opt/appsmith/stacks until you have checked the logs (docker compose -f ${compose_file} logs): if ${version} already migrated the data, restore /opt/appsmith/stacks and ${env_file} from your pre-update backup first." >&2
    exit 1
  fi
else
  echo "Appsmith ${version} pin updated; the service was stopped before the update and remains stopped"
fi
echo "Updated Appsmith to ${version}"
EOF
chmod +x /usr/local/bin/appsmith-update
msg_ok "Created Appsmith Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/appsmith.service <<'EOF'
[Unit]
Description=Appsmith low-code platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/appsmith
ExecStart=/usr/bin/docker compose -p appsmith up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p appsmith down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Appsmith Docker Image"
cd "${APPSMITH_DIR}" || exit 1
$STD docker compose -p appsmith pull
msg_ok "Pulled Appsmith Docker Image"

msg_info "Starting Appsmith Service"
$STD systemctl enable --now appsmith
msg_ok "Started Appsmith Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. First boot is not
# quick: the entrypoint initializes the embedded MongoDB replica set
# and PostgreSQL, then supervisord brings the Java backend up. Wait
# (bounded by an overall deadline, each probe by its own timeout)
# until Appsmith's own in-container healthcheck passes — supervisor
# editor/rts/backend RUNNING plus the editor page and
# /api/v1/health answering inside the container — before claiming
# success. A bare HTTP 200 on the published port is not enough: the
# entrypoint's Caddy serves a loading page long before the backend
# is ready.
msg_info "Waiting for Appsmith to become healthy (first boot initializes the embedded databases)"
appsmith_ready=0
deadline=$(($(date +%s) + 900))
while (($(date +%s) < deadline)); do
  if timeout 30 docker compose -p appsmith --project-directory "${APPSMITH_DIR}" exec -T appsmith /opt/appsmith/healthcheck.sh >/dev/null 2>&1; then
    appsmith_ready=1
    break
  fi
  sleep 10
done
if [[ "${appsmith_ready}" != "1" ]]; then
  msg_error "Appsmith did not become healthy (check: journalctl -u appsmith -n 50; docker compose -p appsmith logs)"
  exit 1
fi
msg_ok "Appsmith is healthy"

msg_info "Next step: open the web UI and create the first account (the first signup becomes the workspace administrator); put a TLS reverse proxy (80/443) in front of port 8080 before exposing Appsmith beyond a trusted network"

motd_ssh
customize
cleanup_lxc
