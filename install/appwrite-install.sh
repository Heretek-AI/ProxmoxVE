#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/appwrite/appwrite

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

# Appwrite is published by upstream as the appwrite/appwrite container
# image. The canonical installation runs that image with the install
# entrypoint and the host Docker socket mounted, which generates a
# Docker Compose stack (docker-compose.yml, .env and the ClickHouse
# config files) into the mounted directory. With a TTY attached the
# installer serves a web wizard on port 20080; given explicit CLI
# parameters it instead runs headless in CLI mode, which is what this
# installer uses: --interactive=N plus explicit --http-port,
# --https-port, --database, --topology and --domain parameters skip
# the wizard, and --no-start=true generates the files without starting
# anything (the systemd service below owns the lifecycle from there,
# exactly like the Postal installer in this repository). The combined
# worker topology and the PostgreSQL engine are upstream's defaults.
# Re-verified 2026-12-15 against the 2.8.0 installer task source and
# by running the pinned installer headless: it generates the stack
# and generates its own secrets (the OpenSSL encryption keys, the
# database and ClickHouse passwords, and the executor and jobs
# secrets) when no .env exists yet. Those generated secrets live only
# in /opt/appwrite/.env inside the container, are tightened to mode
# 0600 below (the installer writes 0644), and are never committed
# anywhere. DO_NOT_TRACK=1 is passed to the installer so its fresh
# install report (which would otherwise send the version, domain and
# host details to Appwrite) is not sent.
#
# The executor and orchestrator services in the generated stack bind
# the Docker socket to spawn function runtime containers. Inside this
# container that socket is the in-guest Docker daemon's socket, never
# the Proxmox host's, and Docker-in-LXC with nesting and keyctl (set
# by ct/appwrite.sh) is what makes it work unprivileged. Function
# execution is the most nesting-sensitive part of the stack; if a
# future Proxmox update breaks nested Docker, move the instance to a
# VM with the /opt/appwrite tree and its volumes.
APPWRITE_DIR="/opt/appwrite"
# Pinned to the Appwrite 2.8.0 release (the newest upstream release at
# the time of writing, published 2026-12-08). The digest below is the
# Docker Hub digest of appwrite/appwrite:2.8.0, re-verified live
# against the registry when this installer was written. Re-verify it
# before bumping the pin.
APPWRITE_PINNED_VERSION="2.8.0"
APPWRITE_PINNED_DIGEST="sha256:3760294af5cf132f5a69f6e70fcfacfa99d1dadba266ecf3738cace6fa6cfc78"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl \
  python3
msg_ok "Installed Dependencies"

# --- Appwrite hostname -------------------------------------------------------
# APPWRITE_HOSTNAME becomes _APP_DOMAIN in the generated .env, which
# the Traefik routers, the console and TLS issuance all key off.
# Override at create time with var_appwrite_hostname=<hostname-or-ip>
# (its DNS record must point at this container for TLS certificates
# to be issued). Without it the container's first IPv4 address is
# used as the domain: the console is then reached by IP over HTTP
# and certificates stay self-issued until a real hostname is set in
# /opt/appwrite/.env.
APPWRITE_HOSTNAME="${var_appwrite_hostname:-}"
if [[ -z "${APPWRITE_HOSTNAME}" ]]; then
  APPWRITE_HOSTNAME="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
fi
if [[ -z "${APPWRITE_HOSTNAME}" ]]; then
  msg_error "Could not determine this container's IP address; set var_appwrite_hostname to a hostname or IP and re-create."
  exit 1
fi

