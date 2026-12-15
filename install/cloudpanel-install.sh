#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cloudpanel-io/cloudpanel-ce

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream installer. CloudPanel CE is officially installed by
# downloading https://installer.cloudpanel.io/ce/v2/install.sh and
# running it with a chosen DB_ENGINE (upstream docs, "Other"
# installation page). That page publishes the script's SHA-256
# (8146dbe0…e6c476, re-verified 2026-12-15 against the live download
# and against the docs page itself): the copy below is downloaded to a
# file, verified against the pinned checksum with `sha256sum -c`, and
# only then executed - never a floating `curl … | bash`. The installer
# is fully unattended: it contains no interactive prompts (verified:
# no `read` prompts), reads the database engine from DB_ENGINE
# (default MYSQL_8.4, the Debian 13 supported choice used here), and
# creates the first admin user through the web UI on first access -
# no credential is seeded by this installer, so no default password
# ever exists.
#
# Upstream requirements (docs/v2/requirements): Debian 11/12/13 or
# Ubuntu 22.04/24.04/26.04, >= 1 core, >= 2 GB RAM, >= 10 GB disk; the
# installer itself additionally refuses to run with under 6 GB free on
# the root partition and installs the full nginx + PHP-FPM (7.1-8.5) +
# MySQL/MariaDB + Varnish + ProFTPD stack from CloudPanel's signed apt
# repository. This LXC therefore defaults to Debian 13 with 2 CPU /
# 4096 MB RAM / 20 GB disk (see ct/cloudpanel.sh), and the installer
# is marked SWAP=false because an LXC guest cannot manage the host
# swapfile the script would otherwise configure. The panel listens on
# the management port 8443 (https, self-signed certificate).
CLOUDPANEL_INSTALLER_URL="https://installer.cloudpanel.io/ce/v2/install.sh"
CLOUDPANEL_INSTALLER_SHA256="8146dbe0a488e7088b04071b0c34d59aa0ab1fe9dcec382d395fd155c9e6c476"
CLOUDPANEL_DB_ENGINE="MYSQL_8.4"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  wget \
  sudo \
  gnupg \
  lsof
msg_ok "Installed Dependencies"

msg_info "Downloading CloudPanel CE Installer"
installer_tmpdir="$(mktemp -d)"
installer_script="${installer_tmpdir}/install.sh"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --remove-on-error -o "$installer_script" "$CLOUDPANEL_INSTALLER_URL"; then
  rm -rf "$installer_tmpdir"
  msg_error "Failed to download the CloudPanel CE installer from ${CLOUDPANEL_INSTALLER_URL}; refusing to continue."
  exit 1
fi

# Verify the downloaded copy against the pinned checksum before any
# execution; a mismatch is a hard stop, exactly as upstream's own
# documented `sha256sum -c && bash install.sh` sequence behaves.
if ! (cd "$installer_tmpdir" && printf '%s  install.sh\n' "$CLOUDPANEL_INSTALLER_SHA256" | sha256sum -c -); then
  rm -rf "$installer_tmpdir"
  msg_error "CloudPanel CE installer checksum mismatch (expected sha256 ${CLOUDPANEL_INSTALLER_SHA256}); refusing to run an unverified copy."
  exit 1
fi
msg_ok "Verified CloudPanel CE Installer Checksum"

# The upstream installer resolves the machine's public IP via a
# CloudFront endpoint (setIp) purely to print the final access URL;
# in a NAT-ed LXC that value is meaningless and the fetch can fail
# the whole run (the script runs under `bash -x` without -e, but a
# failed curl leaves IP empty for the success message only). The
# container's own address is what the operator uses, and it is
# reported by the ct script from the gateway IP helper - this does
# not affect the panel, which binds 8443 on all interfaces.
msg_info "Installing CloudPanel CE"
if ! DB_ENGINE="$CLOUDPANEL_DB_ENGINE" SWAP=false bash "$installer_script"; then
  rm -rf "$installer_tmpdir"
  msg_error "CloudPanel CE installation failed; see the installer output above (upstream log: the script prints each step with bash -x tracing)."
  exit 1
fi
rm -rf "$installer_tmpdir"
msg_ok "Installed CloudPanel CE"

# The package postinst enables and restarts clp-agent (the panel
# itself, serving https://<ip>:8443 with a self-signed certificate),
# clp-nginx and clp-php-fpm. `systemctl is-active` alone proves the
# units started; also require the management listener to answer on
# 8443 before claiming success, mirroring the installer's own final
# `lsof -i:8443` check. `-k` accepts the self-signed certificate
# upstream ships by design.
if [[ ! -d /home/clp/htdocs/app ]]; then
  msg_error "CloudPanel CE installation did not produce /home/clp/htdocs/app"
  exit 1
fi

msg_info "Waiting for CloudPanel CE to start"
panel_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if systemctl is-active --quiet clp-agent &&
    curl -kfsS --max-time 3 https://127.0.0.1:8443/ >/dev/null 2>&1; then
    panel_ready=1
    break
  fi
  sleep 3
done
if [[ "$panel_ready" != "1" ]]; then
  msg_error "CloudPanel CE did not become ready on port 8443 (check: systemctl status clp-agent clp-nginx clp-php-fpm and journalctl -u clp-agent -n 50)"
  exit 1
fi

# Record the installed package version for the update path in
# ct/cloudpanel.sh, which compares it against the candidate version
# from the CloudPanel apt repository. Written only after the verified
# start above.
panel_version="$(dpkg-query -W -f '${Version}' cloudpanel 2>/dev/null || true)"
if [[ -n "$panel_version" ]]; then
  printf '%s\n' "$panel_version" >/opt/cloudpanel.version
  chmod 0644 /opt/cloudpanel.version
fi
msg_ok "CloudPanel CE is ready"

motd_ssh
customize
cleanup_lxc
