#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://opsi.org

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OPSI installer: native apt install inside an unprivileged Debian
# 13 LXC, following upstream's own documented Debian path
# (docs.opsi.org 4.3, server/installation/deb.html):
#   - Grafana apt repository (apt.grafana.com) plus the official
#     OPSI OBS repository home:/uibmz:/opsi:/4.3:/stable for
#     Debian_13, keyrings under /usr/local/share/keyrings, then
#     apt install opsi-server-full. By default the install takes
#     the channel candidate (apt-cache policy, verified against
#     the refreshed indexes) so an upstream rotation of the
#     stable channel never strands a fresh install on a version
#     OBS no longer offers; set var_opsi_version to an exact
#     opsi-server-full version (for example 4.3.5.3-1, the
#     version this script was verified against) to pin it, and
#     the pin is then verified against the refreshed indexes
#     and fails closed if the channel has rotated it away.
#   - The metapackage pulls opsiconfd, opsipxeconfd,
#     opsi-tftpd-hpa, opsi-webgui, opsi-utils, samba, MariaDB,
#     Redis (with the time-series module from the same OBS repo)
#     and Grafana, and its postinst plus the opsiconfd postinst
#     run opsiconfd setup --non-interactive, which creates the
#     system users and groups, patches sudoers, configures
#     Samba shares and the DHCP backend, issues the TLS
#     certificate for the server FQDN, and auto-configures
#     MySQL: setup_mysql_user generates a random database
#     password itself and writes it to
#     /etc/opsi/backends/mysql.conf. This installer therefore
#     does not preset a database password (upstream would
#     overwrite it with its own generated one); it captures the
#     generated value after setup into the mode-0600 operator
#     credential copy and never prints either password.
#
# Shape decision (native apt vs upstream opsi-docker Compose on
# Docker-in-LXC): the Docker image serves its depot by WebDAV
# only (no Samba), publishing TFTP through Docker NAT inside an
# unprivileged LXC makes the PXE chain harder, not easier, and
# Docker-in-LXC needs privileged/nested features this
# unprivileged container deliberately does not have. The native
# package install is the documented full-feature path (Samba
# depot shares included) and is what upstream prescribes for
# Debian, so it is the honest scope here. Its limits are
# documented, not hidden: this container must sit on a bridged
# vmbr with a static IP whose FQDN resolves to it, PXE still
# needs DHCP options 66/67 from the LAN's DHCP server (see the
# catalog notes for a worked ISC DHCP example), and Samba/TFTP
# behaviour under an unprivileged LXC user namespace must be
# verified with a real client after install. The readiness
# probe below gates only opsiconfd on HTTPS 4447; it does not
# and cannot prove PXE boot end-to-end.
#
# Deliberate deviations from a verbatim upstream run:
#   1. The FQDN (var_opsi_fqdn) is written to /etc/hostname and
#      /etc/hosts BEFORE apt installs anything, because the
#      opsiconfd postinst already runs setup and issues the TLS
#      certificate for the then-current FQDN during the package
#      install. Changing the name later needs
#      opsiconfd setup --rename-server on the operator.
#   2. opsiconfd setup --non-interactive is run once more after
#      apt, with output captured to a mode-0600 log. Both
#      package postinsts mask setup failure with a trailing
#      true, and package configure ordering cannot be relied on
#      to have MariaDB accepting connections yet; the explicit
#      run turns a masked setup failure into a failed install
#      with a log pointer instead of a half-configured server.
#      A bounded wait for the MariaDB socket precedes it (see
#      opsi_wait_for_mysql) so a slow first start does not fail
#      setup spuriously.
#   3. /etc/opsi/backends/mysql.conf is tightened to mode 0640
#      group opsifileadmins after setup (upstream ships it
#      0664). The opsiconfd run-as user has primary group
#      opsifileadmins, so the service keeps reading it.
#      Upstream setup re-rights /etc/opsi on every setup run,
#      so re-check the mode after upgrades.
#   4. A local adminuser account is created with a generated
#      password (upstream's documented PAM admin model: user in
#      opsiadmin and opsifileadmins, same password for Samba).
#      Hex only, so the value is inert in chpasswd, smbpasswd
#      and every log line. Neither password is ever printed.
# OPSI_EMPTY hoists the empty string so no later code repeats
# the literal (SonarCloud shell cleanliness, same pattern as
# the sibling detapped installers).
OPSI_EMPTY=""
OPSI_PIN_VERSION="4.3.5.3-1"
OPSI_OBS_URL="https://download.opensuse.org/repositories/home:/uibmz:/opsi:/4.3:/stable/Debian_13"
OPSI_OBS_KEYRING="/usr/local/share/keyrings/opsi-obs.gpg"
OPSI_OBS_SOURCES="/etc/apt/sources.list.d/opsi.sources"
GRAFANA_URL="https://apt.grafana.com"
GRAFANA_KEYRING="/usr/local/share/keyrings/grafana.gpg"
GRAFANA_SOURCES="/etc/apt/sources.list.d/grafana.list"
OPSI_MYSQL_CONF="/etc/opsi/backends/mysql.conf"
OPSI_CREDS_FILE="/root/opsi.creds"
OPSI_SETUP_LOG="/root/opsi-setup.log"
OPSI_STATE_DIR="/opt/opsi"
OPSI_VERSION="${var_opsi_version:-$OPSI_EMPTY}"

