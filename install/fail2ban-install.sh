#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/fail2ban/fail2ban

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Fail2Ban is installed from the Debian archive and pinned by the distro
# (1.1.0-8 on Debian 13 at the time of writing; Depends: python3,
# python3-systemd). No upstream tarball or script is downloaded. nftables
# is installed explicitly because the seeded jail.local bans with the
# nftables actions, and openssh-server because the seeded sshd jail
# protects the SSH service running in this container.
msg_info "Installing Fail2Ban"
$STD apt-get install -y \
  fail2ban \
  nftables \
  openssh-server
msg_ok "Installed Fail2Ban"

msg_info "Seeding Fail2Ban Configuration"
# jail.local holds every local override; the Debian package ships only
# jail.conf (and apt never overwrites jail.local), and this installer
# writes it once so operator edits survive updates. The defaults below
# are upstream's jail.conf defaults (bantime/maxretry/findtime 10m/5/10m)
# with only the loopback ignoreip made explicit, the nftables banactions
# Debian's paths-debian.conf selects, and the sshd jail enabled against
# the systemd journal (Debian's sshd_backend; openssh-server logs there
# instead of /var/log/auth.log). Enable further jails here; a jail that
# reads a log file instead of the journal must override backend (e.g.
# backend = polling) and set its logpath.
if [[ ! -f /etc/fail2ban/jail.local ]]; then
  cat <<'EOF' >/etc/fail2ban/jail.local
# Fail2Ban local configuration — overrides /etc/fail2ban/jail.conf.
#
# This file was seeded by the Heretek fail2ban installer. Package updates
# never overwrite it. Add trusted LAN/VPN ranges to ignoreip below before
# enabling stricter jails, so you cannot lock yourself out.

[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
bantime = 10m
findtime = 10m
maxretry = 5
banaction = nftables-multiport
banaction_allports = nftables[type=allports]

[sshd]
enabled = true
port = ssh
backend = systemd
EOF
  chmod 644 /etc/fail2ban/jail.local
fi
msg_ok "Seeded Fail2Ban Configuration"

msg_info "Validating Fail2Ban Configuration"
$STD fail2ban-client -t
msg_ok "Fail2Ban Configuration Valid"

msg_info "Enabling Fail2Ban Service"
$STD systemctl enable fail2ban
# Restart (not just start) so the seeded jail.local is loaded even when
# the package's postinst already auto-started the service during apt.
$STD systemctl restart fail2ban
if ! systemctl is-active --quiet fail2ban; then
  msg_error "Fail2Ban failed to start; check: journalctl -u fail2ban"
  exit 1
fi
# The restart completes as soon as the Type=simple starter forks;
# the server then creates its control socket and starts the sshd
# jail asynchronously, so a single immediate status check races
# startup and can report a healthy jail as failed. Poll until the
# jail answers or the deadline passes.
unset jail_ready
ready_deadline=$((SECONDS + 30))
while ((SECONDS < ready_deadline)); do
  if fail2ban-client status sshd >/dev/null 2>&1; then
    jail_ready="yes"
    break
  fi
  sleep 1
done
if [[ -z "${jail_ready:-}" ]]; then
  msg_error "sshd jail failed to start; check: journalctl -u fail2ban"
  exit 1
fi
msg_ok "Started Fail2Ban Service"

motd_ssh
customize
cleanup_lxc
