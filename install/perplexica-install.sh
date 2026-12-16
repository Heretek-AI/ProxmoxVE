#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ItzCrazyKns/Vane

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh, install/postal-install.sh); the ct/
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

# Perplexica (upstream ItzCrazyKns/Perplexica, since renamed to Vane) is
# documented by upstream for self-hosting as the full Docker image in
# upstream docker-compose.yaml at v1.12.2: a single service "vane" from
# itzcrazykns1337/vane, publishing 3000:3000, with the named volume
# "vane-data" mounted at /home/vane/data and restart unless-stopped.
# The full image bundles the SearXNG metasearch engine and a Playwright
# Chromium headless shell inside the same container (the upstream slim
# image externalises SearXNG behind SEARXNG_API_URL and ships no
# browser, so it cannot search or scrape on its own - see the
# homebrew-tap packaging assessment for Perplexica/Vane, which
# concluded a tap formula is not viable for exactly this coupling and
# recommended this full-image Docker path instead). This installer
# deploys that same single-container shape with Docker Compose inside
# the LXC. The compose file embedded below mirrors upstream
# docker-compose.yaml at v1.12.2 with only these adaptations:
#   1. the image is pinned by tag AND digest (upstream leaves
#      itzcrazykns1337/vane:latest floating); the tag and digest come
#      from .env so the updater can bump and roll back the pin without
#      editing the compose file;
#   2. the upstream "build:" from-source block is omitted - this
#      installer deploys upstream's published image, never a local
#      build. The explicit volume name "vane-data" is preserved
#      verbatim, so the volume is the same one upstream's docker run
#      and compose recipes create, regardless of the Compose project
#      name (perplexica here);
#   3. SEARXNG_SECRET is generated per install into .env (mode 0600)
#      and passed to the container - with an honest limitation,
#      documented again at the generation site and in the frontend
#      JSON: at v1.12.2 the image entrypoint never exports
#      SEARXNG_SECRET into the bundled SearXNG process (it starts
#      SearXNG via sudo, which strips container environment), and the
#      bundled searxng/settings.yml carries a published hardcoded
#      secret_key, so the generated value does NOT take effect on
#      this release. It is recorded per install so a future upstream
#      image that propagates the variable inherits a per-install
#      secret without a reinstall; it is never relied on here.
#      SearXNG listens on container-internal 8080 only and this stack
#      publishes only port 3000, exactly as upstream.
# State (SQLite chat history, data/config.json with the provider keys
# entered in the setup screen, and uploads) lives in the vane-data
# volume at /home/vane/data, exactly as upstream defines it. Docker
# runs inside this unprivileged LXC (nesting/keyctl are enabled by
# ct/perplexica.sh); no host Docker socket is passed through.
#
# Upstream build fact, stated honestly: the full image's SearXNG half
# is built at upstream image-build time from an unpinned git clone of
# searxng/searxng master. Pinning the published image by digest (as
# this installer and its updater do) freezes the exact bytes deployed
# here regardless of that upstream build choice; nothing in this repo
# rebuilds SearXNG from source.
PERPLEXICA_DIR="/opt/perplexica"

# Pinned to Vane v1.12.2 (the newest upstream release at the time of
# writing; the release publishes no assets, only the Docker images).
# The digest is the multi-arch index digest of
# itzcrazykns1337/vane:v1.12.2, re-verified 2026-12-15 via the Docker
# Hub API and the registry manifest HEAD (Docker-Content-Digest
# carried the same value). Re-verify before bumping.
VANE_VERSION="v1.12.2"
VANE_PINNED_DIGEST="sha256:61f2bbf3386ff3df08911fb3de0e1893b04702a4d49ef13fbadbda937b47ab7c"

# Bounded probe: the app root (GET /, port 3000) must answer HTTP 2xx
# or 3xx before success is claimed. First boot starts the bundled
# SearXNG inside the container and then the Next.js app inside this
# window.
perplexica_wait_for_ready() {
  local deadline=$((SECONDS + 600)) http_code=""
  while ((SECONDS < deadline)); do
    http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/ 2>/dev/null || true)"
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