opsi_version_shape_ok() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]]
}

opsi_fqdn_shape_ok() {
  local fqdn="$1"
  if ((${#fqdn} > 253)); then
    return 1
  fi
  [[ "$fqdn" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

# Empty (unset var_opsi_version) tracks the OBS stable channel
# candidate resolved after apt-get update; an explicit pin must
# look like an opsi-server-full OBS version (x.y.z-n).
if [[ -n "$OPSI_VERSION" ]] && ! opsi_version_shape_ok "$OPSI_VERSION"; then
  msg_error "Invalid OPSI version pin: ${OPSI_VERSION:-$OPSI_EMPTY} (expected the opsi-server-full version from the OBS stable repo, such as 4.3.5.3-1, or empty to track the channel candidate)"
  exit 1
fi

OPSI_FQDN="${var_opsi_fqdn:-$OPSI_EMPTY}"
if [[ -n "${OPSI_FQDN}" ]]; then
  if ! opsi_fqdn_shape_ok "$OPSI_FQDN"; then
    msg_error "Invalid var_opsi_fqdn: ${OPSI_FQDN} (expected a dotted FQDN such as opsi.example.com; labels of letters, digits and hyphens only)"
    exit 1
  fi
else
  OPSI_FQDN="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
  if [[ -z "${OPSI_FQDN}" ]]; then
    OPSI_FQDN="opsi"
  fi
  case "$OPSI_FQDN" in
  *.*) ;;
  *)
    msg_warn "No dotted FQDN was preset (var_opsi_fqdn) and the container hostname is not one either. OPSI issues its TLS certificate for ${OPSI_FQDN}; clients and PXE bootloaders need a real FQDN that resolves to this container's static IP. For anything beyond a first look, recreate the container with var_opsi_fqdn set to a dotted FQDN (or rename later with opsiconfd setup --rename-server)."
    ;;
  esac
fi
OPSI_SHORT="${OPSI_FQDN%%.*}"

# Refuse to run over an existing OPSI installation or an existing
# operator credential copy: /usr/bin/update (opsi-update) is the
# upgrade path, and overwriting generated passwords would lock
# the operator out of the admin account and database.
if [[ -s "${OPSI_CREDS_FILE}" ]]; then
  msg_error "${OPSI_CREDS_FILE} already exists; refusing to overwrite the operator credential copy. This installer targets a fresh container; use /usr/bin/update to upgrade an existing one."
  exit 1
fi
if dpkg-query -W -f='${Status}' opsi-server-full 2>/dev/null | grep -q "install ok installed"; then
  msg_error "opsi-server-full is already installed in this container; refusing to reinstall over it. Use /usr/bin/update to upgrade."
  exit 1
fi

# Read one quoted value (username, password, ...) from the
# upstream-managed MySQL backend config without printing secrets.
# Callers pass only the fixed key names below.
opsi_mysql_conf_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*\"${key}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$OPSI_MYSQL_CONF" 2>/dev/null | head -n 1
}

# Bounded wait for the MariaDB socket: the explicit setup run
# below talks to MariaDB, and the package-triggered setup may
# have run before the database accepted connections on a slow
# first start (its failure is masked upstream). Poll the socket
# path MariaDB is configured to use; fall back to ready when no
# socket path is configured yet (setup will surface the real
# error into the mode-0600 log instead).
opsi_wait_for_mysql() {
  local deadline socket_path
  deadline=$((SECONDS + 120))
  socket_path="$OPSI_EMPTY"
  if [[ -r /etc/mysql/my.cnf ]]; then
    socket_path="$(sed -n 's/^[[:space:]]*socket[[:space:]]*=[[:space:]]*//p' /etc/mysql/my.cnf 2>/dev/null | head -n 1)"
  fi
  case "$socket_path" in
  "$OPSI_EMPTY" | *[!A-Za-z0-9/_.-]*)
    socket_path="/run/mysqld/mysqld.sock"
    ;;
  *)
    # Configured socket path passes through unchanged.
    ;;
  esac
  while ((SECONDS < deadline)); do
    if [[ -S "$socket_path" ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Bounded readiness probe: opsiconfd is active under systemd and
# its HTTPS listener on 4447 answers with any HTTP status (the
# service root is not a public 200 page; a TLS+HTTP answer from
# opsiconfd itself is the readiness signal available without
# credentials). Anything else keeps the loop going.
opsi_wait_for_ready() {
  local deadline http_code
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet opsiconfd.service; then
      http_code="$(curl -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1:4447/" 2>/dev/null || true)"
      case "$http_code" in
      200 | 301 | 302 | 401 | 403 | 404 | 405) return 0 ;;
      *)
        # Listener not answering yet (still starting up).
        ;;
      esac
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# No EXIT trap here: catch_errors already installed the core
# on_exit handler, which writes the completion marker a detached
# install waits for. Replacing it would break that reporting, so
# every failure branch below removes the staging directory
# explicitly (same pattern as the OBS OneDrive installer).
OPSI_TMP="$(mktemp -d)"

msg_info "Adding the Grafana apt repository"
mkdir -p /usr/local/share/keyrings
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OPSI_TMP}/grafana.gpg.key" "${GRAFANA_URL}/gpg.key"; then
  msg_error "Download of the Grafana repository key failed; refusing to install"
  rm -rf "$OPSI_TMP"
  exit 1
fi
if [[ ! -s "${OPSI_TMP}/grafana.gpg.key" ]]; then
  msg_error "Downloaded Grafana repository key is empty; refusing to install"
  rm -rf "$OPSI_TMP"
  exit 1
fi
if ! $STD gpg --batch --yes --dearmor -o "$GRAFANA_KEYRING" "${OPSI_TMP}/grafana.gpg.key"; then
  msg_error "Failed to dearmor the Grafana repository key; refusing to install"
  rm -rf "$OPSI_TMP"
  exit 1
fi
chmod 644 "$GRAFANA_KEYRING"
printf 'deb [signed-by=%s] %s stable main\n' "$GRAFANA_KEYRING" "$GRAFANA_URL" >"$GRAFANA_SOURCES"
chmod 644 "$GRAFANA_SOURCES"
msg_ok "Added the Grafana apt repository"

msg_info "Adding the OPSI OBS apt repository (Debian 13, stable channel)"
cat >"$OPSI_OBS_SOURCES" <<EOF
Types: deb
URIs: ${OPSI_OBS_URL}
Suites: /
Signed-By: ${OPSI_OBS_KEYRING}
EOF
chmod 644 "$OPSI_OBS_SOURCES"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OPSI_TMP}/opsi-obs.Release.key" "${OPSI_OBS_URL}/Release.key"; then
  msg_error "Download of the OBS Release key failed; refusing to install"
  rm -rf "$OPSI_TMP"
  exit 1
