#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Memtly/Memtly.Community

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

# Memtly (the product requested as "WeedingShare"/WeddingShare in
# Heretek-AI/ProxmoxVE issue 331; upstream rebranded WeddingShare to
# Memtly and warns Memtly is not directly upgradable from WeddingShare
# data, and the last WeddingShare release 1.8.2 is a dead line) is an
# ASP.NET Core photo/video sharing site for events: guests open a
# gallery link or QR code, view uploads, and upload their own pictures
# and videos, with an admin review panel and audit logs. Upstream's
# supported production distribution is the official memtly/memtly
# Docker image on Docker Hub: upstream ships no native Linux binary,
# apt/pip/npm/cargo/go package, or buildable standalone source tarball
# (the published GitHub source excludes the private Memtly.Core
# submodule that holds the application code and cannot build on its
# own), so this installer runs the official image natively inside the
# LXC - Docker Engine is installed from Docker's official apt
# repository (setup_docker) inside the container and upstream's
# single-container SQLite Compose variant is deployed from /opt/memtly.
# No third-party package tap or host Docker socket is involved. The
# compose file embedded below is upstream's SQLite variant with only
# these adaptations:
#   1. the image is pinned by tag AND digest (upstream leaves
#      memtly/memtly:latest floating); the tag/digest take their
#      values from .env so the updater can bump and roll back the
#      pin without editing the compose file;
#   2. the host publish binds loopback only by default
#      (127.0.0.1:5000, generated as MEMTLY_PUBLISH in .env) instead
#      of upstream's all-interfaces host port. The container itself
#      still listens on all interfaces port 5000 inside the Docker
#      network namespace - upstream hardcodes that listen address
#      in Program.cs and it verifiably ignores both the
#      ASPNETCORE_URLS environment variable and the --urls flag, so
#      there is no upstream knob to change it - but the only host
#      port published is 5000, and by default only this container's
#      loopback can reach it. Front it with a TLS reverse proxy on
#      this host (or an SSH tunnel) for browser access; set
#      MEMTLY_PUBLISH=5000 in .env and restart the memtly service
#      only if you deliberately want direct LAN access over plain
#      HTTP, behind a TLS terminator for untrusted networks;
#   3. every secret upstream's sample Compose sets to a well-known
#      placeholder (ACCOUNT_ADMIN_PASSWORD, ENCRYPTION_KEY,
#      ENCRYPTION_SALT) is generated per install (openssl rand -hex)
#      into /opt/memtly/.env (mode 0600, never committed, never
#      printed by this installer) instead of shipping the known
#      defaults. The seeded admin password is therefore known only
#      to whoever can read that root-only file; change it in the app
#      after first login. Upstream imports env settings only at
#      initial boot, so these values must be right the first time -
#      an existing .env is preserved verbatim on reinstall;
#   4. state lives in the four named volumes the upstream SQLite
#      variant defines (config, thumbnails, uploads,
#      custom_resources; Compose prefixes them with the project
#      name, giving memtly_config etc.). The SQLite database
#      (config/memtly.db) is in memtly_config. Upstream's MariaDB
#      Compose variant is the scale-out alternative and is not
#      deployed here.
# Docker runs inside this unprivileged LXC (nesting/keyctl are
# enabled by ct/memtly.sh); no host Docker socket is passed through.
MEMTLY_DIR="/opt/memtly"

# Pinned to Memtly 1.0.7.7 (the newest upstream release at the time
# of writing; the Docker Hub manifest-list digest below was resolved
# live from the registry on 2026-12-16 for memtly/memtly:1.0.7.7).
# Re-verify before bumping: the digest is the Docker-Content-Digest
# of the multi-arch manifest list for that tag.
MEMTLY_VERSION="1.0.7.7"
MEMTLY_PINNED_DIGEST="sha256:e63d5ee89e3a4574a738011ed4fdb3cceae7a7518a6aa8e3b723d41dd4e8d0e8"

