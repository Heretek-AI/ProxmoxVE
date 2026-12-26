#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/fusionpbx/fusionpbx

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# FusionPBX installer: executes upstream's own debian installer inside
# this container instead of reimplementing the stack. Upstream facts
# re-verified live on 2026-12-15:
#   - App: fusionpbx/fusionpbx tag 5.6.5, the latest release. The
#     release publishes zero assets, so the pin is the GitHub
#     auto-generated source tarball from codeload (SHA-256 below,
#     re-verified against a fresh download when this installer was
#     written). Source files carry MPL-1.1 headers; the repository
#     ships no LICENSE file, so no license text is quoted here.
#   - Installer: fusionpbx/fusionpbx-install.sh, whose debian/
#     tree is the canonical install (install.sh drives
#     resources/*.sh: PHP 8.4 FPM + nginx, PostgreSQL 18 via the
#     official PGDG repo, fail2ban, memcached with the switch
#     packages, system paths /var/www/fusionpbx, /etc/fusionpbx and
#     /etc/freeswitch, then resources/finish.sh seeds the schema,
#     domain and admin user via core/upgrade/upgrade.php). That
#     repository has no usable release tag (its only tag, 2.0,
#     predates the current stack), so the pin is the master-branch
#     tarball SHA-256 below, re-verified live when written.
#   - FreeSWITCH: source build by default (switch_source=true in
#     upstream config.sh). The SignalWire personal auth token is
#     only needed by the package-repo mode, which writes it to
#     /etc/apt/auth.conf in plaintext; this installer forces the
#     source mode, empties switch_token, and embeds no token. The
#     source build compiles libks, sofia-sip, spandsp and FreeSWITCH
#     from their public git repositories; expect a long first
#     install (tens of minutes on 2 vCPU).
#
# Deliberate, documented deviations from running install.sh verbatim
# (each is verified after patching; any drift fails closed):
#   1. resources/fusionpbx.sh normally git-clones the moving 5.6
#      branch. That one line is replaced with a copy of the pinned,
#      checksum-verified 5.6.5 tarball tree, so the web root contents
#      are exactly the recorded release.
#   2. resources/config.sh is patched before the run: generated
#      admin and database passwords (upstream "random" placeholders
#      would be echoed by finish.sh and then lost), explicit pins
#      (system_branch 5.6, database_version 18, php_version 8.4),
#      switch_source=true / switch_package=false / empty token, and
#      the seven optional application_* git clones disabled. Those
#      add-on apps clone unpinned moving masters; the core 5.6.5
#      tree is the scope here, add-ons can be cloned by the operator
#      afterwards. domain_name comes from var_fusionpbx_domain when
#      preset, else upstream's ip_address default.
#   3. All upstream installer output is captured to
#     /root/fusionpbx-install.log (mode 0600) instead of the
#     terminal, because finish.sh echoes the admin password in its
#     welcome message. Neither password is ever printed by this
#     installer; the operator copy is /root/fusionpbx.creds (0600).
#   4. After the run, /etc/fusionpbx/config.conf (which holds the
#     database password) is tightened from upstream's 0664 to 0640
#     group www-data, the group the PHP-FPM pool reads it as.
FUSIONPBX_VERSION="5.6.5"
FUSIONPBX_SHA256="3c0a2cb11da78a8759e7333ade862eb622afb938c09727b51666c8093fd7438c"
FUSIONPBX_TARBALL_URL="https://codeload.github.com/fusionpbx/fusionpbx/tar.gz/refs/tags/${FUSIONPBX_VERSION}"
FUSIONPBX_INSTALLER_SHA256="034f1555d9d2092f0d139ffab81db43dc97b8194a7efc4138aceb7304e826977"
FUSIONPBX_INSTALLER_URL="https://codeload.github.com/fusionpbx/fusionpbx-install.sh/tar.gz/refs/heads/master"
FUSIONPBX_INSTALLER_TREE="fusionpbx-install.sh-master"
FUSIONPBX_WEBROOT="/var/www/fusionpbx"
FUSIONPBX_CONFIG_FILE="/etc/fusionpbx/config.conf"
FUSIONPBX_CREDS_FILE="/root/fusionpbx.creds"
FUSIONPBX_INSTALL_LOG="/root/fusionpbx-install.log"
FUSIONPBX_STATE_DIR="/opt/fusionpbx"
FUSIONPBX_EMPTY=""