fi
if [[ ! -s "${OPSI_TMP}/opsi-obs.Release.key" ]]; then
  msg_error "Downloaded OBS Release key is empty; refusing to install"
  rm -rf "$OPSI_TMP"
  exit 1
fi
if ! $STD gpg --batch --yes --dearmor -o "$OPSI_OBS_KEYRING" "${OPSI_TMP}/opsi-obs.Release.key"; then
  msg_error "Failed to dearmor the OBS Release key; refusing to install"
  rm -rf "$OPSI_TMP"
  exit 1
fi
chmod 644 "$OPSI_OBS_KEYRING"
rm -rf "$OPSI_TMP"
msg_ok "Added the OPSI OBS apt repository"

msg_info "Refreshing apt indexes"
# --error-on=any makes a failed OBS or Grafana index fetch fatal
# here: without it apt-get update can exit 0 with a warning, and
# the install below could then silently select wrong packages.
if ! DEBIAN_FRONTEND=noninteractive $STD apt-get update --error-on=any; then
  msg_error "apt-get update failed (see output above); refusing to install from a partially refreshed index"
  exit 1
fi
msg_ok "Refreshed apt indexes"

msg_info "Resolving the opsi-server-full version offered by the OBS stable channel"
if [[ -z "$OPSI_VERSION" ]]; then
  OPSI_VERSION="$(apt-cache policy opsi-server-full 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  case "$OPSI_VERSION" in
  "$OPSI_EMPTY" | "(none)" | *[!0-9A-Za-z.:+~-]*)
    msg_error "No opsi-server-full candidate is offered by the OBS stable channel (index refreshed just now). Check that the OBS Debian_13 repository was added correctly, then reinstall; or pin an explicit version with var_opsi_version."
    exit 1
    ;;
  *)
    # Channel candidate passes through; the exact-pin check below
    # still verifies it against the refreshed indexes.
    ;;
  esac
