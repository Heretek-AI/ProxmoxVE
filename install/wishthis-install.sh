#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wishthis/wishthis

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

# Wishthis (wishthis/wishthis, AGPL-3.0) is a PHP wishlist web app.
# Upstream documents exactly two deployment paths: a git clone of the
# stable tree onto Apache/Nginx + PHP 8.1-8.2 + MySQL/MariaDB, and the
# official Docker image (wishthis/docker: php:8.3-apache answering on
# port 80, with a separate MariaDB container and a mounted config.php;
# sample/docker-compose.yml.sample). This installer deploys that
# official Docker path inside the LXC. The compose file embedded
# below is upstream's sample shape with only these adaptations:
#   1. every image is pinned by tag AND digest (upstream's sample
#      leaves mariadb floating and publishes hiob/wishthis:stable);
#      the Wishthis image pin lives in .env (WISHTHIS_VERSION /
#      WISHTHIS_DIGEST) so the updater can bump and roll it back
#      without editing the compose file. The GHCR image
#      ghcr.io/wishthis/docker:v1.2.3 and the Docker Hub image
#      hiob/wishthis:v1.2.3 carried the identical digest when
#      re-verified live (see the pin constants below);
#   2. MariaDB publishes NO host port. Upstream's sample publishes
#      3306; here the database is reachable only on the Compose
#      network as mariadb:3306, and the app port (80, upstream's
#      port) is the only published port;
#   3. state uses named volumes instead of upstream's host bind
#      mounts: wishthis_config at /var/www/html/src/config (the
#      directory the image itself declares as its config VOLUME and
#      the directory the browser installer writes config.php into)
#      and mariadb_data at /var/lib/mysql. Both are preserved across
#      updates and are never removed by this installer or the
#      updater. The upstream external network and the VIRTUAL_HOST
#      variable (for an external jwilder-style proxy) are dropped:
#      Compose creates its own project network, which is all the
#      app-to-database DNS name mariadb needs inside one LXC;
#   4. every secret upstream's sample leaves as a placeholder
#      (MARIADB_ROOT_PASSWORD, MARIADB_PASSWORD) is generated per
#      install (openssl rand -hex) into /opt/wishthis/.env
#      (mode 0600, never committed, never printed). Hex values are
#      also what the browser installer can safely splice into the
#      single-quoted PHP strings of config.php when the operator
#      types the password into the wizard;
#   5. MariaDB is pinned to the 11.4 LTS series by digest instead of
#      upstream's floating mariadb tag. The updater deliberately
#      does not move this pin: a MariaDB major bump can change the
#      on-disk format, so it is a manual, backed-up operator action.
#
# First run is a browser wizard, honestly: upstream v1.2.3 has no
# environment-based or headless install path (verified in source -
# the database settings come only from constants in
# src/config/config.php, and src/pages/install.php step 3 is the
# only code that writes that file and creates the schema, dropping
# existing tables first). This installer therefore does NOT fake an
# install: it brings the stack up, proves the installer page is
# reachable, and tells the operator to finish step by step in the
# browser with the generated credentials. Until the wizard's final
# step runs, every page redirects to the installer. The readiness
# probe below asserts only that the installer page answers, never
# that Wishthis is installed.
#
# There is no trimmed variant: the app cannot run without MariaDB.
# Docker runs inside this unprivileged LXC (nesting/keyctl are
# enabled by ct/wishthis.sh); no host Docker socket is passed
# through. This installer runs upstream's own published images,
# unmodified, for the operator's own use under AGPL-3.0.
WISHTHIS_DIR="/opt/wishthis"