# Bounded probe: GET / on the published host port must answer HTTP
# 2xx, 3xx or 401 (Memtly may redirect to https or challenge for auth
# depending on configuration) before success is claimed. The probe
# target is derived from MEMTLY_PUBLISH in /opt/memtly/.env (set by
# the operator or defaulted to loopback) so a deliberate LAN publish
# is probed on the interface it actually bound.
memtly_probe_url() {
  local publish="${MEMTLY_PUBLISH:-}" hostport host port
  if [[ -z "${publish}" && -f "${MEMTLY_DIR}/.env" ]]; then
    publish="$(grep -E '^[[:space:]]*MEMTLY_PUBLISH=' "${MEMTLY_DIR}/.env" | head -n 1 | cut -d= -f2- | tr -d '[:space:]"' || true)"
  fi
  hostport="${publish:-127.0.0.1:5000}"
  host="${hostport%:*}"
  port="${hostport##*:}"
  [[ "${hostport}" == *":"* ]] || { host="127.0.0.1"; port="${hostport}"; }
  [[ "${port}" =~ ^[0-9]+$ ]] || port="5000"
  case "${host}" in
  0.0.0.0 | "::" | "") host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s://%s:%s/' "http" "${host}" "${port}"
}
memtly_wait_for_ready() {
  local deadline=$((SECONDS + 600)) code probe_url
  probe_url="$(memtly_probe_url)"
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${probe_url}" 2>/dev/null || true)"
    case "${code}" in
    2* | 3* | 401) return 0 ;;
    *) ;;
    esac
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