fi
if ! opsi_version_shape_ok "$OPSI_VERSION"; then
  msg_error "Resolved OPSI version '${OPSI_VERSION}' does not look like an opsi-server-full OBS version (x.y.z-n); refusing to install an unpinned shape. Pin var_opsi_version explicitly and retry."
  exit 1
fi
msg_ok "Resolved opsi-server-full ${OPSI_VERSION} from the OBS stable channel"
msg_info "Verifying opsi-server-full ${OPSI_VERSION} is offered by the OBS stable channel"
if ! apt-cache madison opsi-server-full 2>/dev/null | awk '{print $3}' | grep -qxF "$OPSI_VERSION"; then
  msg_error "opsi-server-full ${OPSI_VERSION} is not offered by the configured OBS stable channel (index refreshed just now). If you pinned var_opsi_version, the pin may have rotated upstream: bump it to a version the channel currently offers (or leave it empty to track the channel candidate), then reinstall."
  exit 1
fi
msg_ok "Version ${OPSI_VERSION} is available"

msg_info "Setting server identity for FQDN ${OPSI_FQDN} before the package-triggered setup runs"
printf '%s\n' "$OPSI_SHORT" >/etc/hostname
if ! hostname "$OPSI_SHORT" 2>/dev/null; then
  msg_warn "Setting the live hostname to ${OPSI_SHORT} failed inside this container; /etc/hostname and /etc/hosts still carry the FQDN for the setup run, but check the Proxmox host-side hostname (pct set) matches."
fi
OPSI_IP="$(hostname -I 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}')"
if [[ -n "${OPSI_IP}" ]]; then
  if ! grep -Fqw "$OPSI_FQDN" /etc/hosts 2>/dev/null; then
    printf '%s %s %s\n' "$OPSI_IP" "$OPSI_FQDN" "$OPSI_SHORT" >>/etc/hosts
  fi
  msg_ok "Recorded ${OPSI_IP} ${OPSI_FQDN} ${OPSI_SHORT} in /etc/hosts (publish the same name in DNS for clients and PXE; a container-local hosts entry alone is not reachable from the LAN)"
else
  msg_warn "No IPv4 address found on this container right now; /etc/hosts was not extended. The TLS certificate will still be issued for ${OPSI_FQDN}, so make sure that name resolves to this container from the client LAN (DNS A record on a static IP)."
fi
unset OPSI_IP