# --- Perplexica version input --------------------------------------------------
# var_perplexica_version is exported by ct/perplexica.sh so it reaches
# this script through lxc-attach. The initial install always installs
# the pinned release above (its digest is recorded here and verified);
# a non-empty var_perplexica_version is honoured later by
# /usr/bin/update (perplexica-update resolves that release and its
# digest live), never silently ignored. A malformed value fails the
# install here instead of failing obscurely at update time.
if [[ -n "${var_perplexica_version:-}" && "${var_perplexica_version}" != "latest" ]]; then
  PERPLEXICA_REQUESTED="${var_perplexica_version#v}"
  if [[ ! "${PERPLEXICA_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid var_perplexica_version: ${var_perplexica_version} (expected empty, 'latest' or X.Y.Z)"
    exit 1
  fi
  msg_warn "var_perplexica_version=${var_perplexica_version} is honoured by /usr/bin/update after install; this install always deploys the pinned Vane ${VANE_VERSION}, then run update to move to ${PERPLEXICA_REQUESTED}"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Perplexica (Vane) ${VANE_VERSION}"
install -d -m 0755 "${PERPLEXICA_DIR}" "${PERPLEXICA_DIR}/backups"

# --- .env: pins plus generated SEARXNG_SECRET (mode 0600) ---------------------
# The version/digest pins drive the compose image line so the updater
# can move and restore them without editing the compose file.
# SEARXNG_SECRET is generated per install (openssl rand -hex 32,
# never committed, never reused) into this mode-0600 file under a
# restrictive umask so it is never briefly world-readable, and passed
# to the container. Honest scope at v1.12.2: the generated value does
# NOT take effect - upstream's entrypoint starts the bundled SearXNG
# via sudo (which strips the container environment) and never sets
# SEARXNG_SECRET, and the bundled searxng/settings.yml carries a
# published hardcoded secret_key. This installer does not claim to
# fix that upstream limitation; the value is recorded per install so
# a future upstream image that propagates the variable inherits a
# per-install secret. An existing .env is preserved verbatim on
# reinstall and only chmodded, so the recorded value never rotates
# underneath a running deployment.
if [[ ! -e "${PERPLEXICA_DIR}/.env" ]]; then
  searxng_secret="$(openssl rand -hex 32)"
  [[ "${searxng_secret}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate the SearXNG secret"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${PERPLEXICA_DIR}/.env"
# Perplexica (now Vane) runtime configuration (upstream
# docker-compose.yaml .env shape). Keep this file mode 0600.
VANE_VERSION=${VANE_VERSION}
VANE_DIGEST=${VANE_PINNED_DIGEST}

# Generated per install; keep out of version control.
# Upstream limitation at v1.12.2: the full-image entrypoint never
# propagates SEARXNG_SECRET to the bundled SearXNG process (SearXNG
# is started via sudo, which strips container environment) and the
# bundled searxng/settings.yml carries a published hardcoded
# secret_key, so this generated value does NOT take effect on that
# release. It is recorded per install for future upstream images
# that propagate the variable; do not rely on it today.
SEARXNG_SECRET=${searxng_secret}
EOF
  )
  chmod 0600 "${PERPLEXICA_DIR}/.env"
fi
chmod 0600 "${PERPLEXICA_DIR}/.env"
msg_ok "Created Perplexica Config"
msg_warn "Upstream limitation: at Vane ${VANE_VERSION} the generated SEARXNG_SECRET does not take effect (the image entrypoint starts bundled SearXNG via sudo and never sets it, and the bundled settings carry a published hardcoded secret_key). This installer does not claim to fix that; SearXNG port 8080 stays container-internal and unpublished, only port 3000 is exposed."

# Upstream v1.12.2 docker-compose.yaml shape (see the header comment
# for the documented adaptations). State lives in the vane-data
# volume exactly as upstream names it; it is created by Compose on
# first start and is never removed by this installer or the updater.
cat >"${PERPLEXICA_DIR}/docker-compose.yml" <<'EOF'
# Perplexica (now Vane) self-hosted deployment (upstream
# docker-compose.yaml at v1.12.2, with the image digest-pinned - see
# the install script header). The full image bundles SearXNG and the
# Chromium scraper inside this one container; only port 3000 is
# published, SearXNG on container-internal 8080 is not.
services:
  vane:
    image: itzcrazykns1337/vane:${VANE_VERSION}@${VANE_DIGEST}
    ports:
      - '3000:3000'
    volumes:
      - data:/home/vane/data
    environment:
      # Recorded per install in .env (mode 0600). Upstream limitation
      # at v1.12.2: the image entrypoint never propagates this to the
      # bundled SearXNG process, so it does not take effect on this
      # release (see the install script header). Passed through so a
      # future upstream image that propagates it inherits this value.
      - SEARXNG_SECRET=${SEARXNG_SECRET:-}
    restart: unless-stopped

volumes:
  data:
    name: 'vane-data'
EOF
chmod 0644 "${PERPLEXICA_DIR}/docker-compose.yml"

# Fail closed if the image line lost its digest pin while editing the
# embedded compose file above: an unpinned upstream "latest" must
# never be deployed by this installer. A line is pinned when it
# carries a literal @sha256:<64-hex> digest or an interpolated
# @${..._DIGEST} reference (that variable is written into .env from
# the validated constant above and by perplexica-update).
[[ "${VANE_PINNED_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  msg_error "Invalid pinned image digest constant: ${VANE_PINNED_DIGEST}"
  exit 1
}
unpinned_images="$(grep -E '^[[:space:]]+image:' "${PERPLEXICA_DIR}/docker-compose.yml" | grep -vE '@sha256:[0-9a-f]{64}|@\$\{[A-Z_]+_DIGEST\}' || true)"
if [[ -n "${unpinned_images}" ]]; then
  msg_error "Unpinned image(s) in docker-compose.yml, refusing to start: ${unpinned_images}"
  exit 1
fi
msg_ok "Installed Perplexica (Vane) ${VANE_VERSION} configuration"

msg_info "Creating Perplexica Updater"
# perplexica-update is the one path install and /usr/bin/update share:
# it resolves the target Vane release and the Docker Hub digest of
# the full image, pulls the new image BEFORE touching the running
# container, stops it, snapshots .env/docker-compose.yml, moves only
# the version/digest pins in .env, and restarts the container,
# verifying that the app root answers on port 3000 afterwards. On
# failure after the pin moved, the previous pin is restored and the
# container is brought back best-effort. The vane-data volume is
# never copied, removed or auto-restored: Vane auto-runs its SQLite
# migrations on boot, so a migrated database cannot be assumed
# readable by the older release - the config snapshot is not a data
# rollback (see the updater).
cat <<'PUPDATE' >/usr/local/bin/perplexica-update
#!/usr/bin/env bash
# Usage: perplexica-update [latest | [v]X.Y.Z]
set -euo pipefail

PERPLEXICA_DIR="/opt/perplexica"
COMPOSE_FILE="${PERPLEXICA_DIR}/docker-compose.yml"
ENV_FILE="${PERPLEXICA_DIR}/.env"
IMAGE_REPO="itzcrazykns1337/vane"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/perplexica-update.lock"
if ! flock -n 9; then
  echo "ERROR: another perplexica-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Perplexica installation found at ${PERPLEXICA_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p perplexica --project-directory "${PERPLEXICA_DIR}" -f "${COMPOSE_FILE}" "$@"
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

# resolve_dockerhub_digest TAG: manifest digest of
# docker.io/itzcrazykns1337/vane:TAG via the public registry token
# flow (anonymous pull token -> manifest HEAD). Fails closed: any
# unparseable/missing digest aborts.
resolve_dockerhub_digest() {
  local tag="$1" token=""
  token="$(curl -fsSL "${CURL_OPTS[@]}" \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${IMAGE_REPO}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/${IMAGE_REPO}/manifests/${tag}" |
    tr -d '\r' | sed -n 's|^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*||p' | head -n 1
}

# Bounded probe: GET / on port 3000 must answer HTTP 2xx or 3xx.
wait_for_ready() {
  local deadline=$((SECONDS + 600)) http_code=""
  while ((SECONDS < deadline)); do
    http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/ 2>/dev/null || true)"
    if [[ "${http_code}" =~ ^[23] ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

previous_version="$(env_get VANE_VERSION)"
previous_digest="$(env_get VANE_DIGEST)"
[[ "${previous_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Vane version from ${ENV_FILE}; refusing to update blind" >&2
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
    https://api.github.com/repos/ItzCrazyKns/Vane/releases/latest |
    jq -r '.tag_name // empty')" || version=""
fi
case "${version}" in
v*) ;;
[0-9]*) version="v${version}" ;;
*) ;;
esac
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Vane release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${previous_version}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live after rollback fails, or
  # the previous pin restored). A deliberately stopped service must
  # stay stopped, so only an active-but-unhealthy stack is restarted
  # once here.
  if systemctl is-active --quiet perplexica 2>/dev/null; then
    if ! wait_for_ready; then
      echo "Perplexica ${version} is installed but the app root is not answering; restarting once"
      systemctl restart perplexica || {
        echo "ERROR: restarting the perplexica service failed; see journalctl -u perplexica" >&2
        exit 1
      }
      wait_for_ready || {
        echo "ERROR: Perplexica ${version} did not become ready after restart; see journalctl -u perplexica" >&2
        exit 1
      }
    fi
    echo "Perplexica ${version} is already installed and ready"
  else
    echo "Perplexica ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a new release may migrate the SQLite database in
# place on boot, after which the older release cannot be assumed
# to read it.
if [[ "$(printf '%s\n%s\n' "${previous_version}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Vane ${version} is older than installed ${previous_version}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new digest BEFORE touching the running container;
# anything unparseable fails closed and leaves the installed release
# serving.
new_digest="$(resolve_dockerhub_digest "${version}")" || new_digest=""
[[ "${new_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for Vane ${version}; leaving ${previous_version} unchanged" >&2
  exit 1
}

# Pull before stopping anything: a slow or failed pull (unknown tag,
# registry outage) leaves the current release serving untouched.
echo "Updating Perplexica ${previous_version} -> ${version}"
new_image="${IMAGE_REPO}:${version}@${new_digest}"
if ! docker pull "${new_image}"; then
  echo "ERROR: pulling ${new_image} failed; leaving ${previous_version} unchanged" >&2
  exit 1
fi

backup_dir=""
# Set once the running container may have been disturbed (a stop was
# attempted) or the pin changed; only then does rollback restart the
# container. A failed pull leaves the old release serving, and
# restarting it (compose down/up) would interrupt it for nothing.
recovery_needed=0
rc=0

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Perplexica pin back to ${previous_version}" >&2
  # Restore the previous pins first so any recreate uses the old image.
  env_set VANE_VERSION "${previous_version}" || true
  env_set VANE_DIGEST "${previous_digest}" || true
  if [[ "${recovery_needed}" == "1" ]]; then
    # Best effort: the stack may be half-up. compose up -d recreates
    # from the restored pin; a failure here leaves the old pin
    # recorded and the snapshot retained for manual recovery.
    compose up -d >/dev/null 2>&1 || true
    systemctl restart perplexica >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The vane-data volume was preserved and never removed. If ${version} migrated the database before failing, the restored ${previous_version} pin cannot be assumed to read it: restore the volume from your own pre-update volume backup before relying on the rollback." >&2
}

# Rollback on any failure. The trap is armed only after the new
# digest validated and the image pulled, so the validation/pull
# exits above intentionally have no rollback trap: nothing has been
# touched yet there.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot before the new release can migrate anything: stop the
# container, then copy the config files (.env, compose file). Honest
# scope: this snapshot does NOT contain the chats, config, SQLite
# history or uploads - that lives in the vane-data Docker volume,
# which is preserved untouched (never copied here, never removed, no
# down -v anywhere). Back that volume up yourself (e.g. stop the
# stack and tar the volume) before updating if you need a data-level
# rollback. A failed stop aborts before the copy: never snapshot a
# live stack.
recovery_needed=1
systemctl stop perplexica
backup_dir="${PERPLEXICA_DIR}/backups/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volume preserved, not copied)"

# Move only the pins. The recorded SEARXNG_SECRET in .env is never
# rewritten by env_set.
env_set VANE_VERSION "${version}" || { echo "ERROR: failed to pin VANE_VERSION in ${ENV_FILE}" >&2; exit 1; }
env_set VANE_DIGEST "${new_digest}" || { echo "ERROR: failed to pin VANE_DIGEST in ${ENV_FILE}" >&2; exit 1; }

systemctl restart perplexica || {
  echo "ERROR: restarting the perplexica service on ${version} failed; see journalctl -u perplexica" >&2
  exit 1
}
wait_for_ready || {
  echo "ERROR: Perplexica ${version} did not become ready on port 3000; see journalctl -u perplexica and docker compose -p perplexica --project-directory ${PERPLEXICA_DIR} logs" >&2
  exit 1
}

trap - EXIT
echo "Updated Perplexica to ${version}"
PUPDATE
chmod +x /usr/local/bin/perplexica-update
msg_ok "Created Perplexica Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/perplexica.service <<'EOF'
[Unit]
Description=Perplexica AI answering engine (now Vane, upstream Docker image)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/perplexica
ExecStart=/usr/bin/docker compose -p perplexica --project-directory /opt/perplexica -f /opt/perplexica/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p perplexica --project-directory /opt/perplexica -f /opt/perplexica/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Perplexica (Vane) Docker Image"
$STD docker compose -p perplexica --project-directory "${PERPLEXICA_DIR}" -f "${PERPLEXICA_DIR}/docker-compose.yml" pull
msg_ok "Pulled Perplexica (Vane) Docker Image"

msg_info "Starting Perplexica Service"
$STD systemctl enable --now perplexica
msg_ok "Started Perplexica Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded)
# until the app root answers on port 3000 before claiming success;
# first boot starts the bundled SearXNG and then the app inside this
# window.
msg_info "Waiting for Perplexica app root on port 3000"
if ! perplexica_wait_for_ready; then
  msg_error "Perplexica did not become ready on port 3000 (check: journalctl -u perplexica -n 50; docker compose -p perplexica --project-directory ${PERPLEXICA_DIR} logs)"
  exit 1
fi
msg_ok "Perplexica is ready"

msg_info "Next step: open the container URL on port 3000 and complete the setup screen to configure your LLM provider (local Ollama/LM Studio/Lemonade or cloud keys entered in the UI; they are stored in the vane-data volume). There is no login: anyone who can reach port 3000 can configure it, so keep it on a trusted network or behind a TLS reverse proxy with access control. On Linux, a container reaching a host Ollama needs the host reachable IP, not localhost."
msg_warn "License: MIT (upstream Vane). Search quality depends on the bundled SearXNG inside the full image; this installer deliberately deploys the full image, not the slim variant that needs an operator-provided external SearXNG."

motd_ssh
customize
cleanup_lxc
