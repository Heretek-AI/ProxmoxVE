#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://yacy.net

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# YaCy is installed exactly as upstream documents the packaged Linux
# path (https://yacy.net/download_installation/): download the release
# tarball, unpack it, run ./startYACY.sh. Facts re-verified 2026-12-15:
#   * Upstream publishes no GitHub releases for yacy_search_server and
#     no current .deb; the tarball from download.yacy.net is the
#     production Linux artefact (the git+ant path needs a JDK and a
#     build, the tarball ships prebuilt jars in lib/).
#   * Upstream publishes NO checksum for current releases (only
#     ancient .tar.gz.sig files up to v1.922 exist). The SHA-256 below
#     was therefore computed from the download.yacy.net tarball on
#     2026-12-15 and pinned here; the pinned install verifies against
#     it and refuses on mismatch. Non-pinned versions ("latest" or an
#     explicit older/newer tag) have no upstream checksum to verify
#     against and are fetched over TLS only — the updater says so
#     loudly when it happens.
#   * startYACY.sh refuses Java < 17. Debian 13's openjdk-21 JRE
#     satisfies that gate (no JDK, no ant needed for the tarball).
#   * Default HTTP port is 8090 (defaults/yacy.init: port = 8090),
#     data lives in DATA/ next to the code (config in
#     DATA/SETTINGS/yacy.conf, created from defaults/yacy.init on
#     first start), logs in DATA/LOG/.
#   * defaults/yacy.init ships CRLF line endings. startYACY.sh parses
#     javastart_priority out of yacy.conf with grep/sed and feeds it
#     to `nice -n`, which dies on the trailing CR ("invalid
#     adjustment '10\r'") — verified live. On a virgin upstream
#     install Java creates yacy.conf itself (LF), so upstream never
#     hits this; our seeded copy therefore strips CRs.
#   * The admin password is seeded before first start with upstream's
#     own tool: bin/passwd.sh in stopped mode rewrites
#     adminAccountBase64MD5=MD5:<md5(admin:realm:password)> in
#     yacy.conf. The generated password is stored mode 0600 at
#     /root/yacy-admin-password.txt inside the container; the
#     well-known upstream default (admin/yacy) is never active.
YACY_DIR="/opt/yacy"
YACY_VERSION_FILE="/opt/yacy_version.txt"
YACY_DOWNLOAD_BASE="https://download.yacy.net"
YACY_PINNED_VERSION="v1.942_202608150808_f9c4b9700"
YACY_PINNED_SHA256="2cb3200c951a93db8aa0ece0ea72aaeebce62385b75bff4e690793ec2c32f99f"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl \
  procps \
  tar \
  openjdk-21-jre-headless
msg_ok "Installed Dependencies"

# --- Helpers shared by the initial install and /usr/local/bin/yacy-update ---
# The updater is a standalone copy of this logic (it must work long
# after this installer ran); keep the constants and listing parse in
# sync between the two.

# Newest yacy_v<ver>_<date>_<hash>.tar.gz on the download.yacy.net
# index. The *_last_java_8.tar.gz legacy variant is excluded by
# requiring ".tar.gz" immediately after the hash.
yacy_latest_version() {
  local index latest
  index="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
    "${YACY_DOWNLOAD_BASE}/")" || return 1
  latest="$(printf '%s' "$index" | grep -oE 'yacy_v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+\.tar\.gz' | sed -E 's|yacy_(v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+)\.tar\.gz|\1|' | sort -Vu | tail -n 1)"
  [[ "$latest" =~ ^v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+$ ]] || return 1
  printf '%s\n' "$latest"
}