msg_info "Generating OPSI admin credentials"
OPSI_ADMIN_PASSWORD="$(openssl rand -hex 32)"
if [[ ! "$OPSI_ADMIN_PASSWORD" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Generated admin credential failed its shape check; refusing to continue"
  exit 1
fi
msg_ok "Generated adminuser password (held in memory only until written to ${OPSI_CREDS_FILE}, never printed)"

msg_info "Installing OPSI server (opsi-server-full ${OPSI_VERSION}; this pulls MariaDB, Redis, Grafana and Samba and runs opsiconfd setup from the package postinsts)"
if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "opsi-server-full=${OPSI_VERSION}"; then
  msg_error "apt install of opsi-server-full ${OPSI_VERSION} failed. Check: journalctl -n 100 and /var/log/dpkg.log. The admin password generated above was not written anywhere (no credential copy exists yet); fix the cause and reinstall the container."
  unset OPSI_ADMIN_PASSWORD
  exit 1
fi
if [[ ! -x /usr/bin/opsiconfd ]]; then
  msg_error "apt reported success but /usr/bin/opsiconfd is missing; refusing to claim a working server."
  unset OPSI_ADMIN_PASSWORD
  exit 1
fi
if ! dpkg-query -W -f='${Status}' opsi-server-full 2>/dev/null | grep -q "install ok installed"; then
  msg_error "opsi-server-full is not in installed state after apt; refusing to continue."
  unset OPSI_ADMIN_PASSWORD
  exit 1
fi
msg_ok "Installed OPSI server packages ($(dpkg-query -W -f='${Version}' opsi-server-full 2>/dev/null))"

msg_info "Waiting for MariaDB to accept connections before the explicit setup run"
if ! opsi_wait_for_mysql; then
  msg_warn "MariaDB socket did not appear within 120 seconds; continuing into the explicit opsiconfd setup run, whose captured output (mode 0600) will name the real cause if the database is still down. Check: journalctl -u mariadb -n 50"
fi

msg_info "Running opsiconfd setup explicitly (postinst failures are masked upstream; this run is the gated one)"
(
  umask 077
  : >"$OPSI_SETUP_LOG"
)
chmod 600 "$OPSI_SETUP_LOG"
if ! opsiconfd setup --non-interactive >"$OPSI_SETUP_LOG" 2>&1; then
  msg_error "opsiconfd setup failed after the package install. Its captured output is at ${OPSI_SETUP_LOG} (mode 0600, never printed here; it may contain generated secret material). Fix the cause (usually MariaDB not accepting connections yet, or the FQDN not resolving locally), then rerun manually: opsiconfd setup --non-interactive"
  unset OPSI_ADMIN_PASSWORD
  exit 1
fi
msg_ok "opsiconfd setup completed (captured log kept mode 0600 until the readiness probe passes)"

if [[ ! -s "$OPSI_MYSQL_CONF" ]]; then
  msg_error "MySQL backend config not found at ${OPSI_MYSQL_CONF} after setup; refusing to guess its layout."
  unset OPSI_ADMIN_PASSWORD
  exit 1
fi
OPSI_DB_USER="$(opsi_mysql_conf_value username)"
OPSI_DB_PASSWORD="$(opsi_mysql_conf_value password)"
OPSI_DB_NAME="$(opsi_mysql_conf_value database)"
if [[ -z "${OPSI_DB_USER}" || -z "${OPSI_DB_PASSWORD}" || -z "${OPSI_DB_NAME}" || "${OPSI_DB_PASSWORD}" == "opsi" ]]; then
  msg_error "Upstream setup did not configure the MySQL user (the shipped default password is still present in ${OPSI_MYSQL_CONF} or a value is empty). Configure it with opsiconfd setup --configure-mysql, then rerun opsiconfd setup --non-interactive. Captured setup output: ${OPSI_SETUP_LOG} (mode 0600)."
  unset OPSI_ADMIN_PASSWORD OPSI_DB_PASSWORD OPSI_DB_NAME
  exit 1
fi
msg_ok "Captured the setup-generated database credential for user ${OPSI_DB_USER} (value never printed)"

msg_info "Tightening the database backend config to mode 0640 group opsifileadmins"
if getent group opsifileadmins >/dev/null 2>&1; then
  chgrp opsifileadmins "$OPSI_MYSQL_CONF"
  chmod 0640 "$OPSI_MYSQL_CONF"
  msg_ok "Tightened ${OPSI_MYSQL_CONF} (the opsiconfd run-as user has primary group opsifileadmins; upstream setup re-rights /etc/opsi on every run, so re-check after upgrades)"
else
  msg_warn "opsifileadmins group not present after setup; leaving ${OPSI_MYSQL_CONF} at upstream permissions instead of guessing a safe owner."
fi

msg_info "Creating local OPSI admin account adminuser"
if ! getent group opsiadmin >/dev/null 2>&1 || ! getent group opsifileadmins >/dev/null 2>&1; then
  msg_error "Expected opsiadmin/opsifileadmins groups were not created by opsiconfd setup; refusing to invent a partial admin model. See ${OPSI_SETUP_LOG} (mode 0600)."
  unset OPSI_ADMIN_PASSWORD OPSI_DB_PASSWORD OPSI_DB_NAME
  exit 1
fi
if ! id adminuser >/dev/null 2>&1; then
  $STD useradd --create-home --shell /bin/bash adminuser
fi
printf '%s:%s\n' "adminuser" "$OPSI_ADMIN_PASSWORD" | chpasswd
usermod -aG opsiadmin,opsifileadmins adminuser
if command -v smbpasswd >/dev/null 2>&1; then
  if ! { printf '%s\n%s\n' "$OPSI_ADMIN_PASSWORD" "$OPSI_ADMIN_PASSWORD" | smbpasswd -a -s adminuser >/dev/null 2>&1; }; then
    msg_warn "Setting the Samba password for adminuser failed; PAM/WebGUI login still works, but Samba depot file access for adminuser will not until you run: smbpasswd -a adminuser"
  fi
else
  msg_warn "smbpasswd not found after install; Samba depot file access for adminuser is not set up. Run smbpasswd -a adminuser once samba tools are present."
fi
msg_ok "Created adminuser (groups opsiadmin, opsifileadmins; password via chpasswd stdin, never on a command line)"

msg_info "Writing operator credential copy"
(
  umask 077
  {
    printf 'OPSI Credentials (generated at install time; keep private)\n'
    printf 'Server FQDN: %s (HTTPS 4447; certificate issued for this name)\n' "$OPSI_FQDN"
    printf 'WebGUI login user: adminuser\n'
    printf 'adminuser password: %s\n' "$OPSI_ADMIN_PASSWORD"
    printf 'Database: %s (user %s, host 127.0.0.1:3306; password also lives in %s, mode 0640 group opsifileadmins after install)\n' "$OPSI_DB_NAME" "$OPSI_DB_USER" "$OPSI_MYSQL_CONF"
    printf 'Database password: %s\n' "$OPSI_DB_PASSWORD"
    printf 'opsi-server-full version installed: %s (OBS stable channel, Debian_13)\n' "$OPSI_VERSION"
    printf 'Note: change the adminuser password after first login (passwd adminuser and smbpasswd adminuser; the Samba copy is separate). Upload the free OPSI Basic license file in the WebGUI or the desktop admin client. The random pcpatch depot-user password is managed by opsiconfd in /etc/opsi/passwd and is not copied here.\n'
  } >"$OPSI_CREDS_FILE"
)
chmod 600 "$OPSI_CREDS_FILE"
unset OPSI_ADMIN_PASSWORD OPSI_DB_PASSWORD OPSI_DB_NAME
msg_ok "Wrote operator credential copy to ${OPSI_CREDS_FILE} (mode 0600, values never printed)"

msg_info "Recording installed OPSI versions"
mkdir -p "$OPSI_STATE_DIR"
printf '%s\n' "$OPSI_VERSION" >"$OPSI_STATE_DIR/.version"
{
  for opsi_pkg in opsi-server-full opsiconfd opsipxeconfd opsi-webgui opsi-utils opsi-linux-bootimage; do
    opsi_pkg_version="$(dpkg-query -W -f='${Version}' "$opsi_pkg" 2>/dev/null || true)"
    if [[ -n "${opsi_pkg_version}" ]]; then
      printf '%s %s\n' "$opsi_pkg" "$opsi_pkg_version"
    fi
  done
} >"$OPSI_STATE_DIR/.versions"
printf '%s\n' "$OPSI_OBS_URL" >"$OPSI_STATE_DIR/.repo"
chmod 0644 "$OPSI_STATE_DIR/.version" "$OPSI_STATE_DIR/.versions" "$OPSI_STATE_DIR/.repo"
unset opsi_pkg opsi_pkg_version
msg_ok "Recorded installed versions in ${OPSI_STATE_DIR}/.versions"

msg_info "Creating OPSI Updater"
cat <<'EOF' >/usr/local/bin/opsi-update
#!/usr/bin/env bash
# opsi-update [latest | x.y.z-n]
# Upgrades opsi-server-full from the pinned OBS stable apt channel
# configured by the installer. The apt indexes are refreshed and
# the target version verified BEFORE anything is snapshotted or
# stopped, so a fetch failure leaves the running stack untouched.
# The snapshot (database dump, /etc/opsi copy, installed package
# versions) lands in /var/backups/opsi/<timestamp> before the
# upgrade. After apt runs, opsiconfd is restarted and gated on
# the HTTPS 4447 probe. On failure the updater attempts an apt
# rollback to the recorded previous package versions and
# re-probes; it reports the outcome honestly and always exits
# nonzero when the update itself failed. Database migrations
# run by newer packages may not be reversible by a downgrade:
# if the rollback probe fails, restore the snapshot database
# dump manually. Snapshots are kept (they contain the database
# password and TLS keys); prune old ones by hand.
set -u
EMPTY=""
PIN_VERSION="4.3.5.3-1"
MYSQL_CONF="/etc/opsi/backends/mysql.conf"
STATE_DIR="/opt/opsi"
BACKUP_ROOT="/var/backups/opsi"
LOCK_FILE="/var/lock/opsi-update.lock"

log() { printf '%s\n' "$*"; }
die() { printf 'opsi-update: %s\n' "$*" >&2; exit 1; }

[[ -s "${MYSQL_CONF}" ]] || die "no OPSI MySQL backend config at ${MYSQL_CONF}"
command -v opsiconfd >/dev/null 2>&1 || die "opsiconfd not found; no OPSI installation here"
for tool in apt-get apt-cache dpkg-query systemctl curl sed grep awk; do
  command -v "${tool}" >/dev/null 2>&1 || die "required tool missing: ${tool}"
done

target="${1:-latest}"
case "$target" in
"latest" | [0-9]*)
  # Plausible version shape; the exact channel check below gates.
  ;;
*)
  die "invalid version: ${target} (want latest or a numeric opsi-server-full version, such as ${PIN_VERSION})"
  ;;