# --- Memtly version input ----------------------------------------------------
# var_memtly_version is exported by ct/memtly.sh so it reaches this
# script through lxc-attach. The initial install always installs
# the pinned release above (its digest is recorded here and
# verified); a non-empty var_memtly_version is honoured later by
# /usr/bin/update (memtly-update resolves that release and its
# digest live), never silently ignored. A malformed value fails the
# install here instead of failing obscurely at update time.
if [[ -n "${var_memtly_version:-}" && "${var_memtly_version}" != "latest" ]]; then
  if [[ ! "${var_memtly_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    msg_error "Invalid var_memtly_version: ${var_memtly_version} (expected empty, 'latest' or X.Y.Z[.W] upstream release, e.g. 1.0.7.7)"
    exit 1
  fi
  msg_warn "var_memtly_version=${var_memtly_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Memtly ${MEMTLY_VERSION}, then run update to move to ${var_memtly_version}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker. Fail closed if
# Engine or the Compose plugin is still unavailable afterwards.
msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; Memtly needs Docker Engine with the Compose plugin"
  exit 1
fi
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Engine or the Compose v2 plugin is unavailable after setup"
  exit 1
fi
msg_ok "Installed Docker"

msg_info "Installing Memtly ${MEMTLY_VERSION}"
install -d -m 0755 "${MEMTLY_DIR}" "${MEMTLY_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: ENCRYPTION_KEY and ENCRYPTION_SALT seal application data
# (upstream ships both as the well-known placeholder ChangeMe);
# ACCOUNT_ADMIN_PASSWORD seeds the administrator account on first
# boot (upstream's sample Compose sets it to a well-known value).
# Generate a fresh high-entropy value per secret (openssl rand -hex;
# never committed, never reused, never printed by this installer).
# Upstream imports these env settings only at initial boot, so
# changing ACCOUNT_ADMIN_PASSWORD in .env later does not change the
# seeded account - change it in the app instead - and rotating
# ENCRYPTION_KEY/SALT after data has been sealed with them can make
# that data unreadable. An existing .env is therefore preserved
# verbatim on reinstall and only chmodded. The file is written under
# a restrictive umask so it is never briefly world-readable. Read
# the seeded admin password from this file as root after install.
if [[ ! -e "${MEMTLY_DIR}/.env" ]]; then
  encryption_key="$(openssl rand -hex 32)"
  encryption_salt="$(openssl rand -hex 32)"
  admin_password="$(openssl rand -hex 24)"
  for _secret in "${encryption_key}" "${encryption_salt}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Memtly encryption secret"
      exit 1
    }
  done
  [[ "${admin_password}" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate the Memtly admin password"
    exit 1
  }
  # MEMTLY_PUBLISH host bind: var_memtly_publish (exported by
  # ct/memtly.sh) overrides the loopback default on first install;
  # an existing .env is preserved verbatim on reinstall, so a later
  # publish change is made by editing MEMTLY_PUBLISH in .env directly.
  MEMTLY_PUBLISH_VALUE="${var_memtly_publish:-127.0.0.1:5000}"
  if [[ ! "${MEMTLY_PUBLISH_VALUE}" =~ ^([0-9a-fA-F.:]+:)?[0-9]+$ ]]; then
    msg_error "Invalid var_memtly_publish: ${MEMTLY_PUBLISH_VALUE} (expected [host:]port, e.g. 5000 or 127.0.0.1:5000)"
    exit 1
  fi
  MEMTLY_PUBLISH="${MEMTLY_PUBLISH_VALUE}"
  export MEMTLY_PUBLISH
  (
    umask 077
    cat <<EOF >"${MEMTLY_DIR}/.env"
# Memtly runtime configuration (upstream SQLite Compose .env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe together with the memtly_config volume
# (it holds the SQLite database). Never commit this file.
MEMTLY_VERSION=${MEMTLY_VERSION}
MEMTLY_DIGEST=${MEMTLY_PINNED_DIGEST}
MEMTLY_PUBLISH=${MEMTLY_PUBLISH_VALUE}
DATABASE_TYPE=sqlite
ACCOUNT_ADMIN_PASSWORD=${admin_password}
ENCRYPTION_KEY=${encryption_key}
ENCRYPTION_SALT=${encryption_salt}
EOF
  )
  chmod 0600 "${MEMTLY_DIR}/.env"
fi
chmod 0600 "${MEMTLY_DIR}/.env"
msg_ok "Created Memtly Config"

# The upstream SQLite single-container form (see the header comment
# for the four documented adaptations). State lives in the named
# volumes memtly_config (SQLite database and app config),
# memtly_thumbnails, memtly_uploads and memtly_custom_resources
# exactly as upstream defines them; they are created by Compose on
# first start and are never removed by this installer or the updater.
cat >"${MEMTLY_DIR}/docker-compose.yml" <<'EOF'
# Memtly single-container SQLite stack (upstream SQLite Compose
# variant, with the image digest-pinned - see install script header).
services:
  memtly:
    image: memtly/memtly:${MEMTLY_VERSION}@${MEMTLY_DIGEST}
    restart: unless-stopped
    # The app hardcodes its listen address at port 5000 upstream (no
    # ASPNETCORE_URLS/--urls override exists). MEMTLY_PUBLISH binds
    # the host side; it defaults to loopback only (127.0.0.1:5000 in
    # .env). Set MEMTLY_PUBLISH=5000 in .env for direct LAN access
    # over plain HTTP, behind a TLS terminator. Keep container
    # port 5000; memtly_wait_for_ready probes the published port.
    ports:
      - '${MEMTLY_PUBLISH:-127.0.0.1:5000}:5000'
    environment:
      - TITLE=${TITLE:-Memtly}
      - DATABASE_TYPE=${DATABASE_TYPE:-sqlite}
      # Required. Compose aborts with this message rather than
      # seeding/starting with upstream's well-known placeholder
      # credentials. Values are generated per install (see .env).
      - 'ACCOUNT_ADMIN_PASSWORD=${ACCOUNT_ADMIN_PASSWORD:?is required. Set it in .env to the output of: openssl rand -hex 24 (imported only at initial boot)}'
      - 'ENCRYPTION_KEY=${ENCRYPTION_KEY:?is required. Set it in .env to the output of: openssl rand -hex 32}'
      - 'ENCRYPTION_SALT=${ENCRYPTION_SALT:?is required. Set it in .env to the output of: openssl rand -hex 32}'
    volumes:
      - config:/app/config
      - thumbnails:/app/thumbnails
      - uploads:/app/uploads
      - custom_resources:/app/custom_resources

volumes:
  config:
  thumbnails:
  uploads:
  custom_resources:
EOF
chmod 0644 "${MEMTLY_DIR}/docker-compose.yml"

# Fail closed if the image line lost its digest pin while editing
# the embedded compose file above: an unpinned upstream "latest"
# must never be deployed by this installer. A line is pinned when
# it carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (those variables are written into .env
# from the validated constant above and by memtly-update).
[[ "${MEMTLY_PINNED_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Invalid pinned image digest constant: ${MEMTLY_PINNED_DIGEST}"
  exit 1
}
unpinned_images="$(grep -E '^[[:space:]]+image:' "${MEMTLY_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Memtly ${MEMTLY_VERSION} configuration"

msg_info "Creating Memtly Updater"
# memtly-update is the one path install and /usr/bin/update share:
# it resolves the target Memtly release and the Docker Hub digest of
# the memtly/memtly image, pulls the new image BEFORE touching the
# running container, stops it, snapshots .env/docker-compose.yml
# plus the SQLite database (memtly.db, and wal/shm sidecars when
# present) copied from the stopped container, moves only the
# version/digest pins in .env, and restarts the container, verifying
# GET / answers with 2xx/3xx/401 afterwards. On failure after the
# pin moved, the previous pin is restored and the container is
# brought back best-effort. The named volumes are never copied
# wholesale, removed or auto-restored: the snapshot is retained for
# manual recovery (see the updater).
cat <<'SUPDATE' >/usr/local/bin/memtly-update
#!/usr/bin/env bash
# Usage: memtly-update [latest | X.Y.Z[.W]]
set -euo pipefail

MEMTLY_DIR="/opt/memtly"
COMPOSE_FILE="${MEMTLY_DIR}/docker-compose.yml"
ENV_FILE="${MEMTLY_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/memtly-update.lock"
if ! flock -n 9; then
  echo "ERROR: another memtly-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Memtly installation found at ${MEMTLY_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p memtly --project-directory "${MEMTLY_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line=""
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated version tag or sha256 digest), so the sed below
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

# resolve_dockerhub_digest TAG: manifest-list digest of
# memtly/memtly:TAG via the public Docker Hub token flow (anonymous
# pull token -> manifest HEAD). Fails closed: any unparsable or
# missing digest aborts.
resolve_dockerhub_digest() {
  local tag="$1" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:memtly/memtly:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/memtly/memtly/manifests/${tag}" |
    tr -d '\r' | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}'
}

# Bounded probe: GET / on the published host port must answer HTTP
# 2xx, 3xx or 401 (Memtly may redirect or challenge for auth depending
# on configuration). The target follows MEMTLY_PUBLISH in .env so a
# deliberate LAN publish is probed as bound; 0.0.0.0 probes loopback.
probe_url() {
  local publish hostport host port
  publish="$(env_get MEMTLY_PUBLISH)"
  hostport="${publish:-127.0.0.1:5000}"
  host="${hostport%:*}"
  port="${hostport##*:}"
  [[ "${hostport}" == *":"* ]] || { host="127.0.0.1"; port="${hostport}"; }
  [[ "${port}" =~ ^[0-9]+$ ]] || port="5000"
  case "${host}" in
  0.0.0.0 | "::" | "") host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s://%s:%s/' "http" "${host}" "${port}"
}
wait_for_ready() {
  local deadline=$((SECONDS + 600)) code target
  target="$(probe_url)"
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${target}" 2>/dev/null || true)"
    case "${code}" in
    2* | 3* | 401) return 0 ;;
    *) ;;
    esac
    sleep 5
  done
  return 1
}