# Downloads yacy_<version>.tar.gz, verifies the pinned SHA-256 when
# the version is the pinned one, extracts it under <stage_parent>
# (producing <stage_parent>/yacy) and sanity-checks the tree WITHOUT
# touching the live installation.
# Args: <version, e.g. v1.942_202608150808_f9c4b9700> <stage_parent>
yacy_download_release() {
  local version="$1" stage_parent="$2"
  local asset tmpdir
  [[ "$version" =~ ^v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+$ ]] || {
    msg_error "Invalid YaCy version: ${version}"
    return 1
  }
  asset="yacy_${version}.tar.gz"
  tmpdir="$(mktemp -d)"
  (
    trap 'rm -rf "$tmpdir"' EXIT

    msg_info "Downloading ${asset}"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 1200 \
      -o "${tmpdir}/${asset}" "${YACY_DOWNLOAD_BASE}/${asset}" || exit 1
    msg_ok "Downloaded ${asset}"

    if [[ "$version" == "$YACY_PINNED_VERSION" ]]; then
      msg_info "Verifying ${asset} against the pinned SHA-256"
      printf '%s  %s\n' "$YACY_PINNED_SHA256" "$asset" >"${tmpdir}/SHA256SUMS"
      (cd "$tmpdir" && sha256sum -c SHA256SUMS >/dev/null) || {
        msg_error "SHA-256 mismatch for ${asset}; refusing to install"
        exit 1
      }
      msg_ok "Verified ${asset}"
    else
      msg_info "WARNING: ${version} is not the pinned release and upstream publishes no checksum for it; skipping SHA-256 verification (TLS integrity only)"
    fi

    msg_info "Extracting ${asset}"
    mkdir -p "$stage_parent"
    tar -xzf "${tmpdir}/${asset}" -C "$stage_parent" || exit 1
    [[ -x "$stage_parent/yacy/startYACY.sh" && -d "$stage_parent/yacy/lib" ]] || {
      msg_error "The ${asset} tree is missing startYACY.sh or lib/; refusing to install"
      exit 1
    }
  )
}

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_yacy_version is exported by ct/yacy.sh so it survives lxc-attach;
# empty means the pinned release above, "latest" resolves the newest
# tarball on download.yacy.net, anything else must be an explicit
# vX.Y_<date>_<hash> tag.
YACY_REQUESTED="${var_yacy_version:-}"
if [[ -n "${YACY_REQUESTED}" && "${YACY_REQUESTED}" != "latest" ]]; then
  YACY_REQUESTED="v${YACY_REQUESTED#v}"
fi
if [[ -n "${YACY_REQUESTED}" && "${YACY_REQUESTED}" != "latest" && ! "${YACY_REQUESTED}" =~ ^v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+$ ]]; then
  msg_error "Invalid YaCy version: ${var_yacy_version:-} (expect empty, 'latest' or vX.Y_<date>_<hash>)"
  exit 1
fi

INSTALL_VERSION="${YACY_PINNED_VERSION}"
if [[ "${YACY_REQUESTED:-}" == "latest" ]]; then
  INSTALL_VERSION="$(yacy_latest_version)" || INSTALL_VERSION=""
elif [[ -n "${YACY_REQUESTED:-}" ]]; then
  INSTALL_VERSION="${YACY_REQUESTED}"
fi
[[ "${INSTALL_VERSION}" =~ ^v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+$ ]] || {
  msg_error "Could not resolve a valid YaCy release version (got: ${INSTALL_VERSION:-<empty>})"
  exit 1
}

# --- Updater ------------------------------------------------------------------
# yacy-update [latest | vX.Y_<date>_<hash>] [sha256:<64-hex>]:
# downloads and verifies the new release before touching the running
# service, swaps the code tree while carrying DATA/ over untouched,
# health-checks port 8090 and rolls the whole tree back on failure.
# Downgrades are refused (a newer DATA index may be unreadable by an
# older release). The optional checksum argument exists for the
# pinned release; without it, non-pinned versions are TLS-only (see
# the header comment — upstream publishes no checksums).
msg_info "Creating YaCy Updater"
cat <<'YUPDATE' >/usr/local/bin/yacy-update
#!/usr/bin/env bash
# Usage: yacy-update [latest | vX.Y_<date>_<hash>] [sha256:<64-hex>]
set -euo pipefail

YACY_DIR="${YACY_DIR:-/opt/yacy}"
VERSION_FILE="${YACY_VERSION_FILE:-/opt/yacy_version.txt}"
DOWNLOAD_BASE="https://download.yacy.net"
PINNED_VERSION="v1.942_202608150808_f9c4b9700"
PINNED_SHA256="2cb3200c951a93db8aa0ece0ea72aaeebce62385b75bff4e690793ec2c32f99f"
PREV_DIR="/opt/yacy.prev"

# Serialize concurrent updater invocations before any tree swap: two
# runs would otherwise race on the same directory. The lock file is
# deliberately never unlinked (unlinking would let a concurrent run
# open a fresh inode and win flock on a different file); process exit
# closes fd 9 and releases the lock.
exec 9>"${YACY_LOCK_FILE:-/var/lock/yacy-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another yacy-update is already running" >&2
  exit 1
fi

[[ -f "${VERSION_FILE}" && -d "${YACY_DIR}" ]] || {
  echo "ERROR: no YaCy installation found at ${YACY_DIR}" >&2
  exit 1
}

previous="$(tr -d '[:space:]' <"${VERSION_FILE}")"
[[ "${previous}" =~ ^v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+$ ]] || {
  echo "ERROR: cannot read the installed YaCy version from ${VERSION_FILE}; refusing to update blind" >&2
  exit 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  index="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
    "${DOWNLOAD_BASE}/")" || {
    echo "ERROR: could not fetch the YaCy download index" >&2
    exit 1
  }
  tag="$(printf '%s' "$index" | grep -oE 'yacy_v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+\.tar\.gz' | sed -E 's|yacy_(v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+)\.tar\.gz|\1|' | sort -Vu | tail -n 1)"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+_[0-9]+_[0-9a-f]+$ ]] || {
  echo "ERROR: invalid or unresolvable YaCy release version: ${tag}" >&2
  exit 1
}