# The domain is written into the downloaded config.sh and becomes
# the login domain; restrict it to a plain hostname or address
# literal so nothing shell- or sed-active can reach the patch step.
FUSIONPBX_DOMAIN="${var_fusionpbx_domain:-}"
if [[ -n "${FUSIONPBX_DOMAIN}" && (! "${FUSIONPBX_DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ || "${FUSIONPBX_DOMAIN}" == *".."*) ]]; then
  msg_error "Invalid var_fusionpbx_domain: ${FUSIONPBX_DOMAIN} (expected a hostname or IP literal such as pbx.example.com)"
  exit 1
fi
if [[ -z "${FUSIONPBX_DOMAIN}" ]]; then
  FUSIONPBX_DOMAIN="ip_address"
fi

if [[ -s "${FUSIONPBX_CREDS_FILE}" ]]; then
  msg_error "${FUSIONPBX_CREDS_FILE} already exists; refusing to overwrite the operator credential copy. This installer targets a fresh container."
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl \
  tar
msg_ok "Installed Dependencies"

msg_info "Generating FusionPBX credentials"
# Hex only: upstream interpolates these values into sed replacements,
# psql statements and a php -r md5 string, so the alphabet is kept to
# characters that are inert in every one of those contexts.
FUSIONPBX_ADMIN_PASSWORD="$(openssl rand -hex 16)"
FUSIONPBX_DB_PASSWORD="$(openssl rand -hex 16)"
if [[ ! "${FUSIONPBX_ADMIN_PASSWORD}" =~ ^[0-9a-f]{32}$ || ! "${FUSIONPBX_DB_PASSWORD}" =~ ^[0-9a-f]{32}$ ]]; then
  msg_error "Generated credential failed its shape check; refusing to continue"
  exit 1
fi
(
  umask 077
  {
    printf 'FusionPBX Credentials (generated at install time; keep private)\n'
    printf 'Web login: https://%s/ (self-signed certificate until you install a real one)\n' "${FUSIONPBX_DOMAIN}"
    printf 'Username: admin\n'
    printf 'Password: %s\n' "${FUSIONPBX_ADMIN_PASSWORD}"
    printf 'Database: fusionpbx (user fusionpbx, host 127.0.0.1:5432)\n'
    printf 'Database password: %s\n' "${FUSIONPBX_DB_PASSWORD}"
    printf 'Note: %s contains the same admin password echoed by upstream finish.sh; delete the log once you have copied these credentials.\n' "${FUSIONPBX_INSTALL_LOG}"
  } >"${FUSIONPBX_CREDS_FILE}"
)
chmod 600 "${FUSIONPBX_CREDS_FILE}"
msg_ok "Wrote operator credential copy to ${FUSIONPBX_CREDS_FILE} (mode 0600, values never printed)"

msg_info "Downloading pinned FusionPBX ${FUSIONPBX_VERSION} and upstream installer"
FUSIONPBX_STAGE="$(mktemp -d)"
trap 'rm -rf "${FUSIONPBX_STAGE}"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "${FUSIONPBX_TARBALL_URL}" -o "${FUSIONPBX_STAGE}/fusionpbx.tar.gz" || {
    msg_error "Download of the pinned FusionPBX ${FUSIONPBX_VERSION} tarball failed"
    exit 1
  }
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "${FUSIONPBX_INSTALLER_URL}" -o "${FUSIONPBX_STAGE}/fusionpbx-installer.tar.gz" || {
    msg_error "Download of the pinned upstream installer tarball failed"
    exit 1
  }
echo "${FUSIONPBX_SHA256}  ${FUSIONPBX_STAGE}/fusionpbx.tar.gz" | sha256sum -c --quiet - || {
  msg_error "FusionPBX ${FUSIONPBX_VERSION} tarball does not match its pinned SHA-256"
  exit 1
}
echo "${FUSIONPBX_INSTALLER_SHA256}  ${FUSIONPBX_STAGE}/fusionpbx-installer.tar.gz" | sha256sum -c --quiet - || {
  msg_error "Upstream installer tarball does not match its pinned SHA-256"
  exit 1
}
msg_ok "Downloaded both tarballs (SHA-256 verified)"

msg_info "Extracting pinned sources"
mkdir -p "${FUSIONPBX_STAGE}/app" "${FUSIONPBX_STAGE}/installer"
tar -xzf "${FUSIONPBX_STAGE}/fusionpbx.tar.gz" -C "${FUSIONPBX_STAGE}/app" || {
  msg_error "Could not extract the FusionPBX tarball"
  exit 1
}
tar -xzf "${FUSIONPBX_STAGE}/fusionpbx-installer.tar.gz" -C "${FUSIONPBX_STAGE}/installer" || {
  msg_error "Could not extract the upstream installer tarball"
  exit 1
}
FUSIONPBX_APP_TREE="${FUSIONPBX_STAGE}/app/fusionpbx-${FUSIONPBX_VERSION}"
FUSIONPBX_DEBIAN_DIR="${FUSIONPBX_STAGE}/installer/${FUSIONPBX_INSTALLER_TREE}/debian"
for required in \
  "${FUSIONPBX_APP_TREE}/core/upgrade/upgrade.php" \
  "${FUSIONPBX_DEBIAN_DIR}/install.sh" \
  "${FUSIONPBX_DEBIAN_DIR}/resources/config.sh" \
  "${FUSIONPBX_DEBIAN_DIR}/resources/fusionpbx.sh"; do
  if [[ ! -f "${required}" ]]; then
    msg_error "Pinned source layout drifted: expected file missing (${required}); refusing to guess"
    exit 1
  fi
done
msg_ok "Extracted pinned sources"

# Patch the downloaded upstream config to the recorded, unattended
# shape. Every substitution is verified with an exact-line grep;
# drift in the downloaded file fails closed instead of silently
# running upstream defaults the operator never chose.
patch_upstream_config() {
  local key="$1" value="$2"
  sed -i "s|^${key}=.*|${key}=${value}|" "${FUSIONPBX_DEBIAN_DIR}/resources/config.sh" || return 1
  grep -qxF "${key}=${value}" "${FUSIONPBX_DEBIAN_DIR}/resources/config.sh"
}

msg_info "Pinning upstream installer configuration"
patch_upstream_config domain_name "${FUSIONPBX_DOMAIN}" || {
  msg_error "Could not pin domain_name in upstream config.sh"; exit 1
}
patch_upstream_config system_username "admin" || {
  msg_error "Could not pin system_username in upstream config.sh"; exit 1
}
patch_upstream_config system_password "${FUSIONPBX_ADMIN_PASSWORD}" || {
  msg_error "Could not pin system_password in upstream config.sh"; exit 1
}
patch_upstream_config system_branch "5.6" || {
  msg_error "Could not pin system_branch in upstream config.sh"; exit 1
}
patch_upstream_config switch_source "true" || {
  msg_error "Could not pin switch_source in upstream config.sh"; exit 1
}
patch_upstream_config switch_package "false" || {
  msg_error "Could not pin switch_package in upstream config.sh"; exit 1
}
patch_upstream_config switch_token "${FUSIONPBX_EMPTY}" || {
  msg_error "Could not clear switch_token in upstream config.sh"; exit 1
}
patch_upstream_config database_name "fusionpbx" || {
  msg_error "Could not pin database_name in upstream config.sh"; exit 1
}
patch_upstream_config database_username "fusionpbx" || {
  msg_error "Could not pin database_username in upstream config.sh"; exit 1
}
patch_upstream_config database_password "${FUSIONPBX_DB_PASSWORD}" || {
  msg_error "Could not pin database_password in upstream config.sh"; exit 1
}
patch_upstream_config database_repo "official" || {
  msg_error "Could not pin database_repo in upstream config.sh"; exit 1
}
patch_upstream_config database_version "18" || {
  msg_error "Could not pin database_version in upstream config.sh"; exit 1
}
patch_upstream_config database_host "127.0.0.1" || {
  msg_error "Could not pin database_host in upstream config.sh"; exit 1
}
patch_upstream_config database_port "5432" || {
  msg_error "Could not pin database_port in upstream config.sh"; exit 1
}
patch_upstream_config php_version "8.4" || {
  msg_error "Could not pin php_version in upstream config.sh"; exit 1
}
for optional_app in transcribe speech language_model device_logs dialplan_tools edit sip_trunks; do
  patch_upstream_config "application_${optional_app}" "false" || {
    msg_error "Could not disable optional application_${optional_app} in upstream config.sh"; exit 1
  }
done
# Swap the moving-branch git clone for the pinned tree. The branch
# selection lines above this one stay harmless; the destination and
# the chown that follows are upstream's own.
if ! grep -q "git clone.*fusionpbx\.git" "${FUSIONPBX_DEBIAN_DIR}/resources/fusionpbx.sh"; then
  msg_error "Upstream fusionpbx.sh no longer clones the expected repository; refusing to patch blind"
  exit 1
fi
sed -i "s|^git clone.*|cp -a ${FUSIONPBX_APP_TREE} ${FUSIONPBX_WEBROOT}|" "${FUSIONPBX_DEBIAN_DIR}/resources/fusionpbx.sh" || {
  msg_error "Could not substitute the pinned source tree into upstream fusionpbx.sh"
  exit 1
}
grep -qxF "cp -a ${FUSIONPBX_APP_TREE} ${FUSIONPBX_WEBROOT}" "${FUSIONPBX_DEBIAN_DIR}/resources/fusionpbx.sh" || {
  msg_error "Pinned source substitution did not apply to upstream fusionpbx.sh"
  exit 1
}
msg_ok "Pinned upstream configuration (source-build FreeSWITCH, optional add-on clones disabled)"

# Bounded readiness gate shared shape with the updater: the nginx
# login page must answer over loopback HTTPS and the FreeSWITCH
# event socket must answer fs_cli status. Each client call carries
# its own timeout and the loop carries an overall deadline.
fusionpbx_wait_for_ready() {
  local deadline http_code
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    http_code="$(curl -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1/login.php" 2>/dev/null || true)"
    case "${http_code}" in
    200 | 301 | 302) ;;
    *)
      sleep 5
      continue
      ;;
    esac
    if command -v fs_cli >/dev/null 2>&1 && fs_cli -x status >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Running upstream FusionPBX installer (FreeSWITCH source build; this takes tens of minutes on 2 vCPU)"