# Pinned to Wishthis v1.2.3 (the newest upstream release at the time
# of writing; published 2025-03-10). The wishthis/docker workflow
# publishes ghcr.io/wishthis/docker and hiob/wishthis from the same
# build for every release tag >= v1.2.3; both registries returned
# digest sha256:26012a2c... for v1.2.3 when re-verified live via the
# registry manifest APIs (the Docker Hub and GHCR index digests
# agree). Re-verify before bumping:
#   ghcr.io/wishthis/docker:v1.2.3 (GHCR), hiob/wishthis:v1.2.3;
#   mariadb:11.4 (Docker Hub, LTS series pinned in the compose file).
WISHTHIS_VERSION="v1.2.3"
WISHTHIS_PINNED_DIGEST="sha256:26012a2c279eab63ff9d528ce196dda2af9d7777733b3ee00261121b3898b061"
[[ "${WISHTHIS_PINNED_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Invalid pinned Wishthis image digest constant: ${WISHTHIS_PINNED_DIGEST}"
  exit 1
}

# Bounded probe: the app must answer on port 80 (a redirect to the
# installer or the installer page itself, HTTP 2xx/3xx) before
# success is claimed. This proves the stack is serving, NOT that
# the browser wizard has run - see the header comment.
wishthis_wait_for_installer() {
  local deadline=$((SECONDS + 600))
  local http_code=""
  while ((SECONDS < deadline)); do
    http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:80/ 2>/dev/null || true)"
    if [[ "${http_code}" =~ ^[23] ]]; then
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

# --- Wishthis version input --------------------------------------------------
# var_wishthis_version is exported by ct/wishthis.sh so it reaches
# this script through lxc-attach. The initial install always
# installs the pinned release above (its digest is recorded here
# and verified); a non-empty var_wishthis_version is honoured later
# by /usr/bin/update (wishthis-update resolves that release and its
# digest live), never silently ignored. A malformed value fails
# here instead of failing obscurely at update time.
if [[ -n "${var_wishthis_version:-}" && "${var_wishthis_version}" != "latest" ]]; then
  WISHTHIS_REQUESTED="${var_wishthis_version#v}"
  if [[ ! "${WISHTHIS_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid var_wishthis_version: ${var_wishthis_version} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "var_wishthis_version=${var_wishthis_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Wishthis ${WISHTHIS_VERSION}, then run update to move to ${WISHTHIS_REQUESTED}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Wishthis ${WISHTHIS_VERSION}"
install -d -m 0755 "${WISHTHIS_DIR}" "${WISHTHIS_DIR}/backups"

# --- .env: generated secrets (mode 0600, preserved across reinstalls) -------
# SECURITY: MARIADB_PASSWORD is the wishthis database user password
# the browser wizard must be given, and MARIADB_ROOT_PASSWORD guards
# the MariaDB root account. Generate fresh high-entropy values per
# install (openssl rand -hex; never committed, never reused, never
# printed). MariaDB applies these only when it first creates the
# data volume, so changing MARIADB_PASSWORD in .env afterwards does
# not change the database password - it only locks the wizard (and
# config.php, which the wizard writes from what the operator typed)
# out of sync. An existing .env is therefore preserved verbatim on
# reinstall and only chmodded. The file is written under a
# restrictive umask so it is never briefly world-readable.
if [[ ! -e "${WISHTHIS_DIR}/.env" ]]; then
  mariadb_root_password="$(openssl rand -hex 24)"
  mariadb_password="$(openssl rand -hex 24)"
  for _secret in "${mariadb_root_password}" "${mariadb_password}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{48}$ ]] || {
      msg_error "Failed to generate a Wishthis database secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${WISHTHIS_DIR}/.env"
# Wishthis runtime configuration (upstream sample compose .env shape).
# Secrets below are generated per install; keep this file mode 0600 and
# back it up somewhere safe together with the mariadb_data volume and
# the wishthis_config volume (config.php holds the same database
# password the browser wizard wrote).
WISHTHIS_VERSION=${WISHTHIS_VERSION}
WISHTHIS_DIGEST=${WISHTHIS_PINNED_DIGEST}
WISHTHIS_APP_PUBLISH=80
MARIADB_DATABASE=wishthis
MARIADB_USER=wishthis
MARIADB_PASSWORD=${mariadb_password}
MARIADB_ROOT_PASSWORD=${mariadb_root_password}
EOF
  )
  chmod 0600 "${WISHTHIS_DIR}/.env"
fi
chmod 0600 "${WISHTHIS_DIR}/.env"
msg_ok "Created Wishthis Config"

# The two-service stack from upstream's sample compose (see the
# header comment for the five documented adaptations). State lives
# in the named volumes wishthis_config and mariadb_data; they are
# created by Compose on first start and are never removed by this
# installer or the updater. Note the app image runs as www-data and
# the browser installer must be able to write config.php into
# /var/www/html/src/config - the named volume is populated from the
# image directory (which the Dockerfile chowns to www-data and
# declares as its config VOLUME) on first use.
cat >"${WISHTHIS_DIR}/docker-compose.yml" <<'EOF'
# Wishthis stack (upstream wishthis/docker sample, with every image
# digest-pinned and the database port unpublished - see install
# script header). The app image is ghcr.io/wishthis/docker (the
# Docker Hub hiob/wishthis image of the same tag carried the
# identical digest when verified live).
services:
  wishthis:
    image: ghcr.io/wishthis/docker:${WISHTHIS_VERSION}@${WISHTHIS_DIGEST}
    restart: unless-stopped
    # The only published port. Upstream serves plain HTTP on 80 in
    # the container; keep the container side at 80 and put a TLS
    # terminator in front for untrusted networks.
    ports:
      - '${WISHTHIS_APP_PUBLISH:-80}:80'
    volumes:
      - wishthis_config:/var/www/html/src/config
    depends_on:
      mariadb:
        condition: service_healthy

  mariadb:
    image: mariadb:11.4@sha256:221c31c85c2243416cd7067326bc803694243bcf1d1edd3e655bee3e3124a476
    restart: unless-stopped
    environment:
      # MariaDB applies these only when it creates the data volume;
      # later changes are ignored by the database itself (see the
      # .env notes in the install script).
      - 'MARIADB_ROOT_PASSWORD=${MARIADB_ROOT_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24}'
      - MARIADB_DATABASE=${MARIADB_DATABASE:-wishthis}
      - MARIADB_USER=${MARIADB_USER:-wishthis}
      - 'MARIADB_PASSWORD=${MARIADB_PASSWORD:?is required. For a new install set it in .env to the output of: openssl rand -hex 24}'
    volumes:
      - mariadb_data:/var/lib/mysql
    # Not published to the host (upstream's sample publishes 3306;
    # this installer deliberately does not): the app reaches the
    # database on the Compose network as mariadb:3306, which is also
    # the Host value to type into the browser installer wizard.
    healthcheck:
      test: ['CMD-SHELL', 'healthcheck.sh --connect --innodb_initialized']
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 30s

volumes:
  wishthis_config:
  mariadb_data:
EOF
chmod 0644 "${WISHTHIS_DIR}/docker-compose.yml"

# Fail closed if any image line lost its digest pin while editing
# the embedded compose file above: an unpinned upstream "latest" or
# floating mariadb tag must never be deployed by this installer. A
# line is pinned when it carries a literal @sha256:<64-hex> digest
# or an interpolated @${..._DIGEST} reference (that variable is
# written into .env from the validated constant above and by
# wishthis-update).
unpinned_images="$(grep -E '^[[:space:]]+image:' "${WISHTHIS_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Wishthis ${WISHTHIS_VERSION} configuration"

msg_info "Creating Wishthis Updater"
# wishthis-update is the one path install and /usr/bin/update share:
# it resolves the target Wishthis release and the GHCR digest of
# the app image, pulls the new image BEFORE touching the running
# stack, stops the stack, snapshots .env/docker-compose.yml, moves
# only the version/digest pins in .env, and restarts the stack,
# verifying that the app answers on port 80 afterwards. On failure
# after the pin moved, the previous pin is restored and the stack
# is brought back best-effort. The named volumes are never copied,
# removed or auto-restored: wishthis_config holds config.php (with
# the database credentials the wizard wrote) and mariadb_data holds
# the database - the config snapshot is not a data rollback (see
# the updater). The MariaDB 11.4 LTS pin is deliberately not moved
# here; bump it in docker-compose.yml manually after a backup.
cat <<'WUPDATE' >/usr/local/bin/wishthis-update
#!/usr/bin/env bash
# Usage: wishthis-update [latest | [v]X.Y.Z]
set -euo pipefail

WISHTHIS_DIR="/opt/wishthis"
COMPOSE_FILE="${WISHTHIS_DIR}/docker-compose.yml"
ENV_FILE="${WISHTHIS_DIR}/.env"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/wishthis-update.lock"
if ! flock -n 9; then
  echo "ERROR: another wishthis-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Wishthis installation found at ${WISHTHIS_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p wishthis --project-directory "${WISHTHIS_DIR}" -f "${COMPOSE_FILE}" "$@"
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

# resolve_ghcr_digest REPO TAG: manifest digest of
# ghcr.io/REPO:TAG via the public GHCR token flow (anonymous pull
# token -> manifest HEAD). Fails closed: any unparseable/missing
# digest aborts.
resolve_ghcr_digest() {
  local repo="$1" tag="$2" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# Bounded probe: the app must answer HTTP 2xx/3xx on the published
# port (before the wizard runs that is a redirect to, or the page
# of, the upstream browser installer; afterwards the app itself).
# This proves the stack is serving, never that a wizard step ran.
wait_for_app() {
  local publish_port deadline http_code=""
  publish_port="$(env_get WISHTHIS_APP_PUBLISH)"
  [[ "${publish_port}" =~ ^[0-9]+$ ]] || publish_port=80
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${publish_port}/" 2>/dev/null || true)"
    if [[ "${http_code}" =~ ^[23] ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_version="$(env_get WISHTHIS_VERSION)"
previous_digest="$(env_get WISHTHIS_DIGEST)"
[[ "${previous_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Wishthis version from ${ENV_FILE}; refusing to update blind" >&2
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
    https://api.github.com/repos/wishthis/wishthis/releases/latest |
    jq -r '.tag_name // empty')" || version=""
fi
case "${version}" in
v*) ;;
[0-9]*) version="v${version}" ;;
*) ;;
esac
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Wishthis release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check and restored the previous pin. A deliberately stopped
  # service must stay stopped, so only an active-but-not-answering
  # stack is restarted once here.
  if systemctl is-active --quiet wishthis 2>/dev/null; then
    if ! wait_for_app; then
      echo "Wishthis ${version} is installed but the app is not answering; restarting once"
      systemctl restart wishthis || {
        echo "ERROR: restarting the wishthis service failed; see journalctl -u wishthis" >&2
        exit 1
      }
      wait_for_app || {
        echo "ERROR: Wishthis ${version} did not become ready after restart; see journalctl -u wishthis" >&2
        exit 1
      }
    fi
    echo "Wishthis ${version} is already installed and ready"
  else
    echo "Wishthis ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): upstream has no migration path the updater may
# assume, and an older release must not be pointed at a database
# and config written by a newer one.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Wishthis ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new digest BEFORE touching the running stack; anything
# unparseable fails closed and leaves the installed release serving.
# wishthis/docker publishes an image for every upstream release tag
# >= v1.2.3, so a release without a digest aborts the update here
# (loudly) instead of deploying something unpinned.
new_digest="$(resolve_ghcr_digest wishthis/docker "${version}")" || new_digest=""
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for Wishthis ${version}; leaving ${previous_version} unchanged" >&2
  exit 1
}

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Wishthis ${previous_version} -> ${version}"
if ! docker pull "ghcr.io/wishthis/docker:${version}@${new_digest}"; then
  echo "ERROR: pulling the Wishthis ${version} image failed; leaving ${previous_version} unchanged" >&2
  exit 1
fi

backup_dir=""
# Set once the running stack may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# stack. A failed pull leaves the old release serving, and restarting
# it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Wishthis pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old image.
  env_set WISHTHIS_VERSION "${previous_version}" || true
  env_set WISHTHIS_DIGEST "${previous_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart wishthis >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The wishthis_config volume (config.php written by the browser installer) and the mariadb_data volume were preserved and never removed. If ${version} changed the database schema before failing, the restored ${previous_version} pin cannot be assumed to match it: restore the volumes from your own pre-update volume backup, and follow upstream's upgrade path for any schema step - this updater never drives the browser installer." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digest validated and the image pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release starts: stop the stack, then copy
# the config files (.env, compose file). Honest scope: this snapshot
# does NOT contain config.php or the database contents - those live
# in the wishthis_config and mariadb_data Docker named volumes,
# which are preserved untouched (never copied here, never removed,
# no down -v anywhere, so a config.php the wizard wrote survives
# every update). Back those volumes up yourself (volume tarball or
# a MariaDB dump) before updating if you need a data-level rollback.
# A failed stop aborts before the copy: never snapshot a live stack.
recovery_needed=1
systemctl stop wishthis
backup_dir="${WISHTHIS_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set WISHTHIS_VERSION "${version}" || { echo "ERROR: failed to pin WISHTHIS_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set WISHTHIS_DIGEST "${new_digest}" || { echo "ERROR: failed to pin WISHTHIS_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart wishthis || {
  echo "ERROR: restarting the wishthis service on ${version} failed; see journalctl -u wishthis" >&2
  exit 1
}
wait_for_app || {
  echo "ERROR: Wishthis ${version} did not become ready on the published port; see journalctl -u wishthis and docker compose -p wishthis --project-directory ${WISHTHIS_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Wishthis to ${version}"
WUPDATE
chmod +x /usr/local/bin/wishthis-update
msg_ok "Created Wishthis Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/wishthis.service <<'EOF'
[Unit]
Description=Wishthis wishlist app (Docker Compose stack with MariaDB)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/wishthis
ExecStart=/usr/bin/docker compose -p wishthis --project-directory /opt/wishthis -f /opt/wishthis/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p wishthis --project-directory /opt/wishthis -f /opt/wishthis/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Wishthis Docker Images"
$STD docker compose -p wishthis --project-directory "${WISHTHIS_DIR}" -f "${WISHTHIS_DIR}/docker-compose.yml" pull
msg_ok "Pulled Wishthis Docker Images"

msg_info "Starting Wishthis Service"
$STD systemctl enable --now wishthis
msg_ok "Started Wishthis Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded)
# until the app answers on port 80 before claiming readiness - but
# say exactly what that proves: the upstream installer page is
# reachable. Wishthis is NOT installed yet; first run finishes only
# when the operator completes the browser wizard, which writes
# config.php into the wishthis_config volume and creates the schema.
msg_info "Waiting for the Wishthis installer page on port 80"
if ! wishthis_wait_for_installer; then
  msg_error "Wishthis did not become reachable on port 80 (check: journalctl -u wishthis -n 50; docker compose -p wishthis --project-directory ${WISHTHIS_DIR} logs)"
  exit 1
fi
msg_ok "Wishthis installer page is reachable (installation finishes in the browser wizard, see below)"

wishthis_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
msg_info "Next step: open the app URL in a browser and complete the upstream installer wizard - Host: mariadb, Database: wishthis, User: wishthis, Password: the MARIADB_PASSWORD value in ${WISHTHIS_DIR}/.env (read it inside this container; the file is mode 0600). The wizard writes config.php into the wishthis_config volume and creates the database schema; until it finishes, every page redirects to the installer. No account is created by this installer - register the first account in the app after the wizard."
if [[ -n "${wishthis_ip}" ]]; then
  msg_info "App URL (plain HTTP on port 80): http://${wishthis_ip}/ - put a TLS reverse proxy in front for untrusted networks and serve Wishthis from a domain root, not a sub-folder (upstream requirement)"
else
  msg_warn "Could not determine this container's IP address for the app URL hint; use the container IP with port 80, put a TLS reverse proxy in front for untrusted networks, and serve Wishthis from a domain root, not a sub-folder (upstream requirement)"
fi

motd_ssh
customize
cleanup_lxc
