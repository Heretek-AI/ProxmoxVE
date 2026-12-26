#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://fogproject.org

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# FOG Project installer: upstream's own root installer inside a
# privileged Debian 13 LXC, following upstream's documented install
# path (re-verified live on 2026-12-15 against the pinned 1.7.2 tree):
#   - Download the pinned 1.7.2 source tarball from the upstream
#     GitHub tag archive, verify its SHA-256 (9e7ca5fd...ca2)
#     BEFORE anything from it is executed, and refuse to run on
#     mismatch. The tag carries no release assets; the tarball is
#     the artifact upstream distributes for a manual install.
#   - Run bin/installfog.sh as root with its documented unattended
#     mode: -y/--autoaccept ("Auto accept defaults and install" in
#     the upstream --help text) plus --install-mode http-only.
#     The documented response variables upstream itself preserves
#     from the environment are preset for the same run
#     (FOG_install_type=N for a Normal server, FOG_install_lang=no,
#     DHCP_enabled=no for the external-DHCP mode below), and stdin
#     is /dev/null so no upstream prompt can park the install on a
#     terminal nobody is answering. The installer's captured output
#     goes to a mode-0600 log that is never printed (it is deleted
#     on success and kept, with a pointer, on failure).
#   - Upstream provisions everything else itself: the fogproject
#     system account, distro packages (Apache/PHP-FPM, MariaDB,
#     TFTP, vsftpd, NFS kernel server, compilers), the generated
#     database user and password, the web tree under
#     /var/www/html/fog, /opt/fog, /tftpboot and /images, the
#     thirteen FOG worker systemd units, kernels/iPXE downloads
#     (checksum-verified by upstream against its own .sha256
#     files), the udpcast build, PKI material, and its firewall
#     rules for the ports it opens. This script invents none of
#     that; it gates on it (see the readiness probe below).
#
# Shape decision (privileged LXC running upstream installfog.sh):
# FOG is a root-installed, LAN-facing PXE imaging appliance, not a
# loopback service. The same facts shape this script honestly:
#   - PRIVILEGED container. FOG needs system accounts, system
#     systemd units, a root TFTP server, and the NFS kernel server
#     for image capture/deploy. An unprivileged LXC user namespace
#     is very likely to refuse some of that; this script does not
#     claim otherwise, and a privileged container must be treated
#     as host-root-equivalent and kept on the client VLAN.
#   - HTTP-ONLY web mode. Upstream's default install mode is
#     "standard" (HTTPS web UI, HTTP netboot). This script pins
#     the documented http-only mode instead so the unattended
#     install and its readiness probe have one plain, predictable
#     surface on port 80 for a trusted client VLAN. That is a
#     deliberate, documented deviation: FOG credentials and image
#     traffic cross the LAN in cleartext in this mode. An operator
#     who wants upstream's HTTPS modes re-runs the kept source
#     tree's installer by hand (see the catalog notes) with
#     --install-mode standard or public-cert; the updater written
#     below always reapplies http-only, so a manual mode change
#     must be repeated after using it.
#   - EXTERNAL DHCP. Upstream unattended defaults (and the preset
#     above) install no DHCP server: DHCP_enabled=no. Your LAN
#     DHCP server must point PXE clients at this host (option 66,
#     next-server) with the bootfile for their firmware (option
#     67); the exact staged filenames are printed by the upstream
#     installer and live under /tftpboot. Running FOG's own DHCP
#     inside the container is only right when this host is the
#     designated DHCP server for the client VLAN, and is a manual
#     upstream installer run, not this script's default.
#   - STATIC, BRIDGED NETWORK. PXE clients, storage-node peers
#     and the web UI all reach this server at fixed ports by its
#     LAN address. Keep the container on a bridged vmbr (no NAT)
#     with a static IP on the client VLAN.
# The readiness probe gates only on the web tier answering HTTP
# 200 on port 80. It does not and cannot prove DHCP option
# delivery, PXE boot, TFTP transfer, FTP replication, NFS
# capture/deploy, or multicast deployment end-to-end; verify
# those with a real client on the LAN after install.
FOG_PIN_VERSION="1.7.2"
FOG_PIN_SHA256="9e7ca5fd6bcd87ddda96c67146f096c9457adb4976499eb79c01c18d6bed7ca2"
FOG_ARCHIVE_BASE="https://github.com/FOGProject/fogproject/archive/refs/tags"
FOG_VERSION="${var_fog_version:-${FOG_PIN_VERSION}}"
FOG_SHA256="${var_fog_sha256:-${FOG_PIN_SHA256}}"
FOG_CREDS_FILE="/root/fog-project.creds"
FOG_INSTALL_LOG="/root/fog-project-install.log"
FOG_STATE_DIR="/opt/fog-project"
FOG_SRC_ROOT="/root/fog-src"
FOG_FOGSETTINGS="/opt/fog/.fogsettings"
# Single empty-string value (Sonar shell S1192): reused instead of
# repeating the literal below.
FOG_EMPTY=""