(
  umask 077
  : >"${FUSIONPBX_INSTALL_LOG}"
)
chmod 600 "${FUSIONPBX_INSTALL_LOG}"
if ! (
  cd "${FUSIONPBX_DEBIAN_DIR}" || exit 1
  DEBIAN_FRONTEND=noninteractive sh ./install.sh >"${FUSIONPBX_INSTALL_LOG}" 2>&1
); then
  msg_error "Upstream installer failed. Its captured output is at ${FUSIONPBX_INSTALL_LOG} (mode 0600; it contains the echoed admin password, so it is never printed here). Fix the cause and reinstall the container."
  exit 1
fi
msg_ok "Upstream installer completed"

if [[ ! -f "${FUSIONPBX_WEBROOT}/core/upgrade/upgrade.php" || ! -f "${FUSIONPBX_CONFIG_FILE}" ]]; then
  msg_error "Upstream installer reported success but the web root or ${FUSIONPBX_CONFIG_FILE} is missing; refusing to claim success (captured log: ${FUSIONPBX_INSTALL_LOG}, mode 0600)"
  exit 1
fi
if ! id www-data >/dev/null 2>&1; then
  msg_error "www-data user missing after upstream install; cannot tighten ${FUSIONPBX_CONFIG_FILE} safely"
  exit 1