esac

current="$(dpkg-query -W -f='${Version}' opsi-server-full 2>/dev/null || true)"
[[ -n "${current}" ]] || die "opsi-server-full is not installed"

mysql_conf_value() {
  sed -n "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "${MYSQL_CONF}" 2>/dev/null | head -n 1
}

record_versions() {
  local file="$1" pkg version
  : >"${file}"
  for pkg in opsi-server-full opsiconfd opsipxeconfd opsi-webgui opsi-utils opsi-linux-bootimage; do
    version="$(dpkg-query -W -f='${Version}' "${pkg}" 2>/dev/null || true)"
    if [[ -n "${version}" ]]; then
      printf '%s %s\n' "${pkg}" "${version}" >>"${file}"
    fi
  done
}

opsi_wait_for_ready() {
  local deadline http_code
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet opsiconfd.service; then
      http_code="$(curl -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1:4447/" 2>/dev/null || true)"
      case "${http_code}" in
      200 | 301 | 302 | 401 | 403 | 404 | 405) return 0 ;;
      *)
        # Listener not answering yet (still starting up).
        ;;
      esac
    fi
    sleep 5
  done
  return 1
}

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another opsi-update is running"

log "Refreshing apt indexes (a failure here leaves the running stack untouched)"
DEBIAN_FRONTEND=noninteractive apt-get update --error-on=any || die "apt-get update failed; nothing was changed"