if [[ "${tag}" == "${previous}" ]]; then
  echo "YaCy ${tag} already installed; nothing to do."
  exit 0
fi
# Refuse downgrades: DATA may have been migrated by the newer release.
if [[ "$(printf '%s\n%s\n' "${previous}" "${tag}" | sort -V | tail -n 1)" != "${tag}" ]]; then
  echo "ERROR: resolved YaCy ${tag} is older than installed ${previous}; refusing to downgrade" >&2
  exit 1
fi

# Checksum for the new release: an explicit second argument wins,
# otherwise the pinned SHA-256 applies to the pinned version only.
new_sha256="${2:-}"
if [[ -z "${new_sha256}" && "${tag}" == "${PINNED_VERSION}" ]]; then
  new_sha256="${PINNED_SHA256}"
fi
if [[ -n "${new_sha256}" ]]; then
  [[ "${new_sha256}" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: invalid YaCy SHA-256: ${new_sha256}" >&2
    exit 1
  }
else
  echo "WARNING: no checksum available for YaCy ${tag} (upstream publishes none); downloading over TLS only" >&2
fi
id -u yacy >/dev/null 2>&1 || {
  echo "ERROR: the yacy service user does not exist; refusing to update blind" >&2
  exit 1
}

stage_parent="$(mktemp -d)"
tmpdir="$(mktemp -d)"
# Set once the running service may have been disturbed or the tree
# swapped; only then does rollback restore the previous tree. A
# failed download leaves the current release serving.
recovery_needed=0

rollback() {
  local why="$1"
  rm -rf "${stage_parent}" "${tmpdir}"
  if [[ "${recovery_needed}" == "1" ]]; then
    echo "ERROR: ${why}; rolling back YaCy tree to ${previous}" >&2
    systemctl stop yacy >/dev/null 2>&1 || true
    rm -rf "${YACY_DIR}"
    if [[ -d "${PREV_DIR}" ]]; then
      mv "${PREV_DIR}" "${YACY_DIR}" || true
    fi
    printf '%s\n' "${previous}" >"${VERSION_FILE}" || true
    systemctl start yacy >/dev/null 2>&1 || true
    if [[ -d "${PREV_DIR}" ]]; then
      echo "Previous YaCy tree retained at ${PREV_DIR} for manual recovery." >&2
    fi
  fi
}

# Rollback on any failure after this point. The trap is armed only
# after the previous version has been read and the new release
# validated, so the lock and validation exits above intentionally
# have no trap: nothing has been touched yet there.
on_exit() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    rollback "update failed (exit ${rc})"
  fi
}
trap on_exit EXIT

# Download and stage before touching the running service: a slow or
# failed download (unknown version, outage) leaves the current
# release serving.
asset="yacy_${tag}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 1200 \
  -o "${tmpdir}/${asset}" "${DOWNLOAD_BASE}/${asset}"
if [[ -n "${new_sha256}" ]]; then
  printf '%s  %s\n' "${new_sha256}" "${asset}" >"${tmpdir}/SHA256SUMS"
  (cd "${tmpdir}" && sha256sum -c SHA256SUMS >/dev/null) || {
    echo "ERROR: SHA-256 mismatch for ${asset}; refusing to update" >&2
    exit 1
  }
fi
tar -xzf "${tmpdir}/${asset}" -C "${stage_parent}"
[[ -x "${stage_parent}/yacy/startYACY.sh" && -d "${stage_parent}/yacy/lib" ]] || {
  echo "ERROR: the ${asset} tree is missing startYACY.sh or lib/; refusing to update" >&2
  exit 1
}
rm -rf "${tmpdir}"

# Swap the code tree, carrying DATA/ over untouched. The previous
# tree is renamed aside (same filesystem, near-instant) and only
# deleted after the new release proves healthy.
recovery_needed=1
systemctl stop yacy
rm -rf "${PREV_DIR}"
mv "${YACY_DIR}" "${PREV_DIR}"
mv "${stage_parent}/yacy" "${YACY_DIR}"
if [[ -d "${PREV_DIR}/DATA" ]]; then
  mv "${PREV_DIR}/DATA" "${YACY_DIR}/DATA"
fi
chown -R yacy:yacy "${YACY_DIR}"
printf '%s\n' "${tag}" >"${VERSION_FILE}"
systemctl start yacy

# The unit execs startYACY.sh -f (which execs java), so `systemctl
# start` returning only proves the process launched. The HTTP server
# must answer on loopback before success is declared.
healthy=0
health_tries="${YACY_HEALTH_TRIES:-60}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1:8090/ >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 3
done
[[ "${healthy}" == "1" ]] || {
  echo "ERROR: YaCy ${tag} did not become healthy on port 8090" >&2
  exit 1
}