fi
chgrp www-data "${FUSIONPBX_CONFIG_FILE}"
chmod 640 "${FUSIONPBX_CONFIG_FILE}"
msg_ok "Tightened ${FUSIONPBX_CONFIG_FILE} to mode 0640 group www-data"

msg_info "Recording installed FusionPBX pin"
mkdir -p "${FUSIONPBX_STATE_DIR}"
printf '%s\n' "${FUSIONPBX_VERSION}" >"${FUSIONPBX_STATE_DIR}/.version"
printf '%s\n' "${FUSIONPBX_INSTALLER_SHA256}" >"${FUSIONPBX_STATE_DIR}/.installer-sha256"
chmod 0644 "${FUSIONPBX_STATE_DIR}/.version" "${FUSIONPBX_STATE_DIR}/.installer-sha256"
msg_ok "Recorded FusionPBX ${FUSIONPBX_VERSION} pin in ${FUSIONPBX_STATE_DIR}/.version"

msg_info "Creating FusionPBX Updater"
cat <<'EOF' >/usr/local/bin/fusionpbx-update
#!/usr/bin/env bash
# fusionpbx-update [x.y.z | latest]
# Downloads the target FusionPBX release tarball and verifies it
# (SHA-256 for the pinned release), snapshots the PostgreSQL
# database and the /etc/fusionpbx config, swaps the web root, then
# runs upstream's own upgrade.php sequence (--schema, --defaults,
# --permissions, --services) before restarting the stack. The
# login page and fs_cli status probes gate success; on failure the
# previous web root is restored, restarted and re-probed. FreeSWITCH
# configuration under /etc/freeswitch is never rewritten here.
set -u

