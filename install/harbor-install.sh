#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://goharbor.io

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Harbor v2.15.5 publishes amd64 images only (verified on Docker Hub:
# goharbor/harbor-core:v2.15.5 and siblings carry amd64 manifests only), so
# refuse other architectures before downloading the 784 MB installer.
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64) ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m) (Harbor releases are amd64-only)"
  exit 1
  ;;
esac

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; Harbor needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

HARBOR_INSTALL_DIR="/opt/harbor"
HARBOR_DATA_DIR="/data"
HARBOR_YML="${HARBOR_INSTALL_DIR}/harbor.yml"

# --- Harbor hostname ---------------------------------------------------------
# hostname is the address clients use for the portal, the API and docker
# login/push/pull. Upstream's prepare refuses localhost, 127.0.0.1 and its
# own template placeholder, so fail here with the same rules spelled out
# instead of inside prepare. Default: this container's first IPv4 address;
# override with VAR_HARBOR_HOSTNAME=<fqdn-you-own> (DNS A record first).
HARBOR_HOSTNAME_VALUE="${VAR_HARBOR_HOSTNAME:-}"
if [[ -z "${HARBOR_HOSTNAME_VALUE}" ]]; then
  HARBOR_HOSTNAME_VALUE="$(hostname -I | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print $i; exit } }')"
fi
if [[ -z "${HARBOR_HOSTNAME_VALUE}" ]]; then
  msg_error "Could not determine this container's IP address; set VAR_HARBOR_HOSTNAME to a hostname or IPv4 address and re-create."
  exit 1
fi
case "${HARBOR_HOSTNAME_VALUE,,}" in
localhost | 127.0.0.1 | reg.mydomain.com)
  msg_error "Invalid VAR_HARBOR_HOSTNAME: ${HARBOR_HOSTNAME_VALUE} (Harbor refuses loopback and placeholder hostnames; it must be reachable by external clients)"
  exit 1
  ;;
*)
  ;;