previous_version="$(env_get MEMTLY_VERSION)"
previous_digest="$(env_get MEMTLY_DIGEST)"
[[ "${previous_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "ERROR: cannot read the installed Memtly version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
[[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read a valid installed image digest from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

requested="${1:-latest}"
version="${requested}"
if [[ "${requested}" == "latest" ]]; then
  # Docker Hub's own "latest" tag is a floating tag literally named
  # latest (verified live: its .name is not a version), so list the
  # repository tags, keep only version-shaped ones, and take the
  # highest by version sort - then pin that tag's digest below
  # instead of chasing the floating tag. (The GitHub releases API
  # used by other updaters rate-limits unauthenticated callers; the
  # registry listing is the artifact actually being deployed.)
  version="$(curl -fsSL "${CURL_OPTS[@]}" \
    'https://hub.docker.com/v2/repositories/memtly/memtly/tags?page_size=100' |
    jq -r '.results[].name' |
    grep -E '^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$' | sort -V | tail -n 1)" || version=""
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "ERROR: could not resolve a Memtly release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # Same version tag, but the recorded digest may have drifted (manual
  # pin edit, or an update that died after moving one pin). Re-resolve
  # the tag's digest before declaring "already up to date"; a mismatch
  # is repaired by pulling the live image and correcting the pin below
  # rather than trusting a stale digest forever.
  live_digest="$(resolve_dockerhub_digest "${version}")" || live_digest=""
  [[ "${live_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid image digest for Memtly ${version}; refusing to trust the recorded pin blind" >&2
    exit 1
  }
  if [[ "${live_digest}" == "${previous_digest}" ]]; then
    # The pin can already match after an update that failed its final
    # check (that path leaves the new pin live after rollback fails, or
    # the previous pin restored). A deliberately stopped service must
    # stay stopped, so only an active-but-unhealthy service is restarted
    # once here.
    if systemctl is-active --quiet memtly 2>/dev/null; then
      if ! wait_for_ready; then
        echo "Memtly ${version} is installed but GET / is not answering; restarting once"
        systemctl restart memtly || {
          echo "ERROR: restarting the memtly service failed; see journalctl -u memtly" >&2
          exit 1
        }
        wait_for_ready || {
          echo "ERROR: Memtly ${version} did not become ready after restart; see journalctl -u memtly" >&2
          exit 1
        }
      fi
      echo "Memtly ${version} is already installed and ready"
    else
      echo "Memtly ${version} is already installed (service intentionally stopped; not started)"
    fi
    exit 0
  fi
  echo "Recorded digest for Memtly ${version} (${previous_digest}) does not match the registry (${live_digest}); repairing the pin"
  new_digest="${live_digest}"
  if ! docker pull "memtly/memtly:${version}@${new_digest}"; then
    echo "ERROR: pulling memtly/memtly:${version}@${new_digest} failed; leaving ${previous_version} unchanged" >&2
    exit 1
  fi
  # Correct only the digest pin, then restart (or leave stopped) so the
  # running container matches the repaired pin. No database snapshot is
  # needed: the version (and therefore the schema) does not change.
  env_set MEMTLY_DIGEST "${new_digest}" || { echo "ERROR: failed to pin MEMTLY_DIGEST in ${ENV_FILE}" >&2; exit 1; }
  if systemctl is-active --quiet memtly 2>/dev/null; then
    systemctl restart memtly || {
      echo "ERROR: restarting the memtly service on repaired pin ${version} failed; see journalctl -u memtly" >&2
      env_set MEMTLY_DIGEST "${previous_digest}" || true
      exit 1
    }
    wait_for_ready || {
      echo "ERROR: Memtly ${version} did not become ready after digest repair; see journalctl -u memtly and docker compose -p memtly --project-directory ${MEMTLY_DIR} logs" >&2
      env_set MEMTLY_DIGEST "${previous_digest}" || true
      exit 1
    }
  fi
  echo "Repaired Memtly ${version} digest pin to ${new_digest}"
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate the SQLite database in
# place, after which the older release cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Memtly ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new digest BEFORE touching the running container;
# anything unparsable fails closed and leaves the installed release
# serving.
new_digest="$(resolve_dockerhub_digest "${version}")" || new_digest=""
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for Memtly ${version}; leaving ${previous_version} unchanged" >&2
  exit 1
}

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Memtly ${previous_version} -> ${version}"
if ! docker pull "memtly/memtly:${version}@${new_digest}"; then
  echo "ERROR: pulling memtly/memtly:${version}@${new_digest} failed; leaving ${previous_version} unchanged" >&2
  exit 1
fi
# Prune only the superseded image (by digest) after the new pin is
# verified ready at the end of a successful update (see below), so a
# rolled-back update never needs the old layers re-pulled. Never a
# blanket prune: other images stay untouched. (Declared here so the
# post-success cleanup below has a named value to rm.)
superseded_image="memtly/memtly@${previous_digest}"

backup_dir=""
sqlite_copied=0
# Set once the running container may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# service. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Memtly pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old image.
  env_set MEMTLY_VERSION "${previous_version}" || true
  env_set MEMTLY_DIGEST "${previous_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart memtly >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (.env, docker-compose.yml, and the SQLite memtly.db copied from the stopped container when available) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The memtly_config, memtly_uploads, memtly_thumbnails and memtly_custom_resources volumes were preserved and never removed. If ${version} migrated the SQLite database before failing, the restored ${previous_version} pin cannot be assumed to read it: restore memtly.db from the snapshot (or your own volume backup) before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digest validated and the image pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# service, then copy the config files (.env, compose file) and the
# SQLite database. Honest scope: the database copy is taken from
# the stopped container (docker cp of config/memtly.db, plus
# wal/shm sidecars when present) into the memtly_config volume
# snapshot directory; the uploads/thumbnails/custom_resources
# volumes are preserved untouched (never copied here, never
# removed, no down -v anywhere). Back those volumes up yourself
# before updating if you need a full data-level rollback. A failed
# stop aborts before the copy: never snapshot a live database.
recovery_needed=1
systemctl stop memtly
backup_dir="${MEMTLY_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
memtly_cid="$(compose ps -aq memtly 2>/dev/null || true)"
if [[ -n "${memtly_cid}" ]]; then
  for _dbfile in memtly.db memtly.db-wal memtly.db-shm; do
    if docker cp "${memtly_cid}:/app/config/${_dbfile}" "${backup_dir}/${_dbfile}" 2>/dev/null; then
      sqlite_copied=1
    fi
  done
fi
if [[ "${sqlite_copied}" == "1" ]]; then
  echo "Pre-update snapshot: ${backup_dir} (.env, docker-compose.yml, SQLite memtly.db copied from the stopped container; other volumes preserved, not copied)"
else
  echo "WARNING: could not copy the SQLite database from the stopped container into ${backup_dir}; the memtly_config volume is preserved untouched - back it up yourself if you need a database-level rollback" >&2
  echo "Pre-update snapshot: ${backup_dir} (.env and docker-compose.yml only; volumes preserved, not copied)"
fi

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set MEMTLY_VERSION "${version}" || { echo "ERROR: failed to pin MEMTLY_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set MEMTLY_DIGEST "${new_digest}" || { echo "ERROR: failed to pin MEMTLY_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart memtly || {
  echo "ERROR: restarting the memtly service on ${version} failed; see journalctl -u memtly" >&2
  exit 1
}
wait_for_ready || {
  echo "ERROR: Memtly ${version} did not become ready on $(probe_url); see journalctl -u memtly and docker compose -p memtly --project-directory ${MEMTLY_DIR} logs" >&2
  exit 1
}

trap - EXIT
# Update verified ready: now prune only the superseded image by digest.
# The old container was recreated by compose during the restart above,
# so nothing references the old digest any more; removal is best-effort
# and never fails an otherwise successful update.
docker image rm "${superseded_image}" >/dev/null 2>&1 || true
echo "Updated Memtly to ${version}"
SUPDATE
chmod +x /usr/local/bin/memtly-update
msg_ok "Created Memtly Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/memtly.service <<'EOF'
[Unit]
Description=Memtly event photo sharing (Docker Compose, SQLite)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/memtly
ExecStart=/usr/bin/docker compose -p memtly --project-directory /opt/memtly -f /opt/memtly/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p memtly --project-directory /opt/memtly -f /opt/memtly/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Memtly Docker Image"
$STD docker compose -p memtly --project-directory "${MEMTLY_DIR}" -f "${MEMTLY_DIR}/docker-compose.yml" pull
msg_ok "Pulled Memtly Docker Image"

msg_info "Starting Memtly Service"
$STD systemctl enable --now memtly
msg_ok "Started Memtly Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded)
# until GET / on the published port answers 2xx/3xx/401 before
# claiming success; first boot seeds the database inside this window.
msg_info "Waiting for Memtly on $(memtly_probe_url)"
if ! memtly_wait_for_ready; then
  msg_error "Memtly did not become ready on $(memtly_probe_url) (check: journalctl -u memtly -n 50; docker compose -p memtly --project-directory ${MEMTLY_DIR} logs)"
  exit 1
fi
msg_ok "Memtly is ready"

msg_info "Next step: read the generated seeded admin password from ${MEMTLY_DIR}/.env (mode 0600, root-only; this installer never prints it), sign in as the seeded admin user, and change the password in the app immediately. Memtly is published on loopback only (127.0.0.1:5000) by default - front it with a TLS reverse proxy on this container or use an SSH tunnel; set MEMTLY_PUBLISH=5000 in ${MEMTLY_DIR}/.env and restart the memtly service only for deliberate direct LAN access over plain HTTP."
msg_warn "The app hardcodes its listen port (5000 inside the container; ASPNETCORE_URLS and --urls overrides are ignored upstream), so no other port can be configured. Back up ${MEMTLY_DIR}/.env together with the memtly_config volume (SQLite memtly.db), memtly_uploads, memtly_thumbnails and memtly_custom_resources volumes before every update."

motd_ssh
customize
cleanup_lxc