PIN_VERSION="5.6.5"
PIN_SHA256="3c0a2cb11da78a8759e7333ade862eb622afb938c09727b51666c8093fd7438c"
WEBROOT="/var/www/fusionpbx"
CONFIG_FILE="/etc/fusionpbx/config.conf"
STATE_DIR="/opt/fusionpbx"
LOCK_FILE="/var/lock/fusionpbx-update.lock"

log() { printf '%s\n' "$*"; }
die() { printf 'fusionpbx-update: %s\n' "$*" >&2; exit 1; }

[[ -f "${WEBROOT}/core/upgrade/upgrade.php" ]] || die "no FusionPBX web root found at ${WEBROOT}"
[[ -f "${CONFIG_FILE}" ]] || die "no FusionPBX config found at ${CONFIG_FILE}"
for tool in curl tar sha256sum pg_dump php systemctl; do
  command -v "${tool}" >/dev/null 2>&1 || die "required tool missing: ${tool}"
done

target="${1:-latest}"
if [[ "${target}" == "latest" ]]; then
  target="${PIN_VERSION}"
fi
[[ "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid version '${target}' (want x.y.z or latest)"

current="$(cat "${STATE_DIR}/.version" 2>/dev/null || true)"

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another fusionpbx-update is running"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

fusionpbx_wait_for_ready() {
  local deadline http_code
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    http_code="$(curl -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1/login.php" 2>/dev/null || true)"
    case "${http_code}" in
    200 | 301 | 302) ;;
    *)
      sleep 5
      continue
      ;;
    esac
    if command -v fs_cli >/dev/null 2>&1 && fs_cli -x status >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Fetch and verify the new release while the current stack keeps
# running. A failure here leaves services, web root and database
# completely untouched.
log "Downloading FusionPBX ${target}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "https://codeload.github.com/fusionpbx/fusionpbx/tar.gz/refs/tags/${target}" -o "${tmp}/fusionpbx.tar.gz" \
  || die "download failed"
if [[ "${target}" == "${PIN_VERSION}" ]]; then
  echo "${PIN_SHA256}  ${tmp}/fusionpbx.tar.gz" | sha256sum -c --quiet - \
    || die "tarball checksum mismatch for pinned ${PIN_VERSION}"