esac
if [[ ! "${HARBOR_HOSTNAME_VALUE}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
  msg_error "Invalid VAR_HARBOR_HOSTNAME: ${HARBOR_HOSTNAME_VALUE} (expected a bare hostname or IPv4 address, no scheme, port or path; IPv6 hosts: use a DNS name)"
  exit 1
fi
HARBOR_HOSTNAME_IS_IPV4=0
if [[ "${HARBOR_HOSTNAME_VALUE}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
  HARBOR_HOSTNAME_IS_IPV4=1
  for _octet in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
    ((10#${_octet} <= 255)) || {
      msg_error "Invalid VAR_HARBOR_HOSTNAME: ${HARBOR_HOSTNAME_VALUE} (not a valid IPv4 address)"
      exit 1
    }
  done
fi

# --- Harbor version pin ------------------------------------------------------
# Pinned to v2.15.5 (verified live against the upstream release assets).
# GitHub publishes a SHA-256 digest for every release asset; the SHA-256
# recorded here is that digest for the pinned offline installer (checked
# against the downloaded tarball). An operator override
# (VAR_HARBOR_VERSION) is verified against the asset digest published
# with that release instead, and says so.
HARBOR_VERSION="${VAR_HARBOR_VERSION:-2.15.5}"
if [[ ! "${HARBOR_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid VAR_HARBOR_VERSION: ${HARBOR_VERSION} (expected a Harbor version such as 2.15.5)"
  exit 1
fi
PINNED_VERSION="2.15.5"
PINNED_OFFLINE_SHA256="18f9d4c47ad603743591e814b6c32136532ba7670132a94f4d9661f0fe46882c"
HARBOR_TARBALL="harbor-offline-installer-v${HARBOR_VERSION}.tgz"
HARBOR_RELEASE_BASE="https://github.com/goharbor/harbor/releases/download/v${HARBOR_VERSION}"

msg_info "Creating Harbor Updater"
# harbor-update is the one path install and /usr/bin/update share: it
# resolves the target release, downloads and SHA-256-verifies the offline
# installer, loads its images and runs upstream's prepare with the
# preserved harbor.yml BEFORE stopping the running Harbor, then swaps the
# generated configuration, restarts and verifies health. harbor.yml (which
# holds the hostname, the generated admin/database secrets and the data
# volume) is never rewritten by updates.
cat <<'UPDATER_EOF' >/usr/local/bin/harbor-update
#!/usr/bin/env bash
# Usage: harbor-update [latest | <version> | v<version>]
set -euo pipefail

requested="${1:-latest}"
version=""
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../tag/v<version>) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
    --max-time 60 https://api.github.com/repos/goharbor/harbor/releases/latest \
    2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1 || true)"
  version="${tag#v}"
  if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    location="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
      --connect-timeout 30 --max-time 60 \
      https://github.com/goharbor/harbor/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | tr -d '\r' || true)"
    version="$(grep -oP '/tag/v\K[0-9]+\.[0-9]+\.[0-9]+' \
      <<<"${location}" | head -n 1 || true)"
  fi
else
  version="${requested#v}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Harbor release version from '${requested}'; refusing to update" >&2
  exit 1
}

install_dir="/opt/harbor"
[[ -f "${install_dir}/harbor.yml" ]] || {
  echo "ERROR: ${install_dir}/harbor.yml not found; no Harbor installation here" >&2
  exit 1
}
[[ -f "${install_dir}/docker-compose.yml" ]] || {
  echo "ERROR: ${install_dir}/docker-compose.yml not found; no Harbor installation here" >&2
  exit 1
}
[[ "$(dpkg --print-architecture 2>/dev/null || echo '')" == "amd64" ]] || {
  echo "ERROR: Harbor releases are amd64-only; refusing to update on this architecture" >&2
  exit 1
}

# Serialize the whole update: two concurrent harbor-update runs must
# never interleave staging, restart and the version-marker write (the
# loser could overwrite the winner's marker while the winner's release
# keeps running). The lock is held on fd 9 until this process exits.
exec 9>"${install_dir}/.harbor-update.lock"
if ! flock -n 9; then
  echo "ERROR: another harbor-update is already running; refusing to run concurrently" >&2
  exit 1
fi

# The staged version is read from the installed Compose configuration,
# independently of .harbor-version: that marker records the last
# *successful* update, so after a failed update it can describe older
# files than the ones now staged in ${install_dir}. Using the marker
# alone would misclassify the staged release (and could report the old
# version healthy while the new one is installed and running).
staged="$(grep -oP 'goharbor/harbor-core:\Kv?[0-9][0-9.]*' \
  "${install_dir}/docker-compose.yml" | head -n 1 | sed 's/^v//' || true)"
[[ "${staged}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the staged Harbor version from ${install_dir}/docker-compose.yml; refusing to update" >&2
  exit 1
}
marker=""
if [[ -f "${install_dir}/.harbor-version" ]]; then
  marker="$(tr -d '[:space:]' <"${install_dir}/.harbor-version")"
fi
current="${staged}"

# Restart intent persisted across a failed update: set when this
# updater stopped (or failed to restart) a Harbor that should be
# running, cleared once it runs healthily again. An inactive unit with
# no intent file was stopped intentionally by the operator; one with
# intent must be started on retry instead of being reported as an
# intentionally stopped success.
should_run_file="${install_dir}/.harbor-should-run"
mark_should_run() {
  printf '1\n' >"${should_run_file}" || true
}
clear_should_run() {
  rm -f "${should_run_file}" || true
}
should_run_intent() {
  [[ -f "${should_run_file}" && "$(tr -d '[:space:]' <"${should_run_file}")" == "1" ]]
}

version_lt() {
  local _a _b _i
  read -ra _a <<<"${1//./ }"
  read -ra _b <<<"${2//./ }"
  for _i in 0 1 2; do
    if ((10#${_a[_i]} < 10#${_b[_i]})); then
      return 0
    elif ((10#${_a[_i]} > 10#${_b[_i]})); then
      return 1
    fi
  done
  return 1
}

# A downgrade onto staged files is never safe blind: a newer release
# may already have migrated the database in /data, which an older
# release cannot run on. This also rejects the stale-marker case (the
# marker still records the pre-update version while newer files are
# staged) instead of reporting the old version healthy.
if [[ "${version}" != "${staged}" ]] && version_lt "${version}" "${staged}"; then
  echo "ERROR: refusing to downgrade Harbor ${staged} -> ${version} (staged files are ${staged})" >&2
  if [[ -n "${marker}" && "${marker}" != "${staged}" ]]; then
    echo "NOTE: .harbor-version records ${marker} (last successful update) but ${staged} is staged; re-run harbor-update ${staged} to complete it, or restore the pre-upgrade /data backup before any downgrade" >&2
  else
    echo "NOTE: if the database in /data was migrated by ${staged}, restore the pre-upgrade /data backup before downgrading files" >&2
  fi
  exit 1
fi

wait_healthy() {
  # Harbor's component-health endpoint: require HTTP 200 AND an overall
  # "healthy" status. A bare HTTP answer from / (the static portal) or
  # a 502 satisfies neither and can hide an unhealthy core/registry.
  local _attempt _code _body _status
  for _attempt in {1..72}; do
    _body="$(curl -sk --proto '=https' --proto-redir '=https' --connect-timeout 5 --max-time 10 \
      -w '\n%{http_code}' https://127.0.0.1/api/v2.0/health 2>/dev/null || true)"
    _code="${_body##*$'\n'}"
    _status="$(printf '%s' "${_body}" | tr -d ' \t\r\n' | grep -o '"status":"[^"]*"' | head -n 1 || true)"
    if [[ "${_code}" == "200" && "${_status}" == '"status":"healthy"' ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${staged}" == "${version}" ]]; then
  # The staged files can already match after an update that failed its
  # health check (that path leaves the new files live). Verify the
  # running deployment before reporting success.
  if ! systemctl is-active --quiet harbor 2>/dev/null; then
    if should_run_intent; then
      echo "Harbor ${version} was left stopped by a failed update; starting it"
      if ! systemctl start harbor; then
        echo "ERROR: failed to start harbor on ${version}; see journalctl -u harbor. Re-run harbor-update ${version} to retry." >&2
        exit 1
      fi
      if ! wait_healthy; then
        echo "ERROR: Harbor ${version} did not become healthy; see journalctl -u harbor. Re-run harbor-update ${version} to retry." >&2
        exit 1
      fi
      clear_should_run
      printf '%s\n' "${version}" >"${install_dir}/.harbor-version"
      echo "Harbor ${version} is already installed and healthy"
      exit 0
    fi
    echo "Harbor ${version} is already installed (service intentionally stopped; not started)"
    exit 0
  fi
  # The running core container can still carry older images (a load or
  # restart failed last time) and report healthy on that old code. Compare
  # the running core image with the expected one and repair onto it.
  expected_image_id="$(docker image inspect --format '{{.Id}}' \
    "goharbor/harbor-core:v${version}" 2>/dev/null || true)"
  running_container="$(cd "${install_dir}" && docker compose ps -q core 2>/dev/null |
    head -n 1 || true)"
  running_image_id=""
  if [[ -n "${running_container}" ]]; then
    running_image_id="$(docker inspect --format '{{.Image}}' \
      "${running_container}" 2>/dev/null || true)"
  fi
  if [[ -z "${expected_image_id}" || "${running_image_id}" != "${expected_image_id}" ]]; then
    echo "Running Harbor core image does not match ${version}; loading images and restarting"
    if [[ -f "${install_dir}/harbor.v${version}.tar.gz" ]]; then
      docker load -i "${install_dir}/harbor.v${version}.tar.gz" >/dev/null || {
        echo "ERROR: loading Harbor ${version} images failed; see journalctl -u harbor" >&2
        exit 1
      }
    else
      (cd "${install_dir}" && docker compose pull) || {
        echo "ERROR: pulling goharbor/harbor-core:v${version} failed; see journalctl -u harbor" >&2
        exit 1
      }
    fi
    systemctl restart harbor || {
      mark_should_run
      echo "ERROR: failed to restart harbor on ${version}; see journalctl -u harbor. Re-run harbor-update ${version} to retry." >&2
      exit 1
    }
  fi
  if ! wait_healthy; then
    echo "Harbor ${version} is not healthy; restarting the harbor service"
    systemctl restart harbor || {
      mark_should_run
      echo "ERROR: failed to restart harbor on ${version}; see journalctl -u harbor. Re-run harbor-update ${version} to retry." >&2
      exit 1
    }
    if ! wait_healthy; then
      echo "ERROR: Harbor ${version} did not become healthy; see journalctl -u harbor" >&2
      exit 1
    fi
  fi
  clear_should_run
  printf '%s\n' "${version}" >"${install_dir}/.harbor-version"
  echo "Harbor ${version} is already installed and healthy"
  exit 0
fi

echo "Updating Harbor ${current} -> ${version}"
echo "NOTE: back up /data before upgrading if you have not already; Harbor migrates its database on first start of the new release and an older release cannot run on a newer database."

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

tarball="harbor-offline-installer-v${version}.tgz"
release_base="https://github.com/goharbor/harbor/releases/download/v${version}"
# Fetch and verify BEFORE stopping the running Harbor: a failed download
# or checksum must never leave Harbor stopped.
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 -o "${work_dir}/${tarball}" "${release_base}/${tarball}"; then
  echo "ERROR: download of ${tarball} failed; Harbor ${current} left running" >&2
  exit 1
fi
if [[ "${version}" == "2.15.5" ]]; then
  expected_sha256="18f9d4c47ad603743591e814b6c32136532ba7670132a94f4d9661f0fe46882c"
else
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 60 -o "${work_dir}/release.json" \
    "https://api.github.com/repos/goharbor/harbor/releases/tags/v${version}"; then
    echo "ERROR: download of the release metadata failed; Harbor ${current} left running" >&2
    exit 1
  fi
  expected_sha256="$(tr -d '[:space:]' <"${work_dir}/release.json" |
    grep -oP "\"name\":\"${tarball}\".*?\"digest\":\"sha256:\K[0-9a-f]{64}" | head -n 1 || true)"
  [[ "${expected_sha256}" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: release v${version} publishes no SHA-256 digest for ${tarball}; refusing to update" >&2
    exit 1
  }
fi
if ! printf '%s  %s\n' "${expected_sha256}" "${work_dir}/${tarball}" | sha256sum -c --quiet -; then
  echo "ERROR: SHA-256 verification failed for ${tarball}; Harbor ${current} left running" >&2
  exit 1
fi
echo "Downloaded and verified ${tarball}"

mkdir -p "${work_dir}/pkg"
if ! tar -xzf "${work_dir}/${tarball}" -C "${work_dir}/pkg"; then
  echo "ERROR: extracting ${tarball} failed; Harbor ${current} left running" >&2
  exit 1
fi
pkg_dir="${work_dir}/pkg/harbor"
for required in install.sh prepare common.sh harbor.yml.tmpl LICENSE "harbor.v${version}.tar.gz"; do
  [[ -f "${pkg_dir}/${required}" ]] || {
    echo "ERROR: ${tarball} is missing ${required}; refusing to update" >&2
    exit 1
  }
done

# Load the new images and run upstream's prepare against the preserved
# harbor.yml while the current Harbor is still serving. prepare reuses
# the existing secrets and certificates under /data, so this cannot
# disturb the running instance; a failure here leaves it untouched.
echo "Loading Harbor ${version} images"
if ! docker load -i "${pkg_dir}/harbor.v${version}.tar.gz" >/dev/null; then
  echo "ERROR: loading Harbor ${version} images failed; Harbor ${current} left running" >&2
  exit 1
fi
cp -a "${install_dir}/harbor.yml" "${pkg_dir}/harbor.yml" || {
  echo "ERROR: could not stage the preserved harbor.yml; Harbor ${current} left running" >&2
  exit 1
}
chmod 0600 "${pkg_dir}/harbor.yml" || true
echo "Preparing Harbor ${version} configuration"
if ! (cd "${pkg_dir}" && ./prepare --with-trivy); then
  echo "ERROR: Harbor ${version} prepare failed; Harbor ${current} left running" >&2
  exit 1
fi
grep -qF "image: goharbor/harbor-core:v${version}" "${pkg_dir}/docker-compose.yml" || {
  echo "ERROR: prepared docker-compose.yml does not pin goharbor/harbor-core:v${version}; Harbor ${current} left running" >&2
  exit 1
}
grep -qF "image: goharbor/trivy-adapter-photon:" "${pkg_dir}/docker-compose.yml" || {
  echo "ERROR: prepared docker-compose.yml is missing the trivy-adapter service; Harbor ${current} left running" >&2
  exit 1
}

# Back up the generated configuration so a failed swap can be rolled back
# before anything new has started (and possibly migrated the database).
cp -a "${install_dir}/docker-compose.yml" "${work_dir}/docker-compose.yml.bak" || {
  echo "ERROR: could not back up docker-compose.yml; Harbor ${current} left running" >&2
  exit 1
}
cp -a "${install_dir}/common" "${work_dir}/common.bak" || {
  echo "ERROR: could not back up the generated config; Harbor ${current} left running" >&2
  exit 1
}

harbor_was_active=0
if systemctl is-active --quiet harbor 2>/dev/null; then
  harbor_was_active=1
fi
# An inactive unit is not necessarily intentionally stopped: a previous
# failed update may have left Harbor stopped with should-run intent.
# Preserve that intent here so the staged release is started (and a
# failure re-records intent) instead of being reported as staged-only.
harbor_should_run="${harbor_was_active}"
if should_run_intent; then
  harbor_should_run=1
fi

rollback_swap() {
  rm -rf "${install_dir}/common" || true
  cp -a "${work_dir}/docker-compose.yml.bak" "${install_dir}/docker-compose.yml" || true
  cp -a "${work_dir}/common.bak" "${install_dir}/common" || true
  if [[ "${harbor_should_run}" -eq 1 ]]; then
    systemctl start harbor || true
  fi
}

if [[ "${harbor_was_active}" -eq 1 ]]; then
  echo "Stopping Harbor ${current}"
  if ! systemctl stop harbor; then
    echo "ERROR: failed to stop harbor; aborting update with ${current} untouched" >&2
    exit 1
  fi
fi

echo "Installing Harbor ${version} configuration"
if ! rm -f "${install_dir}/harbor.v"*.tar.gz ||
  ! cp -a "${pkg_dir}/." "${install_dir}/"; then
  echo "ERROR: installing the Harbor ${version} configuration failed; restoring ${current}" >&2
  rollback_swap
  exit 1
fi

# From here the new release is staged: once it starts it may migrate the
# database in /data, and an older release cannot run on a newer database.
# If the start or health check fails, leave the new files in place (a
# retry of this update repairs from here) instead of downgrading blindly.
if [[ "${harbor_should_run}" -eq 1 ]]; then
  if ! systemctl start harbor; then
    mark_should_run
    echo "ERROR: failed to start harbor on ${version}; see journalctl -u harbor. Re-run harbor-update ${version} to retry." >&2
    exit 1
  fi
  if ! wait_healthy; then
    echo "ERROR: Harbor ${version} did not become healthy; see journalctl -u harbor. If its database was migrated, restore the pre-upgrade /data backup before downgrading files. Re-running harbor-update ${version} retries from the staged files." >&2
    exit 1
  fi
else
  echo "Harbor ${version} staged (service intentionally stopped; not started)"
fi

clear_should_run
printf '%s\n' "${version}" >"${install_dir}/.harbor-version"
echo "Updated Harbor to ${version}"
UPDATER_EOF
chmod +x /usr/local/bin/harbor-update
msg_ok "Created Harbor Updater"

msg_info "Downloading Harbor ${HARBOR_VERSION} Offline Installer"
# Downloads land in a scratch directory and are verified before anything
# is installed into /opt/harbor.
harbor_download_dir="$(mktemp -d)"
# catch_errors (above) installed core's on_exit as the EXIT trap; it writes
# the container failure artifact and must keep running. Chain the scratch
# cleanup in front of it instead of replacing the trap, preserving the
# exit status on_exit reads on entry ($?): save it, clean up with errexit
# off, restore it via the subshell, then call on_exit.
_harbor_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${harbor_download_dir}"
  (exit "$_rc")
  on_exit
}
trap _harbor_install_exit EXIT
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 \
  -o "${harbor_download_dir}/${HARBOR_TARBALL}" "${HARBOR_RELEASE_BASE}/${HARBOR_TARBALL}"

if [[ "${HARBOR_VERSION}" == "${PINNED_VERSION}" ]]; then
  expected_sha256="${PINNED_OFFLINE_SHA256}"
else
  msg_warn "VAR_HARBOR_VERSION overrides the pinned release; verifying against the SHA-256 asset digest published with release v${HARBOR_VERSION}"
  curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${harbor_download_dir}/release.json" \
    "https://api.github.com/repos/goharbor/harbor/releases/tags/v${HARBOR_VERSION}"
  expected_sha256="$(tr -d '[:space:]' <"${harbor_download_dir}/release.json" |
    grep -oP "\"name\":\"${HARBOR_TARBALL}\".*?\"digest\":\"sha256:\K[0-9a-f]{64}" | head -n 1 || true)"
  if [[ ! "${expected_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "The GitHub release v${HARBOR_VERSION} publishes no SHA-256 digest for ${HARBOR_TARBALL}; refusing to install"
    exit 1
  fi
fi
printf '%s  %s\n' "${expected_sha256}" "${harbor_download_dir}/${HARBOR_TARBALL}" | sha256sum -c --quiet - || {
  msg_error "SHA-256 verification failed for ${HARBOR_TARBALL}; refusing to install"
  exit 1
}
msg_ok "Downloaded and verified Harbor ${HARBOR_VERSION} installer"

msg_info "Installing Harbor ${HARBOR_VERSION}"
mkdir -p "${harbor_download_dir}/pkg"
tar -xzf "${harbor_download_dir}/${HARBOR_TARBALL}" -C "${harbor_download_dir}/pkg"
harbor_pkg_dir="${harbor_download_dir}/pkg/harbor"
for required in install.sh prepare common.sh harbor.yml.tmpl LICENSE "harbor.v${HARBOR_VERSION}.tar.gz"; do
  if [[ ! -f "${harbor_pkg_dir}/${required}" ]]; then
    msg_error "The offline installer is missing ${required}; refusing to install"
    exit 1
  fi
done
mkdir -p "${HARBOR_INSTALL_DIR}"
install -m 0755 "${harbor_pkg_dir}/install.sh" "${harbor_pkg_dir}/prepare" "${harbor_pkg_dir}/common.sh" "${HARBOR_INSTALL_DIR}/"
install -m 0644 "${harbor_pkg_dir}/harbor.yml.tmpl" "${harbor_pkg_dir}/LICENSE" "${HARBOR_INSTALL_DIR}/"
rm -f "${HARBOR_INSTALL_DIR}/harbor.v"*.tar.gz
mv -f "${harbor_pkg_dir}/harbor.v${HARBOR_VERSION}.tar.gz" "${HARBOR_INSTALL_DIR}/"
msg_ok "Installed Harbor ${HARBOR_VERSION} installer files"

# --- Harbor configuration and generated secrets ------------------------------
# Secrets are generated fresh on first install only: an existing
# harbor.yml is preserved verbatim, because its database password must
# keep matching the database under /data and its admin password must not
# be reset under the operator. harbor.yml is mode 600 from the start
# (it holds the admin and database passwords after this substitution).
harbor_fresh=0
harbor_trace_was_on=0
case "$-" in
*x*) harbor_trace_was_on=1 ;;
*) ;;
esac
if [[ ! -f "${HARBOR_YML}" ]]; then
  harbor_fresh=1
  msg_info "Creating Harbor Configuration"
  # Core traces with set -x under DEV_MODE_TRACE=true; its xtrace would
  # print the generated secrets as they are substituted below. Keep
  # tracing off from generation until the creds file is written further
  # down, then restore the prior state.
  set +x
  harbor_admin_password="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | awk '{print substr($0, 1, 20)}')"
  harbor_db_password="$(openssl rand -hex 16)"
  if [[ ! "${harbor_admin_password}" =~ ^[A-Za-z0-9]{20}$ || ! "${harbor_db_password}" =~ ^[0-9a-f]{32}$ ]]; then
    if [[ "${harbor_trace_was_on}" -eq 1 ]]; then
      set -x
    fi
    msg_error "Failed to generate Harbor secrets; refusing to install with placeholder passwords"
    exit 1
  fi
  install -m 0600 "${HARBOR_INSTALL_DIR}/harbor.yml.tmpl" "${HARBOR_YML}"
  sed -i "s|^hostname: .*|hostname: ${HARBOR_HOSTNAME_VALUE}|" "${HARBOR_YML}"
  sed -i "s|^harbor_admin_password: .*|harbor_admin_password: ${harbor_admin_password}|" "${HARBOR_YML}"
  sed -i "s|^  password: root123|  password: ${harbor_db_password}|" "${HARBOR_YML}"
  sed -i "s|^  certificate: /your/certificate/path|  certificate: ${HARBOR_DATA_DIR}/cert/server.crt|" "${HARBOR_YML}"
  sed -i "s|^  private_key: /your/private/key/path|  private_key: ${HARBOR_DATA_DIR}/cert/server.key|" "${HARBOR_YML}"
  chmod 0600 "${HARBOR_YML}"
  harbor_config_ok=1
  grep -Fxq "hostname: ${HARBOR_HOSTNAME_VALUE}" "${HARBOR_YML}" || harbor_config_ok=0
  grep -Fxq "  certificate: ${HARBOR_DATA_DIR}/cert/server.crt" "${HARBOR_YML}" || harbor_config_ok=0
  grep -Fxq "  private_key: ${HARBOR_DATA_DIR}/cert/server.key" "${HARBOR_YML}" || harbor_config_ok=0
  if grep -qF "Harbor12345" "${HARBOR_YML}" || grep -qF "root123" "${HARBOR_YML}" ||
    grep -qF "/your/certificate/path" "${HARBOR_YML}" || grep -qF "/your/private/key/path" "${HARBOR_YML}"; then
    harbor_config_ok=0
  fi
  if [[ "${harbor_config_ok}" -ne 1 ]]; then
    if [[ "${harbor_trace_was_on}" -eq 1 ]]; then
      set -x
    fi
    msg_error "Generated harbor.yml failed verification (placeholder hostname, passwords or certificate paths remain); refusing to install"
    exit 1
  fi
  msg_ok "Created Harbor Configuration"
else
  msg_warn "Existing harbor.yml preserved; its hostname and secrets are unchanged"
  existing_hostname="$(awk '/^hostname:/ {print $2; exit}' "${HARBOR_YML}")"
  if [[ -n "${existing_hostname}" ]]; then
    HARBOR_HOSTNAME_VALUE="${existing_hostname}"
    # Reclassify the restored hostname: the initial value may have been
    # this container's IPv4 while harbor.yml holds a DNS name (or the
    # reverse with an override), and the certificate SAN below must
    # match the final hostname's type.
    HARBOR_HOSTNAME_IS_IPV4=0
    if [[ "${HARBOR_HOSTNAME_VALUE}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
      HARBOR_HOSTNAME_IS_IPV4=1
    fi
  fi
fi

# --- TLS certificate ---------------------------------------------------------
# HTTPS is Harbor's production default (upstream warns HTTP is only for
# air-gapped tests), so generate a CA and a server certificate for the
# hostname following upstream's configure-https procedure, with a SAN for
# the hostname (plus an IP SAN when the hostname is an IPv4 address, so
# docker clients can verify by IP). An existing certificate in /data/cert
# is reused untouched; the CA key stays in /data/cert mode 600 so a later
# regeneration signs with the same CA clients already trust.
msg_info "Creating Harbor TLS Certificate"
mkdir -p "${HARBOR_DATA_DIR}/cert"
if [[ ! -f "${HARBOR_DATA_DIR}/cert/ca.crt" || ! -f "${HARBOR_DATA_DIR}/cert/ca.key" ]]; then
  openssl genrsa -out "${harbor_download_dir}/ca.key" 4096 >/dev/null 2>&1
  openssl req -x509 -new -nodes -sha256 -days 3650 \
    -subj "/CN=Harbor Root CA" -key "${harbor_download_dir}/ca.key" \
    -out "${harbor_download_dir}/ca.crt" >/dev/null 2>&1
  install -m 0600 "${harbor_download_dir}/ca.key" "${HARBOR_DATA_DIR}/cert/ca.key"
  install -m 0644 "${harbor_download_dir}/ca.crt" "${HARBOR_DATA_DIR}/cert/ca.crt"
fi
if [[ ! -f "${HARBOR_DATA_DIR}/cert/server.crt" || ! -f "${HARBOR_DATA_DIR}/cert/server.key" ]]; then
  harbor_cert_dir="${harbor_download_dir}/cert"
  mkdir -p "${harbor_cert_dir}"
  openssl genrsa -out "${harbor_cert_dir}/server.key" 4096 >/dev/null 2>&1
  openssl req -new -sha256 -key "${harbor_cert_dir}/server.key" \
    -subj "/CN=${HARBOR_HOSTNAME_VALUE}" -out "${harbor_cert_dir}/server.csr" >/dev/null 2>&1
  {
    printf 'authorityKeyIdentifier=keyid,issuer\n'
    printf 'basicConstraints=CA:FALSE\n'
    printf 'keyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment\n'
    printf 'extendedKeyUsage = serverAuth\n'
    printf 'subjectAltName = @alt_names\n'
    printf '[alt_names]\n'
    if [[ "${HARBOR_HOSTNAME_IS_IPV4}" -eq 1 ]]; then
      printf 'IP.1=%s\n' "${HARBOR_HOSTNAME_VALUE}"
    else
      printf 'DNS.1=%s\n' "${HARBOR_HOSTNAME_VALUE}"
    fi
  } >"${harbor_cert_dir}/v3.ext"
  openssl x509 -req -sha256 -days 3650 -extfile "${harbor_cert_dir}/v3.ext" \
    -CA "${HARBOR_DATA_DIR}/cert/ca.crt" -CAkey "${HARBOR_DATA_DIR}/cert/ca.key" \
    -CAcreateserial -in "${harbor_cert_dir}/server.csr" \
    -out "${harbor_cert_dir}/server.crt" >/dev/null 2>&1
  if ! openssl verify -CAfile "${HARBOR_DATA_DIR}/cert/ca.crt" "${harbor_cert_dir}/server.crt" >/dev/null 2>&1; then
    if [[ "${harbor_trace_was_on}" -eq 1 ]]; then
      set -x
    fi
    msg_error "Generated Harbor server certificate does not verify against its CA; refusing to install"
    exit 1
  fi
  install -m 0644 "${harbor_cert_dir}/server.crt" "${HARBOR_DATA_DIR}/cert/server.crt"
  install -m 0600 "${harbor_cert_dir}/server.key" "${HARBOR_DATA_DIR}/cert/server.key"
fi
# Let this host's Docker daemon verify Harbor as a registry (upstream's
# certs.d layout, minus the server key: Harbor's nginx does not ask
# clients for certificates). Keep ca.crt only: Docker interprets any
# *.cert file here as a client certificate and fails registry auth with
# "missing key" when no matching *.key sits beside it, so also remove
# a .cert an earlier run may have left behind. dockerd reads certs.d
# per request, so no daemon restart is needed for this.
mkdir -p "/etc/docker/certs.d/${HARBOR_HOSTNAME_VALUE}"
install -m 0644 "${HARBOR_DATA_DIR}/cert/ca.crt" "/etc/docker/certs.d/${HARBOR_HOSTNAME_VALUE}/ca.crt"
rm -f "/etc/docker/certs.d/${HARBOR_HOSTNAME_VALUE}/${HARBOR_HOSTNAME_VALUE}.cert"
msg_ok "Created Harbor TLS Certificate"

if [[ "${harbor_fresh}" -eq 1 ]]; then
  # The generated admin password is shown nowhere else (it only exists in
  # harbor.yml, whose whole point is the database password living next to
  # it), so save it mode 600 for the operator like the fluxer setup token.
  install -m 0600 /dev/null /root/harbor.creds
  {
    printf 'Harbor initial admin credentials (generated at install):\n\n'
    printf 'Username: admin\n'
    printf 'Password: %s\n\n' "${harbor_admin_password}"
    printf 'Open https://%s and sign in, then change the admin password under Administration -> Users.\n' "${HARBOR_HOSTNAME_VALUE}"
    printf 'Docker clients must trust the Harbor CA: copy %s/cert/ca.crt on this host\n' "${HARBOR_DATA_DIR}"
    printf 'to /etc/docker/certs.d/%s/ca.crt on the client and restart Docker Engine there,\n' "${HARBOR_HOSTNAME_VALUE}"
    printf 'then run: docker login %s\n\n' "${HARBOR_HOSTNAME_VALUE}"
    printf 'Anyone holding this password can administer Harbor, so use it promptly, store it\n'
    printf 'safely, then delete this file.\n'
  } >/root/harbor.creds
  chmod 0600 /root/harbor.creds
  msg_ok "Saved initial admin credentials to /root/harbor.creds"
fi
# Tracing stayed off from secret generation through the creds write above
# (the generated admin password appears in harbor.yml substitutions and in
# that file); restore the DEV_MODE_TRACE state now that no secret expands.
if [[ "${harbor_trace_was_on}" -eq 1 ]]; then
  set -x
fi

msg_info "Loading Harbor Images"
$STD docker load -i "${HARBOR_INSTALL_DIR}/harbor.v${HARBOR_VERSION}.tar.gz"
if ! docker image inspect "goharbor/harbor-core:v${HARBOR_VERSION}" >/dev/null 2>&1; then
  msg_error "Loading the Harbor ${HARBOR_VERSION} images did not register goharbor/harbor-core:v${HARBOR_VERSION}; refusing to continue"
  exit 1
fi
msg_ok "Loaded Harbor Images"

msg_info "Preparing Harbor Configuration"
if ! (cd "${HARBOR_INSTALL_DIR}" && $STD ./prepare --with-trivy); then
  msg_error "Harbor prepare failed; see the output above"
  exit 1
fi
grep -qF "image: goharbor/harbor-core:v${HARBOR_VERSION}" "${HARBOR_INSTALL_DIR}/docker-compose.yml" || {
  msg_error "Generated docker-compose.yml does not pin goharbor/harbor-core:v${HARBOR_VERSION}; refusing to start"
  exit 1
}
grep -qF "image: goharbor/trivy-adapter-photon:" "${HARBOR_INSTALL_DIR}/docker-compose.yml" || {
  msg_error "Generated docker-compose.yml is missing the trivy-adapter service; refusing to start"
  exit 1
}
grep -qF "443:8443" "${HARBOR_INSTALL_DIR}/docker-compose.yml" || {
  msg_error "Generated docker-compose.yml does not publish the HTTPS port (443:8443); refusing to start"
  exit 1
}
msg_ok "Prepared Harbor Configuration"

msg_info "Creating Harbor Service"
# Upstream ships a systemd example (tools/systemd/harbor.service) running
# docker compose in the install directory; this is that unit with the
# stop timeout the stack needs and without `down -v` on stop.
cat <<'EOF' >/etc/systemd/system/harbor.service
[Unit]
Description=Harbor container registry (Docker Compose)
Documentation=https://goharbor.io/docs/
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/harbor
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
msg_ok "Created Harbor Service"

msg_info "Starting Harbor Service"
if ! systemctl enable -q --now harbor; then
  msg_error "Failed to start the harbor service; check journalctl -u harbor"
  exit 1
fi
printf '%s\n' "${HARBOR_VERSION}" >"${HARBOR_INSTALL_DIR}/.harbor-version"
msg_ok "Started Harbor Service"

# First start initializes the database under /data and migrates it, which
# takes a few minutes. Wait for Harbor's component-health endpoint to
# report overall healthy (HTTP 200 plus "status":"healthy") before
# reporting health: the static portal at / can answer while core or
# registry is still down, and error responses must not count. If it
# never comes up, warn instead of failing the whole install - systemd
# keeps the service retrying and the journal says why.
msg_info "Waiting for Harbor to become healthy"
harbor_healthy=0
for _ in {1..72}; do
  harbor_health_body="$(curl -sk --proto '=https' --proto-redir '=https' --connect-timeout 5 --max-time 10 -w '\n%{http_code}' https://127.0.0.1/api/v2.0/health 2>/dev/null || true)"
  harbor_code="${harbor_health_body##*$'\n'}"
  harbor_status="$(printf '%s' "${harbor_health_body}" | tr -d ' \t\r\n' | grep -o '"status":"[^"]*"' | head -n 1 || true)"
  if [[ "${harbor_code}" == "200" && "${harbor_status}" == '"status":"healthy"' ]]; then
    harbor_healthy=1
    break
  fi
  sleep 5
done
if [[ "${harbor_healthy}" -eq 1 ]]; then
  msg_ok "Harbor is healthy (${HARBOR_HOSTNAME_VALUE})"
else
  msg_warn "Harbor did not become healthy within 6 minutes. Check: journalctl -u harbor"
fi

motd_ssh
customize
cleanup_lxc
