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
# It fetches further keys/packages itself (nginx, sury PHP, MariaDB,
# apt.hestiacp.com) and refuses to continue when its embedded
# HESTIA_INSTALL_VER does not match the release-branch package version
# (src/deb/hestia/control). The SHA-256 below pins the exact script bytes
# reviewed for this wrapper: a changed (or truncated/mitm'd) download is
# refused before anything executes. Bump the pin deliberately, after
# re-reviewing the new installer, when upstream cuts a release.
HESTIA_INSTALLER_SHA256="965b993474b94657f1b979c2c4d6e35ddccf10ff17069e53a8a52ec0ff2a1245"

msg_info "Downloading HestiaCP Installer"
work_dir="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler (which writes the .done completion marker), and a bare
# `trap 'rm -rf ...' EXIT` would replace it, so a successful install
# after a console disconnect could be reported as failed (exit 199).
# Instead every fallible step below cleans up work_dir explicitly.
installer="$work_dir/hst-install-debian.sh"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://raw.githubusercontent.com/hestiacp/hestiacp/release/install/hst-install-debian.sh" -o "$installer"; then
  msg_error "Failed to download HestiaCP installer"
  rm -rf "${work_dir:-}"
  exit 1
fi
if ! printf '%s  %s\n' "$HESTIA_INSTALLER_SHA256" "$installer" | sha256sum -c - >/dev/null; then
  msg_error "HestiaCP installer SHA-256 verification failed"
  rm -rf "${work_dir:-}"
  exit 1
fi
msg_ok "Verified HestiaCP Installer Checksum"

# Unattended install (verified against hst-install-debian.sh):
#  --interactive no   skips the confirmation prompt and the final reboot
#                     ("You must restart the system before continuing!").
#  --force            skips the conflicting-packages removal prompt.
#  --username/--port  documented defaults pinned explicitly.
#  --hostname/--email must be supplied: with --interactive no the installer
#                     loops on `read` for an empty hostname/email, which
#                     spins forever on EOF instead of defaulting.
#  --password         must be supplied for the same reason: an empty vpass
#                     loops on `read` even non-interactively, and the
#                     gen_pass fallback below it is unreachable that way.
#                     We generate it here and keep it only in a mode-600
#                     file under /root. It is passed via a variable
#                     expansion, never typed into this script, so no
#                     credential is committed or logged.
HESTIA_ADMIN_PASSWORD="$(openssl rand -base64 24)"
if [[ -z "$HESTIA_ADMIN_PASSWORD" ]]; then
  msg_error "Failed to generate HestiaCP admin password"
  exit 1
fi

HESTIA_HOSTNAME="hestia.example.com"
HESTIA_EMAIL="admin@hestia.example.com"

msg_info "Installing HestiaCP (this takes a while)"
if ! printf '%s\n' "$HESTIA_ADMIN_PASSWORD" | bash "$installer" \
  --interactive no \
  --force \
  --username admin \
  --email "$HESTIA_EMAIL" \
  --hostname "$HESTIA_HOSTNAME" \
  --port 8083; then
  msg_error "HestiaCP installation failed"
  rm -rf "${work_dir:-}"
  exit 1
fi
rm -rf "${work_dir:-}"
msg_ok "Installed HestiaCP"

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