if [[ "${target}" == "latest" ]]; then
  target="$(apt-cache policy opsi-server-full 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
fi
[[ -n "${target}" && "${target}" != "(none)" ]] || die "no opsi-server-full candidate offered by the OBS stable channel"
apt-cache madison opsi-server-full 2>/dev/null | awk '{print $3}' | grep -qxF "${target}" \
  || die "opsi-server-full ${target} is not offered by the OBS stable channel; refusing to continue"

dump_bin="$EMPTY"
if command -v mariadb-dump >/dev/null 2>&1; then
  dump_bin="mariadb-dump"
elif command -v mysqldump >/dev/null 2>&1; then
  dump_bin="mysqldump"
else
  die "neither mariadb-dump nor mysqldump found; refusing to upgrade without a database snapshot"
fi

db_user="$(mysql_conf_value username)"
db_pass="$(mysql_conf_value password)"
db_name="$(mysql_conf_value database)"
db_name="${db_name:-opsi}"
[[ -n "${db_user}" && -n "${db_pass}" ]] || die "could not read database settings from ${MYSQL_CONF}"
[[ "${db_name}" =~ ^[A-Za-z0-9_]+$ ]] || die "implausible database name in ${MYSQL_CONF}; refusing to dump"

stamp="$(date +%Y%m%d%H%M%S)"
snapshot="${BACKUP_ROOT}/${stamp}"
mkdir -p "${snapshot}" || die "could not create snapshot directory ${snapshot}"
chmod 700 "${snapshot}" "${BACKUP_ROOT}" 2>/dev/null || true

log "Snapshotting database, /etc/opsi and package versions to ${snapshot}"
record_versions "${snapshot}/versions.txt"
cp -a /etc/opsi "${snapshot}/etc-opsi" || die "could not snapshot /etc/opsi"
MYSQL_PWD="${db_pass}" "${dump_bin}" -h 127.0.0.1 -u "${db_user}" "${db_name}" >"${snapshot}/opsi.sql" \
  || die "database snapshot failed (see above); nothing was upgraded"
unset db_pass
[[ -s "${snapshot}/opsi.sql" ]] || die "database snapshot is empty; refusing to continue"
chmod 600 "${snapshot}/opsi.sql" "${snapshot}/versions.txt"
log "Snapshot complete: ${snapshot} (database dump, etc-opsi copy, versions.txt; contains secrets, prune by hand)"