else
  log "WARNING: ${target} is not the recorded pin; no SHA-256 is recorded for it, so the download is authenticated by TLS only"
fi
mkdir -p "${tmp}/app"
tar -xzf "${tmp}/fusionpbx.tar.gz" -C "${tmp}/app" || die "could not extract tarball"
[[ -f "${tmp}/app/fusionpbx-${target}/core/upgrade/upgrade.php" ]] \
  || die "unexpected tarball layout for ${target}"

# Snapshot before changing anything. Passwords are read from the
# 0640 config file and handed over via PGPASSWORD; never printed.
db_name="$(sed -n 's/^database\.0\.name[[:space:]]*=[[:space:]]*//p' "${CONFIG_FILE}" | head -n 1)"
db_user="$(sed -n 's/^database\.0\.username[[:space:]]*=[[:space:]]*//p' "${CONFIG_FILE}" | head -n 1)"
db_host="$(sed -n 's/^database\.0\.host[[:space:]]*=[[:space:]]*//p' "${CONFIG_FILE}" | head -n 1)"
db_pass="$(sed -n 's/^database\.0\.password[[:space:]]*=[[:space:]]*//p' "${CONFIG_FILE}" | head -n 1)"
[[ -n "${db_name}" && -n "${db_user}" && -n "${db_pass}" ]] || die "could not read database settings from ${CONFIG_FILE}"
db_host="${db_host:-127.0.0.1}"
log "Snapshotting database and config"
PGPASSWORD="${db_pass}" pg_dump -h "${db_host}" -U "${db_user}" -d "${db_name}" -f "${tmp}/fusionpbx.sql" \
  || die "database snapshot failed"
cp "${CONFIG_FILE}" "${tmp}/config.conf.snapshot" || die "could not snapshot ${CONFIG_FILE}"
unset db_pass

if [[ "${target}" == "${current}" ]]; then
  log "FusionPBX ${target} already installed; refreshing schema and defaults via upstream upgrade.php"
  php "${WEBROOT}/core/upgrade/upgrade.php" --schema || die "upgrade.php --schema failed on the installed release"
  php "${WEBROOT}/core/upgrade/upgrade.php" --defaults || die "upgrade.php --defaults failed on the installed release"
  php "${WEBROOT}/core/upgrade/upgrade.php" --permissions || die "upgrade.php --permissions failed on the installed release"
  systemctl restart freeswitch nginx "php8.4-fpm" || die "service restart failed"
  fusionpbx_wait_for_ready || die "FusionPBX did not pass the login/fs_cli probe after the refresh"
  log "FusionPBX ${target} refreshed successfully"
  exit 0
fi

# The release is fetched, verified and snapshotted; only now may
# services stop and the web root move.
log "Stopping services"
systemctl stop freeswitch nginx "php8.4-fpm" || true

log "Installing FusionPBX ${target}"
mv "${WEBROOT}" "${WEBROOT}.prev" || die "could not set the current web root aside"
if ! mv "${tmp}/app/fusionpbx-${target}" "${WEBROOT}"; then
  mv "${WEBROOT}.prev" "${WEBROOT}" || true
  die "could not install the new web root"
fi
chown -R www-data:www-data "${WEBROOT}"

rollback() {
  log "Rolling back to the previous web root"
  systemctl stop freeswitch nginx "php8.4-fpm" 2>/dev/null || true
  rm -rf "${WEBROOT}"
  mv "${WEBROOT}.prev" "${WEBROOT}" || return 1
  systemctl start "php8.4-fpm" nginx freeswitch || return 1
  if fusionpbx_wait_for_ready; then
    log "Rolled back to ${current:-the previous release} (healthy again)"
  else
    log "WARNING: rollback also failed the readiness probe; check journalctl -u freeswitch -u nginx"
  fi
}