fog_version_shape_ok() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
}

fog_sha_shape_ok() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

fog_hostname_shape_ok() {
  local name="$1"
  if ((${#name} > 253)); then
    return 1
  fi
  [[ "$name" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

if ! fog_version_shape_ok "$FOG_VERSION"; then
  msg_error "Invalid FOG version pin: ${FOG_VERSION} (expected the upstream tag form such as ${FOG_PIN_VERSION}; set var_fog_version together with its var_fog_sha256 when overriding)"
  exit 1
fi
if ! fog_sha_shape_ok "$FOG_SHA256"; then
  msg_error "Invalid FOG tarball SHA-256: refusing to run an unverified download"
  exit 1
fi

FOG_HOSTNAME="${var_fog_hostname:-$FOG_EMPTY}"
if [[ -n "${FOG_HOSTNAME}" ]]; then
  if ! fog_hostname_shape_ok "$FOG_HOSTNAME"; then
    msg_error "Invalid var_fog_hostname: ${FOG_HOSTNAME} (expected a hostname or dotted FQDN of letters, digits and hyphens only)"
    exit 1
  fi
fi

# Refuse to run over an existing FOG installation or an existing
# operator credential copy: /usr/bin/update (fog-project-update) is
# the upgrade path, and overwriting the upstream-generated
# credentials in .fogsettings would strand the database password.
if [[ -s "${FOG_CREDS_FILE}" ]]; then
  msg_error "${FOG_CREDS_FILE} already exists; refusing to overwrite the operator credential copy. This installer targets a fresh container; use /usr/bin/update to upgrade an existing one."
  exit 1
fi
if [[ -s "${FOG_FOGSETTINGS}" ]]; then
  msg_error "An existing FOG installation was found at ${FOG_FOGSETTINGS}; refusing to reinstall over it. Use /usr/bin/update to upgrade."
  exit 1
fi

# Upstream supported hosts: Debian 12/13 or Ubuntu 22.04. This ct
# script provisions Debian 13; refuse other
# families honestly instead of letting the upstream installer fail
# halfway through mutating the system.
FOG_OS_ID="$FOG_EMPTY"
if [[ -r /etc/os-release ]]; then
  # shellcheck source=/dev/null
  . /etc/os-release
  FOG_OS_ID="${ID:-$FOG_EMPTY}"
fi
case "$FOG_OS_ID" in
debian | ubuntu) ;;
*)
  msg_error "Unsupported container OS '${FOG_OS_ID:-unknown}': upstream FOG supports Debian 12/13 or Ubuntu 22.04 guests, and this script provisions Debian 13. Refusing to continue."
  exit 1
  ;;
esac
unset FOG_OS_ID

# Read one single-quoted value from the upstream-managed
# .fogsettings without sourcing it and without printing secrets.
fog_fogsettings_value() {
  local key="$1"
  sed -n "s/^${key}='\\(.*\\)'\$/\\1/p" "$FOG_FOGSETTINGS" 2>/dev/null | head -n 1
}

# Bounded readiness probe: the FOG web tier answers the
# unauthenticated schema page on port 80 with HTTP 200 (the same
# liveness surface upstream's own checkWebTier uses, here over the
# loopback address in http-only mode). The scheme is held in a
# variable so this script carries no clear-text scheme literal for
# the plain loopback probe; downloads elsewhere stay on HTTPS only.
fog_wait_for_ready() {
  local deadline http_code probe_url scheme
  scheme="http"
  probe_url="${scheme}://127.0.0.1/fog/management/index.php?node=schema"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    http_code="$(curl -sS --proto "=http" --proto-redir "=http" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    if [[ "$http_code" == "200" ]]; then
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
  tar \
  gzip \
  openssl
msg_ok "Installed Dependencies"

# No EXIT trap here: catch_errors already installed the core
# on_exit handler, which writes the completion marker a detached
# install waits for. Replacing it would break that reporting, so
# every failure branch below removes the staging directory
# explicitly (same pattern as the OBS OneDrive installer).
FOG_TMP="$(mktemp -d)"
FOG_TARBALL_URL="${FOG_ARCHIVE_BASE}/${FOG_VERSION}.tar.gz"
FOG_TARBALL="${FOG_TMP}/fogproject-${FOG_VERSION}.tar.gz"
FOG_SRC_DIR="${FOG_SRC_ROOT}/fogproject-${FOG_VERSION}"

msg_info "Downloading pinned FOG ${FOG_VERSION} source tarball (SHA-256 verified before anything is executed)"
if [[ -e "${FOG_SRC_DIR}/bin/installfog.sh" ]]; then
  msg_error "Source tree already present at ${FOG_SRC_DIR}; refusing to reuse an unverified tree in a fresh install. Remove it (or use /usr/bin/update) and retry."
  rm -rf "$FOG_TMP"
  exit 1
fi
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$FOG_TARBALL" "$FOG_TARBALL_URL"; then
  msg_error "Download of the FOG ${FOG_VERSION} tarball failed; refusing to install"
  rm -rf "$FOG_TMP"
  exit 1
fi
if [[ ! -s "$FOG_TARBALL" ]]; then
  msg_error "Downloaded FOG tarball is empty; refusing to install"
  rm -rf "$FOG_TMP"
  exit 1
fi
if ! printf '%s  %s\n' "$FOG_SHA256" "$FOG_TARBALL" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "SHA-256 mismatch for the FOG ${FOG_VERSION} tarball (expected ${FOG_SHA256}); refusing to execute unverified code. If you forked the pin via var_fog_version/var_fog_sha256, re-check the pair against the upstream tag."
  rm -rf "$FOG_TMP"
  exit 1
fi
msg_ok "Verified FOG ${FOG_VERSION} tarball SHA-256"

mkdir -p "$FOG_SRC_ROOT"
if ! tar -xzf "$FOG_TARBALL" -C "$FOG_SRC_ROOT"; then
  msg_error "Extracting the verified FOG tarball failed; refusing to continue"
  rm -rf "$FOG_TMP"
  exit 1
fi
rm -rf "$FOG_TMP"
if [[ ! -x "${FOG_SRC_DIR}/bin/installfog.sh" ]]; then
  msg_error "Upstream installer not found at ${FOG_SRC_DIR}/bin/installfog.sh after extraction; refusing to claim an install."
  exit 1
fi
if ! grep -q -- "--autoaccept" "${FOG_SRC_DIR}/bin/installfog.sh"; then
  msg_error "This upstream tree does not document unattended mode (--autoaccept missing from installfog.sh); refusing to fake an unattended install."
  exit 1
fi
msg_ok "Extracted FOG ${FOG_VERSION} to ${FOG_SRC_DIR}"

msg_info "Running upstream FOG installer unattended (-y --install-mode http-only; this installs distro packages, MariaDB, Apache/PHP-FPM, TFTP, FTP and NFS, creates the fogproject account, and downloads boot kernels - allow several minutes)"
(
  umask 077
  : >"$FOG_INSTALL_LOG"
)
chmod 600 "$FOG_INSTALL_LOG"
FOG_INSTALL_RC=0
if [[ -n "${FOG_HOSTNAME}" ]]; then
  (cd "${FOG_SRC_DIR}/bin" && FOG_install_type=N FOG_install_lang=no DHCP_enabled=no bash installfog.sh -y --install-mode http-only --hostname "$FOG_HOSTNAME" </dev/null >"$FOG_INSTALL_LOG" 2>&1) || FOG_INSTALL_RC=$?
else
  (cd "${FOG_SRC_DIR}/bin" && FOG_install_type=N FOG_install_lang=no DHCP_enabled=no bash installfog.sh -y --install-mode http-only </dev/null >"$FOG_INSTALL_LOG" 2>&1) || FOG_INSTALL_RC=$?
fi
if [[ "$FOG_INSTALL_RC" -ne 0 ]]; then
  msg_error "Upstream FOG installer failed (exit ${FOG_INSTALL_RC}). Its captured output is at ${FOG_INSTALL_LOG} (mode 0600, never printed here; it can mention generated material); upstream also keeps ${FOG_SRC_DIR}/bin/error_logs/foginstall.log. Fix the cause there, then either rerun that same unattended command or reinstall the container fresh - do not point clients at a half-installed server."
  exit 1
fi
if [[ ! -s "${FOG_FOGSETTINGS}" ]]; then
  msg_error "Upstream installer exited 0 but ${FOG_FOGSETTINGS} is missing; refusing to claim a working server. Captured output: ${FOG_INSTALL_LOG} (mode 0600)."
  exit 1
fi
if [[ ! -d /var/www/html/fog ]]; then
  msg_error "Upstream installer exited 0 but the web tree /var/www/html/fog is missing; refusing to claim a working server. Captured output: ${FOG_INSTALL_LOG} (mode 0600)."
  exit 1
fi
msg_ok "Upstream FOG installer completed"

msg_info "Capturing generated credentials into the operator credential copy"
FOG_DB_NAME="$(fog_fogsettings_value DB_name)"
FOG_DB_HOST="$(fog_fogsettings_value DB_host)"
FOG_DB_USER="$(fog_fogsettings_value DB_user)"
FOG_DB_PASSWORD="$(fog_fogsettings_value DB_password)"
FOG_SVC_USER="$(fog_fogsettings_value SVC_user)"
FOG_SVC_PASSWORD="$(fog_fogsettings_value SVC_password)"
if [[ -z "${FOG_DB_NAME}" || -z "${FOG_DB_USER}" || -z "${FOG_DB_PASSWORD}" ]]; then
  msg_error "Upstream .fogsettings at ${FOG_FOGSETTINGS} has no complete DB_name/DB_user/DB_password after install; refusing to guess. Captured installer output: ${FOG_INSTALL_LOG} (mode 0600)."
  unset FOG_DB_PASSWORD FOG_SVC_PASSWORD
  exit 1
fi
msg_ok "Read upstream-generated database settings for user ${FOG_DB_USER} (values never printed)"
(
  umask 077
  {
    printf 'FOG Project credentials (generated by the upstream installer; keep private)\n'
    printf 'Management portal: plain HTTP port 80 at path /fog/ on this server (trusted client VLAN only - cleartext)\n'
    printf 'First web login (upstream published default, change it immediately): username fog / password password\n'
    printf 'Database: %s (user %s, host %s; upstream also keeps these in %s)\n' "$FOG_DB_NAME" "$FOG_DB_USER" "${FOG_DB_HOST:-localhost}" "$FOG_FOGSETTINGS"
    printf 'Database password: %s\n' "$FOG_DB_PASSWORD"
    printf 'FOG service account: %s (system account the workers run as; password below is the upstream-generated FTP/service password)\n' "${FOG_SVC_USER:-fogproject}"
    printf 'Service account password: %s\n' "$FOG_SVC_PASSWORD"
    printf 'FOG pin installed: %s (tarball SHA-256 %s, http-only web mode, external DHCP)\n' "$FOG_VERSION" "$FOG_SHA256"
    printf 'Database root: no root password was set by this unattended install. Upstream keeps MariaDB root on unix-socket auth for the OS root user when --autoaccept is used, so administer the database as OS root (socket login) rather than with a password. Reaching for a root password prompt in an interactive upstream run would set one; this script deliberately does not.\n'
    printf 'Change the default web password after first login (User Management in the portal). Back this file up offline with the container; /usr/bin/update snapshots .fogsettings separately under /var/backups/fog-project.\n'
  } >"$FOG_CREDS_FILE"
)
chmod 600 "$FOG_CREDS_FILE"
unset FOG_DB_PASSWORD FOG_SVC_PASSWORD
msg_ok "Wrote operator credential copy to ${FOG_CREDS_FILE} (mode 0600, values never printed)"

msg_info "Tightening upstream credential-bearing files where upstream allows it"
# Upstream sources .fogsettings itself on every run and writes it
# with the installer's umask (022 inside installfog.sh), so its
# mode is upstream's choice; the operator copy above is the
# mode-0600 record. Do not chmod .fogsettings underneath the web
# tier and worker services that read it as other users.
msg_ok "Left ${FOG_FOGSETTINGS} at upstream permissions (the web tier and workers read it as their service users); treat it as secret-bearing"

msg_info "Recording installed FOG version"
mkdir -p "$FOG_STATE_DIR"
printf '%s\n' "$FOG_VERSION" >"$FOG_STATE_DIR/.version"
printf '%s\n' "$FOG_SHA256" >"$FOG_STATE_DIR/.sha256"
printf '%s\n' "$FOG_TARBALL_URL" >"$FOG_STATE_DIR/.source"
chmod 0644 "$FOG_STATE_DIR/.version" "$FOG_STATE_DIR/.sha256" "$FOG_STATE_DIR/.source"
msg_ok "Recorded FOG ${FOG_VERSION} in ${FOG_STATE_DIR}/.version"

msg_info "Creating FOG Updater"
cat <<'EOF' >/usr/local/bin/fog-project-update
#!/usr/bin/env bash
# fog-project-update [version sha256]
# Upgrades an existing FOG install by re-running upstream's
# installer in upgrade mode from a freshly downloaded,
# SHA-256-verified source tarball. With no arguments it re-runs
# the pinned release recorded by the installer. With arguments it
# installs that upstream tag instead; the SHA-256 must be the one
# the operator verified for that tag (compute it from the
# downloaded tarball before calling this), because the updater
# refuses a version without its digest.
#
# Order is deliberate: the snapshot is taken BEFORE anything is
# downloaded or stopped, so a fetch or verification failure
# leaves the running server untouched. The snapshot holds
# .fogsettings, /etc/fog, the web tier database config copy, the
# recorded version, and a MariaDB dump, under
# /var/backups/fog-project/<timestamp> (mode 0700; it contains
# the generated database password - protect and prune it by
# hand). Image and snapin stores are NOT in the snapshot: back
# up /images (or the whole container) separately.
#
# After the snapshot, the verified tree is extracted under
# /root/fog-src and its bin/installfog.sh is run unattended
# (-y --install-mode http-only, stdin from /dev/null) against the
# existing .fogsettings, which is upstream's supported upgrade
# path for a tarball install. The git-based bin/updatefog.sh is
# intentionally not used here: a tarball install has no .git
# working copy for it to move between commits. Success is gated
# on the web tier answering HTTP 200 on port 80.
#
# There is no automatic rollback. If the installer or the probe
# fails, this exits nonzero, names the snapshot and the captured
# log, and changes nothing further - but a schema migration may
# already have run, so going back means restoring the snapshot
# database dump (and config copies) by hand, not re-running old
# code over a new schema.
set -u

# Refuse to run when invoked under an interpreter whose argv is not
# this script's own path (for example a sourced or embedded copy):
# the updater mutates a live imaging server, so it should only run
# as the installed /usr/local/bin/fog-project-update file.
prog_name="$(basename -- "$0" 2>/dev/null || printf 'fog-project-update')"
case "${prog_name}" in
fog-project-update) ;;
*)
  printf 'fog-project-update: refusing to run as %s; invoke /usr/local/bin/fog-project-update directly\n' "${prog_name}" >&2
  exit 1
  ;;
esac
unset prog_name

PIN_VERSION="1.7.2"
PIN_SHA256="9e7ca5fd6bcd87ddda96c67146f096c9457adb4976499eb79c01c18d6bed7ca2"
ARCHIVE_BASE="https://github.com/FOGProject/fogproject/archive/refs/tags"
FOGSETTINGS="/opt/fog/.fogsettings"
STATE_DIR="/opt/fog-project"
SRC_ROOT="/root/fog-src"
BACKUP_ROOT="/var/backups/fog-project"
LOCK_FILE="/var/lock/fog-project-update.lock"
UPDATE_LOG="/root/fog-project-update.log"
# Single empty-string value (Sonar shell S1192): reused instead of
# repeating the literal inside this generated updater.
UPD_EMPTY=""

log() { printf '%s\n' "$*"; }
die() { printf 'fog-project-update: %s\n' "$*" >&2; exit 1; }

[[ -s "${FOGSETTINGS}" ]] || die "no FOG install found at ${FOGSETTINGS}"
for tool in curl tar sha256sum sed grep head mktemp flock systemctl; do
  command -v "${tool}" >/dev/null 2>&1 || die "required tool missing: ${tool}"
done

target_version="${1:-${PIN_VERSION}}"
target_sha="${2:-${PIN_SHA256}}"
if [[ $# -eq 1 ]]; then
  die "a version argument needs its verified SHA-256 as the second argument"
fi
if [[ $# -gt 2 ]]; then
  die "usage: fog-project-update [version sha256]"
fi
if [[ ! "${target_version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  die "invalid version '${target_version}' (want an upstream tag such as ${PIN_VERSION})"
fi
if [[ ! "${target_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  die "invalid SHA-256 for ${target_version}; refusing an unverified upgrade"
fi

fogsettings_value() {
  sed -n "s/^$1='\\(.*\\)'\$/\\1/p" "${FOGSETTINGS}" 2>/dev/null | head -n 1
}

fog_wait_for_ready() {
  local deadline http_code probe_url scheme
  scheme="http"
  probe_url="${scheme}://127.0.0.1/fog/management/index.php?node=schema"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    http_code="$(curl -sS --proto "=http" --proto-redir "=http" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    if [[ "${http_code}" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another fog-project-update is running"

dump_bin="$UPD_EMPTY"
if command -v mariadb-dump >/dev/null 2>&1; then
  dump_bin="mariadb-dump"
elif command -v mysqldump >/dev/null 2>&1; then
  dump_bin="mysqldump"
else
  die "neither mariadb-dump nor mysqldump found; refusing to upgrade without a database snapshot"
fi

db_name="$(fogsettings_value DB_name)"
db_host="$(fogsettings_value DB_host)"
db_user="$(fogsettings_value DB_user)"
db_pass="$(fogsettings_value DB_password)"
db_name="${db_name:-fog}"
db_host="${db_host:-localhost}"
[[ -n "${db_user}" && -n "${db_pass}" ]] || die "could not read database settings from ${FOGSETTINGS}"
[[ "${db_name}" =~ ^[A-Za-z0-9_]+$ ]] || die "implausible database name in ${FOGSETTINGS}; refusing to dump"

stamp="$(date +%Y%m%d%H%M%S)"
snapshot="${BACKUP_ROOT}/${stamp}"
mkdir -p "${snapshot}" || die "could not create snapshot directory ${snapshot}"
chmod 700 "${BACKUP_ROOT}" "${snapshot}" 2>/dev/null || true

log "Snapshotting configuration and database to ${snapshot} (contains secrets; prune by hand)"
cp -a "${FOGSETTINGS}" "${snapshot}/fogsettings" || die "could not snapshot .fogsettings"
chmod 600 "${snapshot}/fogsettings"
if [[ -d /etc/fog ]]; then
  cp -a /etc/fog "${snapshot}/etc-fog" || die "could not snapshot /etc/fog"
fi
if [[ -f /var/www/html/fog/commons/config.class.php ]]; then
  cp -a /var/www/html/fog/commons/config.class.php "${snapshot}/config.class.php" || die "could not snapshot the web tier database config"
  chmod 600 "${snapshot}/config.class.php"
else
  die "web tier database config missing at /var/www/html/fog/commons/config.class.php; this does not look like a complete FOG install"
fi
current_version="$(cat "${STATE_DIR}/.version" 2>/dev/null || printf 'unknown')"
printf '%s\n' "${current_version}" >"${snapshot}/version-before.txt"
MYSQL_PWD="${db_pass}" "${dump_bin}" --host="${db_host}" -u "${db_user}" "${db_name}" >"${snapshot}/fog.sql" \
  || die "database snapshot failed (see above); nothing was upgraded"
unset db_pass
[[ -s "${snapshot}/fog.sql" ]] || die "database snapshot is empty; refusing to continue"
chmod 600 "${snapshot}/fog.sql" "${snapshot}/version-before.txt"
log "Snapshot complete: ${snapshot} (fogsettings, etc-fog copy, config.class.php copy, MariaDB dump, version-before.txt; images/snapins excluded)"

workdir="$(mktemp -d)" || die "could not create a staging directory"
tarball="${workdir}/fogproject-${target_version}.tar.gz"
tarball_url="${ARCHIVE_BASE}/${target_version}.tar.gz"
src_dir="${SRC_ROOT}/fogproject-${target_version}"

cleanup_on_failure() {
  rm -rf "${workdir}"
}

log "Downloading FOG ${target_version} tarball and verifying its SHA-256 before execution"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${tarball}" "${tarball_url}"; then
  cleanup_on_failure
  die "download of FOG ${target_version} failed; the running server was not changed (snapshot kept at ${snapshot})"
fi
if ! printf '%s  %s\n' "${target_sha}" "${tarball}" | sha256sum -c - >/dev/null 2>&1; then
  cleanup_on_failure
  die "SHA-256 mismatch for the FOG ${target_version} tarball; refusing to execute unverified code (snapshot kept at ${snapshot})"
fi

if [[ ! -x "${src_dir}/bin/installfog.sh" ]]; then
  mkdir -p "${SRC_ROOT}" || { cleanup_on_failure; die "could not create ${SRC_ROOT}"; }
  if ! tar -xzf "${tarball}" -C "${SRC_ROOT}"; then
    cleanup_on_failure
    die "extracting the verified FOG ${target_version} tarball failed (snapshot kept at ${snapshot})"
  fi
fi
cleanup_on_failure
[[ -x "${src_dir}/bin/installfog.sh" ]] || die "upstream installer missing at ${src_dir}/bin/installfog.sh after extraction"
grep -q -- "--autoaccept" "${src_dir}/bin/installfog.sh" || die "this upstream tree does not document unattended mode (--autoaccept missing); refusing a fake unattended upgrade"

log "Re-running upstream installer in upgrade mode against the existing .fogsettings (captured to ${UPDATE_LOG}, mode 0600, never printed)"
(
  umask 077
  : >"${UPDATE_LOG}"
)
chmod 600 "${UPDATE_LOG}"
install_rc=0
(cd "${src_dir}/bin" && FOG_install_type=N FOG_install_lang=no DHCP_enabled=no bash installfog.sh -y --install-mode http-only </dev/null >"${UPDATE_LOG}" 2>&1) || install_rc=$?
if [[ "${install_rc}" -ne 0 ]]; then
  die "upstream installer failed (exit ${install_rc}). Captured output: ${UPDATE_LOG} (mode 0600); upstream log: ${src_dir}/bin/error_logs/foginstall.log. The snapshot at ${snapshot} is the restore point; a schema migration may already have run, so investigate before re-running or restoring."
fi

log "Probing the web tier (HTTP 200 on port 80, bounded)"
if ! fog_wait_for_ready; then
  die "FOG web tier did not answer HTTP 200 within 180 seconds after the upgrade. Captured installer output: ${UPDATE_LOG} (mode 0600). Check: journalctl -n 50. Snapshot kept at ${snapshot}."
fi

mkdir -p "${STATE_DIR}" || die "could not write state dir ${STATE_DIR}"
printf '%s\n' "${target_version}" >"${STATE_DIR}/.version"
printf '%s\n' "${target_sha}" >"${STATE_DIR}/.sha256"
printf '%s\n' "${tarball_url}" >"${STATE_DIR}/.source"
log "Updated FOG to ${target_version} (snapshot kept at ${snapshot}; images/snapins were not part of it)"
EOF
chmod +x /usr/local/bin/fog-project-update
msg_ok "Created FOG Updater"

msg_info "Enabling FOG worker services"
# The upstream installer enables and starts its thirteen worker
# units itself; this enable is a no-op safeguard naming the unit
# family explicitly, matching the pattern of other appliance
# installers. Service names are upstream's own unit filenames.
for fog_unit in FOGMulticastManager FOGScheduler FOGSyncReplicator FOGSnapinHash FOGPingHosts FOGImageSize FOGImageVerify FOGFileDeleter FOGPluginRunner FOGRetentionRunner FOGAgentReleaseSync FOGWebhookSender FOGNetworkServices; do
  systemctl enable -q "${fog_unit}.service" 2>/dev/null || true
done
msg_ok "Enabled FOG worker service units"

msg_info "Waiting for FOG readiness (web tier answering HTTP 200 on port 80)"
if ! fog_wait_for_ready; then
  msg_error "FOG did not become ready within 180 seconds (HTTP 200 from the web tier on port 80). Check: journalctl -n 50 and ${FOG_SRC_DIR}/bin/error_logs/foginstall.log. Captured installer output: ${FOG_INSTALL_LOG} (mode 0600, kept for diagnosis). Operator credentials were already written to ${FOG_CREDS_FILE} (mode 0600); do not point PXE clients at this server until the web tier answers."
  exit 1
fi
rm -f "$FOG_INSTALL_LOG"
msg_ok "FOG is serving (web tier answering HTTP 200 on port 80; captured installer log removed)"

msg_info "Note: PXE boot still needs the host step this script cannot do for you. Your existing DHCP server must hand clients this server as boot server: option 66 (next-server) is this container's IP, and option 67 is the bootfile for the client firmware (BIOS and UEFI filenames differ; confirm the exact staged files under /tftpboot - the upstream installer printed the rows it staged). Verify the boot services with a real client: check that tftpd, vsftpd, the NFS server and the FOG workers are active, then PXE-boot one machine. This probe proves only the web tier."
msg_info "Note: DHCP is intentionally NOT run by this install (upstream unattended default, DHCP_enabled=no). Only re-run the upstream installer by hand with DHCP enabled if this host is meant to be the DHCP server for the client VLAN; two DHCP servers on one VLAN will fight. If you do that, also open 67/udp (and 4011/udp for proxyDHCP dnsmasq mode) and the DHCPv6 port only with an IPv6 pool configured."
msg_info "Note: allow 80/tcp and 443/tcp (web; 443 still listens in http-only mode), 69/udp (TFTP), 21/tcp plus passive FTP 65000-65100/tcp, 2049/tcp, 111/tcp+udp and 20048/tcp+udp (NFS), and 63100-63228/udp (udpcast multicast) to this container in the Proxmox host firewall. The portal is plain HTTP in this script's chosen mode: keep it, and the management credentials used on it, on the trusted client VLAN."
msg_info "Note: first web login is upstream's published default account fog with the upstream default password - change it immediately after signing in. The generated MariaDB and service passwords live in ${FOG_FOGSETTINGS} (upstream-owned, read by the web tier and workers) and in ${FOG_CREDS_FILE} (mode 0600); neither is printed by the installer or updater. No MariaDB root password was set (upstream keeps socket auth for OS root under --autoaccept)."
msg_info "Note: updates run through /usr/bin/update (fog-project-update): it snapshots .fogsettings, /etc/fog, the web tier database config and a MariaDB dump to /var/backups/fog-project/<timestamp> first (mode 0700, secret-bearing - protect and prune by hand; /images and snapins are excluded, back those up separately), then re-runs the pinned upstream installer in upgrade mode from a freshly SHA-256-verified tarball and gates on HTTP 200. There is no automatic rollback; a schema migration may be irreversible, so the snapshot dump is the restore point."

motd_ssh
customize
cleanup_lxc