rollback() {
  local specs=() pkg ver
  log "Attempting apt rollback to the recorded previous versions"
  while read -r pkg ver; do
    case "${pkg}" in
    opsi-server-full | opsiconfd | opsipxeconfd | opsi-webgui | opsi-utils)
      specs+=("${pkg}=${ver}")
      ;;
    *)
      ;;
    esac
  done <"${snapshot}/versions.txt"
  if ((${#specs[@]} == 0)); then
    log "WARNING: no previous core package versions were recorded; cannot roll back via apt"
    return 1
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${specs[@]}" || return 1
  systemctl restart opsiconfd.service || true
  if opsi_wait_for_ready; then
    log "Rolled back to the previous package versions and the HTTPS 4447 probe passes again"
    return 0
  fi
  log "WARNING: rollback also failed the probe. The snapshot at ${snapshot} is the restore point; newer database migrations may be irreversible by downgrade alone, so restoring ${snapshot}/opsi.sql into MariaDB may be required before restarting opsiconfd"
  return 1
}

if [[ "${target}" == "${current}" ]]; then
  log "opsi-server-full ${target} is already installed; restarting opsiconfd and re-probing"
  systemctl restart opsiconfd.service || die "restarting opsiconfd failed (no version change was made; check journalctl -u opsiconfd)"
  opsi_wait_for_ready || die "opsiconfd did not pass the HTTPS 4447 probe after restart (no version change was made; check journalctl -u opsiconfd)"
  log "opsi-server-full ${target} refreshed successfully"
  exit 0
fi

log "Upgrading opsi-server-full ${current} -> ${target} from the OBS stable channel"
if ! DEBIAN_FRONTEND=noninteractive apt-get install -y "opsi-server-full=${target}"; then
  log "WARNING: apt upgrade failed"
  rollback || true
  die "apt upgrade to ${target} failed; see the rollback outcome above and the snapshot at ${snapshot}"
fi

log "Restarting opsiconfd and probing HTTPS 4447"
systemctl restart opsiconfd.service || true
if ! opsi_wait_for_ready; then
  log "WARNING: opsiconfd did not pass the HTTPS 4447 probe on ${target}"
  rollback || true
  die "update to ${target} failed the readiness probe; see the rollback outcome above and the snapshot at ${snapshot}"
fi

printf '%s\n' "${target}" >"${STATE_DIR}/.version"
record_versions "${STATE_DIR}/.versions"
log "Updated opsi-server-full to ${target} (snapshot kept at ${snapshot})"
EOF
chmod +x /usr/local/bin/opsi-update
msg_ok "Created OPSI Updater"

msg_info "Enabling and starting OPSI services"
systemctl enable -q opsiconfd.service
systemctl restart opsiconfd.service
msg_ok "Restarted opsiconfd"

msg_info "Waiting for OPSI readiness (opsiconfd active, HTTPS 4447 answering)"
if ! opsi_wait_for_ready; then
  msg_error "OPSI did not become ready within 180 seconds (opsiconfd active plus HTTPS 4447 probe). Check: journalctl -u opsiconfd -n 50 and journalctl -u mariadb -n 50. Captured setup output: ${OPSI_SETUP_LOG} (mode 0600, kept for diagnosis). Operator credentials were already written to ${OPSI_CREDS_FILE} (mode 0600)."
  exit 1
fi
rm -f "$OPSI_SETUP_LOG"
msg_ok "OPSI is serving (opsiconfd active, HTTPS 4447 answering; captured setup log removed)"

msg_info "Note: PXE/TFTP and Samba are installed (opsipxeconfd, opsi-tftpd-hpa, smbd) but this probe does not prove them. Verify with a real client on the LAN: systemctl status opsipxeconfd opsi-tftpd-hpa smbd. In an unprivileged LXC the Samba and TFTP services run under the container user namespace; if either refuses to start, journalctl -u <service> names the capability that is missing."
msg_info "Note: DHCP is intentionally NOT installed or configured here (opsi-server-full does not depend on a DHCP server). Configure option 66 (this container's IP) and option 67 (opsi/loader/opsi-netboot.x64.efi for UEFI, opsi/loader/opsi-netboot.x86.bios for BIOS, opsi/loader/opsi-netboot.arm64.efi for ARM64) on your existing DHCP server; only run a DHCP server inside this container if it is the designated DHCP server for that client VLAN. A worked ISC DHCP example is in the catalog notes for this script."
msg_info "Note: allow 4447/tcp, 4441/tcp, 445/tcp and 69/udp (plus UDP TID data ports 1024-65535 for TFTP transfers) to this container in the Proxmox host firewall, and keep the container on a bridged vmbr with a static IP. Upload the free OPSI Basic license file and install standard products from the WebGUI or the desktop admin client before creating clients."
msg_info "Note: updates run through /usr/bin/update (opsi-update): apt indexes refresh and the target is verified first, then the database, /etc/opsi and package versions are snapshotted to /var/backups/opsi/<timestamp>, opsi-server-full is upgraded from the pinned OBS stable channel, and the HTTPS 4447 probe gates success with an apt rollback attempt on failure. Database migrations may be irreversible by downgrade; the snapshot is the restore point. Back up /var/backups/opsi contents are secret-bearing: protect and prune them by hand."

motd_ssh
customize
cleanup_lxc