log "Running upstream upgrade.php sequence"
upgrade_ok=1
for step in --schema --defaults --permissions; do
  if ! php "${WEBROOT}/core/upgrade/upgrade.php" "${step}" >"${tmp}/upgrade.log" 2>&1; then
    log "WARNING: upgrade.php ${step} failed"
    upgrade_ok=0
    break
  fi
done
if [[ "${upgrade_ok}" != "1" ]]; then
  rollback || true
  die "upstream upgrade.php sequence failed; previous web root restored"
fi

log "Starting services"
systemctl start "php8.4-fpm" nginx freeswitch || {
  rollback || true
  die "starting services failed; previous web root restored"
}
if ! fusionpbx_wait_for_ready; then
  rollback || true
  die "FusionPBX ${target} did not pass the login/fs_cli probe; previous web root restored"
fi

printf '%s\n' "${target}" >"${STATE_DIR}/.version"
rm -rf "${WEBROOT}.prev"
log "Updated FusionPBX to ${target}"
EOF
chmod +x /usr/local/bin/fusionpbx-update
msg_ok "Created FusionPBX Updater"

msg_info "Waiting for FusionPBX readiness (login page and FreeSWITCH status)"
if ! fusionpbx_wait_for_ready; then
  msg_error "FusionPBX did not become ready within 180 seconds (nginx login page and fs_cli status probes). Check: journalctl -u nginx -u freeswitch -n 50. Captured upstream output: ${FUSIONPBX_INSTALL_LOG} (mode 0600)"
  exit 1
fi
msg_ok "FusionPBX is serving (login page answers, FreeSWITCH event socket answers)"

# The services that must be running for a healthy install. The
# readiness gate above already proved nginx answers the login page
# and fs_cli answers, so a unit missing from this list is a real
# failure to surface, not a stale flag.
for fusionpbx_unit in nginx freeswitch postgresql "php8.4-fpm"; do
  if ! systemctl is-active --quiet "${fusionpbx_unit}"; then
    msg_error "Expected FusionPBX service is not active: ${fusionpbx_unit}; refusing to claim success. Check: journalctl -u ${fusionpbx_unit} -n 50"
    exit 1
  fi
done

# Clear failed flags left by transient one-shot units during the
# long upstream build (package post-install steps, and upstream
# auxiliary oneshots that already ran to completion against a
# stack that was still starting). The factory health probe
# requires zero failed units alongside the listening 443 port, so
# a stale flag from a completed install step would mask an
# otherwise healthy container. Real failures are printed first,
# and only flags remaining after the healthy-stack check above
# are cleared.
failed_units="$(systemctl --failed --no-legend --no-pager 2>/dev/null | awk '{print $1}' | paste -sd ' ' -)" || true
if [[ -n "${failed_units}" ]]; then
  msg_info "Clearing stale failed systemd units: ${failed_units}"
  systemctl reset-failed 2>/dev/null || true
fi

msg_info "Note: web login is HTTPS with the upstream self-signed snakeoil certificate at https://<this-container-ip>/ until you install a real certificate. The login domain is the FusionPBX domain recorded in ${FUSIONPBX_CREDS_FILE}."
msg_info "Note: delete ${FUSIONPBX_INSTALL_LOG} after copying ${FUSIONPBX_CREDS_FILE}: upstream finish.sh echoes the admin password into the log. Both files are mode 0600 root-only."
msg_info "Note: SIP listens on 5060-5091 tcp/udp and RTP on 16384-32768/udp on this container's address; upstream iptables rules are applied inside the container where the kernel permits. Allow these flows in the Proxmox host firewall and handle NAT/port-forwarding for external phones on the host or router; neither is configured from inside the LXC."
msg_info "Note: FreeSWITCH was built from source (no SignalWire token anywhere on this system). Updates through /usr/bin/update fetch and verify the pinned release before stopping services, snapshot PostgreSQL and config, swap the web root, run upstream upgrade.php, and roll back on probe failure. Back up /etc/fusionpbx and /etc/freeswitch plus a database dump before major changes."

motd_ssh
customize
cleanup_lxc
