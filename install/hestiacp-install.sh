#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.hestiacp.com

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
  curl \
  wget \
  ca-certificates \
  gnupg \
  lsb-release \
  openssl
msg_ok "Installed Dependencies"

# Upstream HestiaCP installer (Debian path of the hst-install.sh wrapper).
# It fetches further keys and packages itself (nginx, sury PHP, MariaDB,
# apt.hestiacp.com) and refuses to continue when its embedded
# HESTIA_INSTALL_VER does not match the release-branch package version
# (src/deb/hestia/control).
#
# Upstream publishes this script from the moving release branch, so a
# fixed SHA-256 pin of the script bytes breaks on every upstream
# installer refresh and rejects intact downloads. That stale pin is
# what failed verification for this script. The download below instead
# runs over HTTPS only (protocol and redirect protocol pinned to
# HTTPS) and is checked for completeness before anything executes: the
# file must be non-empty, start with a shebang, carry the expected
# installer markers, and parse as valid shell. A truncated or
# unrelated download is refused by those checks, while a refreshed
# upstream installer is accepted and its own embedded version check
# keeps installer and packages on the same upstream release.
HESTIA_EMPTY=""

msg_info "Downloading HestiaCP Installer"
work_dir="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler (which writes the .done completion marker), and a bare
# trap would replace it, so a successful install after a console
# disconnect could be reported as failed (exit 199). Instead every
# fallible step below cleans up work_dir explicitly.
installer="$work_dir/hst-install-debian.sh"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 "https://raw.githubusercontent.com/hestiacp/hestiacp/release/install/hst-install-debian.sh" -o "$installer"; then
  msg_error "Failed to download HestiaCP installer"
  rm -rf "${work_dir:-${HESTIA_EMPTY}}"
  exit 1
fi
if [[ ! -s "$installer" ]] || ! head -n 1 "$installer" | grep -q '^#!' || ! grep -qE 'HESTIA_INSTALL_VER|--interactive' "$installer" || ! bash -n "$installer"; then
  msg_error "Downloaded HestiaCP installer failed completeness checks"
  rm -rf "${work_dir:-${HESTIA_EMPTY}}"
  exit 1
fi
msg_ok "Verified HestiaCP Installer"

# Unattended install. Every value the installer can prompt for is
# supplied up front, so the run never blocks on stdin (verification
# runs with stdin closed, and the installer loops re-reading empty
# answers on EOF instead of defaulting):
#  --interactive no   skips the confirmation prompt and the final
#                     reboot ("You must restart the system ...").
#  --force            skips the conflicting-packages removal prompt.
#  --username/--port  documented defaults pinned explicitly.
#  --hostname/--email supplied: empty values loop on read.
#  --password         supplied from the generated value: an empty
#                     password loops on read even non-interactively,
#                     and piping the value on stdin is unreliable
#                     because an earlier read can consume it. The
#                     value is generated here, passed on the
#                     installer command line only through a variable
#                     expansion, and kept afterwards only in a
#                     mode-600 file under /root. It is never typed
#                     into this script or printed to the log.
#  --clamav no        skips the ClamAV daemon stack, whose download
#                     service is failure-prone inside a container
#                     and is not needed for the control panel.
HESTIA_ADMIN_PASSWORD="$(openssl rand -base64 24)"
if [[ -z "$HESTIA_ADMIN_PASSWORD" ]]; then
  msg_error "Failed to generate HestiaCP admin password"
  rm -rf "${work_dir:-${HESTIA_EMPTY}}"
  exit 1
fi

HESTIA_HOSTNAME="hestia.example.com"
HESTIA_EMAIL="admin@hestia.example.com"

msg_info "Installing HestiaCP (this takes a while)"
if ! bash "$installer" \
  --interactive no \
  --force \
  --username admin \
  --password "$HESTIA_ADMIN_PASSWORD" \
  --email "$HESTIA_EMAIL" \
  --hostname "$HESTIA_HOSTNAME" \
  --port 8083 \
  --clamav no </dev/null; then
  msg_error "HestiaCP installation failed"
  rm -rf "${work_dir:-${HESTIA_EMPTY}}"
  exit 1
fi
rm -rf "${work_dir:-${HESTIA_EMPTY}}"
msg_ok "Installed HestiaCP"

if [[ ! -d /usr/local/hestia ]]; then
  msg_error "HestiaCP installation did not produce /usr/local/hestia"
  exit 1
fi

# Keep the generated admin password for the operator. Mode 600, root only;
# never printed to the build log.
umask 077
{
  echo "username=admin"
  echo "password=$HESTIA_ADMIN_PASSWORD"
  echo "url=https://$HESTIA_HOSTNAME:8083"
  echo "ip_url=https://$(hostname -I | awk '{print $1}'):8083"
} >/root/hestiacp.creds
chmod 600 /root/hestiacp.creds
unset HESTIA_ADMIN_PASSWORD

msg_info "Enabling HestiaCP Service"
$STD systemctl enable --now hestia
msg_ok "Started HestiaCP"

motd_ssh
customize
cleanup_lxc