trap - EXIT
rm -rf "${stage_parent}" "${PREV_DIR}"
echo "Installed YaCy ${tag}"
YUPDATE
chmod +x /usr/local/bin/yacy-update
msg_ok "Created YaCy Updater"

msg_info "Creating YaCy Service User"
if ! id -u yacy >/dev/null 2>&1; then
  $STD useradd --system --home-dir "$YACY_DIR" --no-create-home --shell /usr/sbin/nologin yacy
fi
msg_ok "Created YaCy Service User"

msg_info "Installing YaCy ${INSTALL_VERSION}"
stage_parent="$(mktemp -d)"
trap 'rm -rf "${stage_parent}"' EXIT
yacy_download_release "$INSTALL_VERSION" "$stage_parent"

# Swap the staged tree into place, preserving any existing DATA/
# (reinstall over a live installation keeps index and settings).
preserved_data=""
if [[ -d "${YACY_DIR}/DATA" ]]; then
  preserved_data="$(mktemp -d)"
  mv "${YACY_DIR}/DATA" "${preserved_data}/DATA"
fi
rm -rf "$YACY_DIR"
mv "${stage_parent}/yacy" "$YACY_DIR"
if [[ -n "${preserved_data}" ]]; then
  mv "${preserved_data}/DATA" "${YACY_DIR}/DATA"
  rmdir "$preserved_data"
fi
rm -rf "$stage_parent"
trap - EXIT
msg_ok "Installed YaCy ${INSTALL_VERSION}"

# --- Config + generated admin password (first install only) -------------------
# Seed DATA/SETTINGS/yacy.conf from defaults/yacy.init with CRs
# stripped (see header), then set the admin password with upstream's
# own bin/passwd.sh in stopped mode. The password is generated per
# install, written mode 0600 to /root/yacy-admin-password.txt inside
# the container, and never committed. An existing yacy.conf (reinstall)
# is preserved verbatim, password included.
if [[ ! -f "${YACY_DIR}/DATA/SETTINGS/yacy.conf" ]]; then
  msg_info "Seeding YaCy Configuration and Admin Password"
  install -d -m 0755 "${YACY_DIR}/DATA/SETTINGS"
  tr -d '\r' <"${YACY_DIR}/defaults/yacy.init" >"${YACY_DIR}/DATA/SETTINGS/yacy.conf"
  hash_before="$(grep '^adminAccountBase64MD5=' "${YACY_DIR}/DATA/SETTINGS/yacy.conf" | head -n 1)"
  admin_password="$(openssl rand -hex 24)"
  [[ "$admin_password" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate a YaCy admin password"
    exit 1
  }
  (
    umask 077
    printf '%s\n' "$admin_password" >/root/yacy-admin-password.txt
  )
  chmod 600 /root/yacy-admin-password.txt
  "${YACY_DIR}/bin/passwd.sh" "$admin_password" >/dev/null || {
    msg_error "bin/passwd.sh failed to seed the YaCy admin password"
    exit 1
  }
  unset admin_password
  hash_after="$(grep '^adminAccountBase64MD5=' "${YACY_DIR}/DATA/SETTINGS/yacy.conf" | head -n 1)"
  if [[ "$hash_after" == "$hash_before" || ! "$hash_after" =~ ^adminAccountBase64MD5=MD5:[0-9a-f]{32}$ ]]; then
    msg_error "YaCy admin password was not seeded into yacy.conf (hash unchanged or malformed); refusing to start with the upstream default"
    exit 1
  fi
  msg_ok "Seeded YaCy Configuration and Admin Password"
fi
chown -R yacy:yacy "$YACY_DIR"
printf '%s\n' "$INSTALL_VERSION" >"$YACY_VERSION_FILE"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/yacy.service <<'EOF'
[Unit]
Description=YaCy peer-to-peer search server
Documentation=https://yacy.net/download_installation/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=yacy
Group=yacy
WorkingDirectory=/opt/yacy
ExecStart=/opt/yacy/startYACY.sh -f
ExecStop=/opt/yacy/stopYACY.sh
TimeoutStopSec=90
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Starting YaCy Service"
$STD systemctl enable --now yacy
msg_ok "Started YaCy Service"

# The unit execs startYACY.sh -f (which execs java), so enable --now
# succeeding only proves the process launched. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until the HTTP
# server itself answers on loopback before claiming success.
msg_info "Waiting for YaCy HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8090/ >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "YaCy did not become ready on port 8090 (check: journalctl -u yacy -n 50)"
  exit 1
fi
msg_ok "YaCy is ready"

motd_ssh
customize
cleanup_lxc