is_valid_ipv4() {
  local octet
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a parts=()
  local old_ifs="${IFS}"
  IFS='.'
  read -ra parts <<<"$1"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

if is_valid_ipv4 "${APPWRITE_HOSTNAME}"; then
  :
elif [[ ! "${APPWRITE_HOSTNAME}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]; then
  msg_error "Invalid var_appwrite_hostname: ${APPWRITE_HOSTNAME} (expected a bare DNS hostname or IPv4 address, no scheme, port or path)"
  exit 1
fi

# --- Registry digest resolution ----------------------------------------------
# Resolves the manifest digest of one image reference (repo:tag) from
# Docker Hub or GHCR. Used to pin the installer image when the
# operator overrides the version and to digest-pin every image in
# the installer-generated compose file: the generated references are
# version tags (except Traefik, which the installer emits as the
# floating minor tag traefik:3.8), and rewriting each one to
# repo:tag@digest freezes exactly what was resolved at install time.
resolve_image_digest() {
  local ref="$1" repo token digest
  if [[ "${ref}" == ghcr.io/* ]]; then
    repo="${ref#ghcr.io/}"
    repo="${repo%:*}"
    token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" | jq -r '.token // empty')" || return 1
    [[ -n "${token}" ]] || return 1
    digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -H "Authorization: Bearer ${token}" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' "https://ghcr.io/v2/${repo}/manifests/${ref##*:}" | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  else
    repo="${ref%:*}"
    if [[ "${repo}" != */* ]]; then
      repo="library/${repo}"
    fi
    token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" | jq -r '.token // empty')" || return 1
    [[ -n "${token}" ]] || return 1
    digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -H "Authorization: Bearer ${token}" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' "https://registry-1.docker.io/v2/${repo}/manifests/${ref##*:}" | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  fi
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

# --- Appwrite version pin ------------------------------------------------------
# Empty var_appwrite_version installs the pinned release above. Any
# other version is structure-checked here and its installer digest is
# resolved live at install time; it cannot be pre-verified against a
# recorded digest the way the pin is, and says so.
APPWRITE_VERSION="${var_appwrite_version:-${APPWRITE_PINNED_VERSION}}"
if [[ ! "${APPWRITE_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_appwrite_version: ${APPWRITE_VERSION} (expected an Appwrite release version such as ${APPWRITE_PINNED_VERSION})"
  exit 1
fi

if [[ "${APPWRITE_VERSION}" == "${APPWRITE_PINNED_VERSION}" ]]; then
  APPWRITE_DIGEST="${APPWRITE_PINNED_DIGEST}"
else
  msg_warn "var_appwrite_version overrides the pinned Appwrite ${APPWRITE_PINNED_VERSION}; resolving the ${APPWRITE_VERSION} installer digest live from Docker Hub (no recorded digest exists for it)"
  APPWRITE_DIGEST="$(resolve_image_digest "appwrite/appwrite:${APPWRITE_VERSION}")" || {
    msg_error "Could not resolve the Docker Hub digest for Appwrite ${APPWRITE_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Generating Appwrite ${APPWRITE_VERSION} Stack"
install -d -m 0755 "${APPWRITE_DIR}"

# Run the pinned installer image headless. The Docker socket mount is
# what the installer itself asks for: it uses the daemon to detect
# the host path of the /opt/appwrite mount and to check for leftover
# database volumes. The stack it generates is not started here
# (--no-start=true); this installer digest-pins and starts it below
# so the lifecycle matches every other Docker stack in this
# repository. Stdin is closed so the installer can never block on a
# prompt.
if ! docker run --rm \
  --env DO_NOT_TRACK=1 \
  --volume /var/run/docker.sock:/var/run/docker.sock \
  --volume "${APPWRITE_DIR}:/usr/src/code/appwrite:rw" \
  --entrypoint install \
  "appwrite/appwrite:${APPWRITE_VERSION}@${APPWRITE_DIGEST}" \
  --interactive=N \
  --http-port=80 \
  --https-port=443 \
  --database=postgresql \
  --topology=combined \
  --domain="${APPWRITE_HOSTNAME}" \
  --no-start=true </dev/null; then
  msg_error "The Appwrite installer failed to generate the stack (is the in-guest Docker daemon running? Docker-in-LXC needs nesting and keyctl, which ct/appwrite.sh enables by default)"
  exit 1
fi

for generated_file in docker-compose.yml .env clickhouse-config.xml clickhouse-init.sh; do
  if [[ ! -f "${APPWRITE_DIR}/${generated_file}" ]]; then
    msg_error "The Appwrite installer did not generate ${generated_file} in ${APPWRITE_DIR}; refusing to continue with a partial stack"
    exit 1
  fi
done

# The generated .env carries every secret of the installation. The
# installer writes it mode 0644; tighten it to owner-only root access
# and never commit it anywhere. The compose file and the ClickHouse
# config carry no secrets and stay world-readable; the init script
# keeps the executable bit its image entrypoint needs.
chmod 0600 "${APPWRITE_DIR}/.env"
chmod 0644 "${APPWRITE_DIR}/docker-compose.yml" "${APPWRITE_DIR}/clickhouse-config.xml"
chmod 0755 "${APPWRITE_DIR}/clickhouse-init.sh"
msg_ok "Generated Appwrite ${APPWRITE_VERSION} Stack"

# --- Digest-pin the generated stack -------------------------------------------
# The installer emits image references as version tags, with the
# Appwrite services interpolated from _APP_IMAGE and _APP_VERSION in
# the generated .env. Resolve every distinct generated reference to
# its registry digest and rewrite the compose file to repo:tag@digest
# so the stack runs exactly the images resolved here, including the
# floating traefik:3.8 tag, which is frozen to whatever 3.8.x digest
# is current at install time. The resolved pins are also recorded in
# /opt/appwrite/image-pins.txt (references and digests only, no
# secrets) for later audit. Any resolution failure aborts the install
# before anything is started rather than silently running unpinned
# tags. The rewrite itself is done by a small Python helper shared
# with the updater; it expands the same interpolation the same way
# and writes the compose file only when every reference resolved.
install -d -m 0755 /usr/local/libexec
cat >/usr/local/libexec/appwrite-pin-compose.py <<'PYEOF'
#!/usr/bin/env python3
# Usage: appwrite-pin-compose.py <docker-compose.yml> <.env> <digest-map.tsv>
# Rewrites every image reference in the compose file to
# repo:tag@digest using the map (one repo:tag<TAB>sha256:... per
# line). The Appwrite interpolation emitted by the installer
# (${_APP_IMAGE...}:${_APP_VERSION...} plus an optional suffix such
# as -worker-mails) is expanded with the _APP_VERSION from the env
# file before lookup. References that already carry a digest are
# left unchanged. The compose file is written back only after every
# reference resolved; a missing entry exits non-zero and leaves the
# file untouched.
import re
import sys


def env_version(path):
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            match = re.match(r'_APP_VERSION="?([^"\s]+)"?', line)
            if match:
                return match.group(1).strip()
    return None


def main():
    if len(sys.argv) != 4:
        sys.stderr.write("usage: appwrite-pin-compose.py <compose> <.env> <map>\n")
        return 2
    compose_path, env_path, map_path = sys.argv[1], sys.argv[2], sys.argv[3]
    version = env_version(env_path)
    if not version:
        sys.stderr.write("could not read _APP_VERSION from the env file\n")
        return 1
    digests = {}
    with open(map_path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                ref, digest = line.split("\t", 1)
                digests[ref] = digest
    with open(compose_path, encoding="utf-8") as handle:
        lines = handle.readlines()
    out = []
    for line in lines:
        match = re.match(r"^(\s*image:\s*)(\S+)\s*$", line.rstrip("\n"))
        if not match or "@sha256:" in match.group(2):
            out.append(line)
            continue
        prefix, value = match.groups()
        if value.startswith("${_APP_IMAGE"):
            end = value.find("}", value.find("}") + 1)
            suffix = value[end + 1:]
            concrete = "appwrite/appwrite:" + version + suffix
        else:
            concrete = value
        digest = digests.get(concrete)
        if digest is None:
            sys.stderr.write("no digest resolved for " + concrete + "\n")
            return 1
        out.append(prefix + concrete + "@" + digest + "\n")
    with open(compose_path, "w", encoding="utf-8") as handle:
        handle.writelines(out)
    return 0


if __name__ == "__main__":
    result = main()
    if result:
        raise RuntimeError("appwrite-pin-compose failed")
PYEOF
chmod 0755 /usr/local/libexec/appwrite-pin-compose.py

build_digest_map() {
  local compose_file="$1" env_file="$2" map_file="$3"
  local version="" raw="" concrete="" rest="" digest=""
  version="$(grep -m 1 '^_APP_VERSION=' "${env_file}" 2>/dev/null | cut -d '=' -f 2- | tr -d '" \r' || true)"
  [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  : >"${map_file}" || return 1
  while IFS= read -r raw; do
    [[ -n "${raw}" ]] || continue
    concrete="${raw%%@*}"
    if [[ "${concrete}" == *'_APP_IMAGE'* ]]; then
      rest="${concrete#*\}}"
      rest="${rest#*\}}"
      concrete="appwrite/appwrite:${version}${rest}"
    fi
    digest="$(resolve_image_digest "${concrete}")" || return 1
    printf '%s\t%s\n' "${concrete}" "${digest}" >>"${map_file}" || return 1
  done < <(grep -E '^[[:space:]]+image:' "${compose_file}" | awk '{print $2}' | sort -u)
}

digest_pin_compose() {
  local dir="$1"
  local map_file=""
  map_file="$(mktemp)" || return 1
  if ! build_digest_map "${dir}/docker-compose.yml" "${dir}/.env" "${map_file}"; then
    rm -f "${map_file}"
    return 1
  fi
  if ! python3 /usr/local/libexec/appwrite-pin-compose.py \
    "${dir}/docker-compose.yml" "${dir}/.env" "${map_file}"; then
    rm -f "${map_file}"
    return 1
  fi
  rm -f "${map_file}"
  docker compose -p appwrite --project-directory "${dir}" config --quiet || return 1
  docker compose -p appwrite --project-directory "${dir}" config --images 2>/dev/null |
    sort -u >"${dir}/image-pins.txt" || return 1
  chmod 0644 "${dir}/image-pins.txt"
}

msg_info "Digest-Pinning Appwrite Images"
if ! digest_pin_compose "${APPWRITE_DIR}"; then
  msg_error "Could not digest-pin every generated Appwrite image; refusing to start unpinned (generated files are in ${APPWRITE_DIR}, check the network paths to Docker Hub and GHCR and re-create)"
  exit 1
fi
msg_ok "Digest-Pinned Appwrite Images"

msg_info "Creating Appwrite Updater"
# appwrite-update is the one path install and /usr/bin/update share.
# It resolves the target release and its installer digest, backs up
# the current compose and env files, re-runs the pinned installer in
# upgrade mode (which preserves the generated secrets, backs up the
# previous files in place with a timestamp suffix, and regenerates
# the stack for the new version), digest-pins the regenerated stack,
# pulls every image before stopping anything, restarts the stack,
# waits for the API health endpoint, and runs the upstream database
# migration. Failures before the migration step restore the backed-up
# files and leave the old stack running; after the migration step a
# partially migrated database cannot be read by the older release, so
# the new pin is left live with recovery instructions instead of a
# silent downgrade. Named volumes are never removed (no down -v
# anywhere in this script).
cat <<'EOF' >/usr/local/bin/appwrite-update
#!/usr/bin/env bash
# Usage: appwrite-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
appwrite_dir="/opt/appwrite"
compose_file="${appwrite_dir}/docker-compose.yml"
env_file="${appwrite_dir}/.env"
pin_helper="/usr/local/libexec/appwrite-pin-compose.py"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Appwrite Compose installation found under /opt/appwrite" >&2
  exit 1
}
[[ -x "${pin_helper}" ]] || {
  echo "ERROR: ${pin_helper} is missing; reinstall the container instead of updating blind" >&2
  exit 1
}

env_value() {
  local key="$1" value=""
  value="$(sed -n "s/^${key}=\"\([^\"]*\)\".*/\1/p" "${env_file}" | head -n 1)"
  if [[ -z "${value}" ]]; then
    value="$(sed -n "s/^${key}=\([^\"].*\)$/\1/p" "${env_file}" | head -n 1)"
  fi
  printf '%s\n' "${value}"
}

current="$(env_value _APP_VERSION)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Appwrite version from ${env_file}; refusing to update blind" >&2
  exit 1
}
domain="$(env_value _APP_DOMAIN)"
http_port="$(env_value _APP_HTTP_PORT)"
https_port="$(env_value _APP_HTTPS_PORT)"
[[ -n "${domain}" ]] || domain="localhost"
[[ "${http_port}" =~ ^[0-9]+$ ]] || http_port="80"
[[ "${https_port}" =~ ^[0-9]+$ ]] || https_port="443"

compose() {
  docker compose -p appwrite --project-directory "${appwrite_dir}" -f "${compose_file}" "$@"
}

resolve_image_digest() {
  local ref="$1" repo token digest
  if [[ "${ref}" == ghcr.io/* ]]; then
    repo="${ref#ghcr.io/}"
    repo="${repo%:*}"
    token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" | jq -r '.token // empty')" || return 1
    [[ -n "${token}" ]] || return 1
    digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -H "Authorization: Bearer ${token}" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' "https://ghcr.io/v2/${repo}/manifests/${ref##*:}" | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  else
    repo="${ref%:*}"
    if [[ "${repo}" != */* ]]; then
      repo="library/${repo}"
    fi
    token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" | jq -r '.token // empty')" || return 1
    [[ -n "${token}" ]] || return 1
    digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -H "Authorization: Bearer ${token}" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' "https://registry-1.docker.io/v2/${repo}/manifests/${ref##*:}" | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  fi
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

build_digest_map() {
  local map_file="$1"
  local gen_version="" raw="" concrete="" rest="" digest=""
  gen_version="$(grep -m 1 '^_APP_VERSION=' "${env_file}" 2>/dev/null | cut -d '=' -f 2- | tr -d '" \r' || true)"
  [[ "${gen_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  : >"${map_file}" || return 1
  while IFS= read -r raw; do
    [[ -n "${raw}" ]] || continue
    concrete="${raw%%@*}"
    if [[ "${concrete}" == *'_APP_IMAGE'* ]]; then
      rest="${concrete#*\}}"
      rest="${rest#*\}}"
      concrete="appwrite/appwrite:${gen_version}${rest}"
    fi
    digest="$(resolve_image_digest "${concrete}")" || return 1
    printf '%s\t%s\n' "${concrete}" "${digest}" >>"${map_file}" || return 1
  done < <(grep -E '^[[:space:]]+image:' "${compose_file}" | awk '{print $2}' | sort -u)
}

digest_pin_compose() {
  local map_file=""
  map_file="$(mktemp)" || return 1
  if ! build_digest_map "${map_file}"; then
    rm -f "${map_file}"
    return 1
  fi
  if ! python3 "${pin_helper}" "${compose_file}" "${env_file}" "${map_file}"; then
    rm -f "${map_file}"
    return 1
  fi
  rm -f "${map_file}"
  compose config --quiet || return 1
  compose config --images 2>/dev/null | sort -u >"${appwrite_dir}/image-pins.txt" || return 1
  chmod 0644 "${appwrite_dir}/image-pins.txt"
}

wait_for_ready() {
  local budget="$1" deadline=""
  deadline=$(($(date +%s) + budget))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 -H "Host: ${domain}" http://127.0.0.1/v1/health/version >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://api.github.com/repos/appwrite/appwrite/releases/latest | jq -r '.tag_name // empty')"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve an Appwrite release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet appwrite 2>/dev/null; then
    if ! wait_for_ready 120; then
      echo "Appwrite ${version} is installed but the API is not answering; restarting once"
      systemctl restart appwrite || {
        echo "ERROR: restarting the appwrite service failed; see journalctl -u appwrite" >&2
        exit 1
      }
      wait_for_ready 600 || {
        echo "ERROR: Appwrite ${version} did not become ready after restart; see journalctl -u appwrite" >&2
        exit 1
      }
    fi
    echo "Appwrite ${version} is already installed and ready"
  else
    echo "Appwrite ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Upstream database upgrades are one-way: never move to an older tag
# than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Appwrite ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new installer digest before touching the running stack;
# anything unparseable fails closed and leaves the installed version
# running.
digest="$(resolve_image_digest "appwrite/appwrite:${version}")" || {
  echo "ERROR: could not resolve the Docker Hub digest for Appwrite ${version}; leaving ${current} unchanged" >&2
  exit 1
}

backup_dir="$(mktemp -d)"
trap 'rm -rf "${backup_dir}"' EXIT
cp -a "${env_file}" "${compose_file}" "${backup_dir}/"
for extra_file in clickhouse-config.xml clickhouse-init.sh image-pins.txt; do
  if [[ -f "${appwrite_dir}/${extra_file}" ]]; then
    cp -a "${appwrite_dir}/${extra_file}" "${backup_dir}/"
  fi
done

restore_files() {
  cp -a "${backup_dir}/.env" "${env_file}"
  cp -a "${backup_dir}/docker-compose.yml" "${compose_file}"
  for extra_file in clickhouse-config.xml clickhouse-init.sh image-pins.txt; do
    if [[ -f "${backup_dir}/${extra_file}" ]]; then
      cp -a "${backup_dir}/${extra_file}" "${appwrite_dir}/${extra_file}"
    fi
  done
  echo "Restored the Appwrite ${current} compose and env files in ${appwrite_dir}" >&2
}

was_active=0
if systemctl is-active --quiet appwrite 2>/dev/null; then
  was_active=1
fi

echo "Updating Appwrite ${current} -> ${version}"
# Regenerate the stack with the new pinned installer in upgrade mode.
# The upgrade preserves the existing database engine, domain, ports
# and every generated secret, and writes timestamped .backup copies
# of the previous compose and env files next to the new ones. The
# running containers are not touched by generation, and --no-start
# keeps the installer from starting the new stack itself.
if ! docker run --rm \
  --env DO_NOT_TRACK=1 \
  --volume /var/run/docker.sock:/var/run/docker.sock \
  --volume "${appwrite_dir}:/usr/src/code/appwrite:rw" \
  --entrypoint upgrade \
  "appwrite/appwrite:${version}@${digest}" \
  --interactive=N \
  --http-port="${http_port}" \
  --https-port="${https_port}" \
  --topology=combined \
  --domain="${domain}" \
  --no-start=true </dev/null; then
  restore_files
  echo "ERROR: generating the Appwrite ${version} stack with the installer failed; restored ${current} files and left the running stack unchanged" >&2
  exit 1
fi
chmod 0600 "${env_file}"

if ! digest_pin_compose; then
  restore_files
  echo "ERROR: could not digest-pin the generated Appwrite ${version} stack; restored ${current} files and left the running stack unchanged" >&2
  exit 1
fi

# Pull-before-stop: fetch every new image while the old stack is
# still serving. A pull failure restores the old files with the old
# containers untouched.
if ! compose pull; then
  restore_files
  echo "ERROR: pulling Appwrite ${version} images failed; restored ${current} files and left the running stack unchanged" >&2
  exit 1
fi

# From here the database migration runs, and a migrated database
# cannot be read by the older release: if it or the restart fails,
# leave the new pin live and point at the pre-update backups instead
# of silently downgrading the tag. Volumes are preserved throughout;
# the stack is only ever stopped with a plain compose down.
if [[ "${was_active}" == "1" ]]; then
  systemctl stop appwrite || {
    echo "ERROR: stopping the appwrite service failed; see journalctl -u appwrite" >&2
    exit 1
  }
else
  compose down --remove-orphans || {
    echo "ERROR: stopping the Appwrite ${current} containers failed" >&2
    exit 1
  }
fi

if [[ "${was_active}" == "1" ]]; then
  systemctl start appwrite || {
    echo "ERROR: starting the appwrite service on ${version} failed; see journalctl -u appwrite" >&2
    exit 1
  }
else
  compose up -d --remove-orphans || {
    echo "ERROR: starting Appwrite ${version} failed; see journalctl -u appwrite" >&2
    exit 1
  }
fi
wait_for_ready 600 || {
  echo "ERROR: Appwrite ${version} did not become ready on the HTTP port; see journalctl -u appwrite and docker compose -f ${compose_file} logs" >&2
  exit 1
}

# The upstream migration step, run exactly the way the installer's
# own upgrade flow runs it once the new containers answer.
if ! docker exec appwrite migrate; then
  echo "ERROR: the Appwrite ${version} database migration failed; the new pin is left in ${env_file} because a partially migrated database cannot be assumed readable by ${current} - restore ${appwrite_dir} (including its timestamped .backup files) and the appwrite volumes from your pre-update backup before downgrading manually" >&2
  exit 1
fi
wait_for_ready 120 || {
  echo "ERROR: Appwrite ${version} did not answer after the database migration; see journalctl -u appwrite and docker compose -f ${compose_file} logs" >&2
  exit 1
}
echo "Updated Appwrite to ${version}"
EOF
chmod +x /usr/local/bin/appwrite-update
msg_ok "Created Appwrite Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/appwrite.service <<'EOF'
[Unit]
Description=Appwrite backend (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/appwrite
ExecStart=/usr/bin/docker compose -p appwrite --project-directory /opt/appwrite up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p appwrite --project-directory /opt/appwrite down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Appwrite Docker Images"
cd "${APPWRITE_DIR}" || exit 1
$STD docker compose -p appwrite pull
msg_ok "Pulled Appwrite Docker Images"

msg_info "Starting Appwrite Service"
$STD systemctl enable --now appwrite
msg_ok "Started Appwrite Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until the
# API health endpoint answers through Traefik with the configured
# domain as Host header — the same probe the generated compose
# healthcheck for the appwrite service uses — before claiming
# success. First start includes database and ClickHouse
# initialisation, hence the generous budget.
msg_info "Waiting for Appwrite services"
services_ready=0
deadline=$(($(date +%s) + 900))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 -H "Host: ${APPWRITE_HOSTNAME}" http://127.0.0.1/v1/health/version >/dev/null 2>&1; then
    services_ready=1
    break
  fi
  sleep 5
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "Appwrite services did not become ready (check: journalctl -u appwrite -n 50; docker compose -p appwrite logs)"
  exit 1
fi
msg_ok "Appwrite services are ready"

msg_info "Next step: register the first administrator account in the Console at http://${APPWRITE_HOSTNAME}/console (the first account creates the organization)"

motd_ssh
customize
cleanup_lxc
