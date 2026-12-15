#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/abraunegg/onedrive

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no .deb assets on its GitHub releases (verified
# against abraunegg/onedrive v2.5.12: the release has no assets), so
# there is no pinned download to checksum. The supported route for
# Debian is the maintainer's openSUSE Build Service (OBS) apt
# repository documented at
# https://github.com/abraunegg/onedrive/blob/master/docs/ubuntu-package-install.md
# Packages are authenticated by the OBS Release key, pinned here via
# signed-by=/usr/share/keyrings/obs-onedrive.gpg (never apt-key).
# Upstream explicitly warns against the Debian/Ubuntu archive package
# (outdated, unsupported, known defects), so no fallback to it.
ONEDRIVE_OBS_BASE="https://download.opensuse.org/repositories/home:/npreining:/debian-ubuntu-onedrive/Debian_13"
ONEDRIVE_KEYRING="/usr/share/keyrings/obs-onedrive.gpg"
ONEDRIVE_SOURCES="/etc/apt/sources.list.d/onedrive.list"

msg_info "Installing Dependencies"
$STD apt-get install -y ca-certificates curl gnupg
msg_ok "Installed Dependencies"

msg_info "Adding the OBS OneDrive apt repository"
ONEDRIVE_TMP="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up ONEDRIVE_TMP explicitly.
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${ONEDRIVE_TMP}/Release.key" "${ONEDRIVE_OBS_BASE}/Release.key"; then
  msg_error "Download of the OBS Release key failed; refusing to install"
  rm -rf "$ONEDRIVE_TMP"
  exit 1
fi
if [[ ! -s "${ONEDRIVE_TMP}/Release.key" ]]; then
  msg_error "Downloaded OBS Release key is empty; refusing to install"
  rm -rf "$ONEDRIVE_TMP"
  exit 1
fi
if ! $STD gpg --batch --yes --dearmor -o "$ONEDRIVE_KEYRING" "${ONEDRIVE_TMP}/Release.key"; then
  msg_error "Failed to dearmor the OBS Release key; refusing to install"
  rm -rf "$ONEDRIVE_TMP"
  exit 1
fi
chmod 644 "$ONEDRIVE_KEYRING"
rm -rf "$ONEDRIVE_TMP"
printf 'deb [arch=%s signed-by=%s] %s/ ./\n' "$(dpkg --print-architecture)" "$ONEDRIVE_KEYRING" "$ONEDRIVE_OBS_BASE" >"$ONEDRIVE_SOURCES"
chmod 644 "$ONEDRIVE_SOURCES"
msg_ok "Added the OBS OneDrive apt repository"

msg_info "Installing OneDrive Client"
# --error-on=any makes a failed OBS index fetch fatal here: without it
# apt-get update can exit 0 with a warning, and the install below would
# then silently select Debian's archive onedrive package (the outdated,
# unsupported one upstream warns against) instead of the OBS one.
$STD apt-get update --error-on=any
$STD apt-get install -y --no-install-recommends --no-install-suggests onedrive
if [[ ! -x /usr/bin/onedrive ]]; then
  msg_error "/usr/bin/onedrive was not installed by the package; refusing to continue."
  exit 1
fi
# The OBS package ships the system template unit onedrive@.service
# (ExecStart=/usr/bin/onedrive --monitor --confdir=/home/%i/.config/onedrive,
# User=%i, Group=users) and /usr/lib/systemd/user/onedrive.service.
# The system template instance for the dedicated user created below
# is used from the shell, so it runs headless without a login session.
if [[ ! -f /usr/lib/systemd/system/onedrive@.service ]]; then
  msg_error "Upstream onedrive@.service template was not installed; refusing to continue."
  exit 1
fi
msg_ok "Installed OneDrive Client ($(onedrive --version 2>/dev/null | head -n 1))"

msg_info "Creating OneDrive User and Directories"
# A dedicated account with an interactive shell and a real home: the
# first run needs a human to authorise the client against a Microsoft
# account, and the resulting tokens/config/sync data must live under
# this user's home (~/.config/onedrive, ~/OneDrive), never root's.
# The account password stays locked (useradd default); reach it via
# `pct exec <CTID> -- su - onedrive` or SSH as root then `su - onedrive`.
# Supplementary group `users` is required because upstream's
# onedrive@.service template sets Group=users.
if ! id onedrive >/dev/null 2>&1; then
  $STD useradd --create-home --shell /bin/bash --groups users onedrive
fi
# Refuse symlinked path components before any privileged directory or
# config operation: the final-config check below covers only the
# config file itself, but a planted symlink at .config/onedrive (or
# OneDrive) would make mkdir/chown/the config heredoc act on the link
# target as root -- e.g. creating a config in a root-owned directory
# and chowning it to onedrive. Components that do not exist yet pass
# (mkdir below creates them as real directories).
reject_symlinked_components() {
  local _component
  for _component in "$@"; do
    if [[ -L "${_component}" ]]; then
      msg_error "${_component} is a symbolic link; refusing to follow it. Remove it and rerun the installer."
      exit 1
    fi
  done
}
reject_symlinked_components /home/onedrive /home/onedrive/.config /home/onedrive/.config/onedrive /home/onedrive/OneDrive
mkdir -p /home/onedrive/.config/onedrive /home/onedrive/OneDrive
chown -R onedrive:onedrive /home/onedrive/.config /home/onedrive/OneDrive
chmod 750 /home/onedrive/.config/onedrive /home/onedrive/OneDrive
msg_ok "Created OneDrive User and Directories"

# Write the default configuration only when none exists yet, so a
# reinstall never clobbers operator edits or authorisation state.
# sync_dir is pinned explicitly (this is the client's default target
# made visible); GUI notifications are disabled because a headless
# LXC has no desktop session to notify.
ONEDRIVE_CONFIG="/home/onedrive/.config/onedrive/config"
# The onedrive user owns this directory, so it must never be trusted
# blindly on a rerun: a symlink at the config path (even a dangling
# one, which [[ ! -f ]] reports as absent) would make the heredoc below
# create the link target as root, and chown/chmod would then hand that
# path to onedrive. Refuse any symlink (or other non-regular file) and
# let the write/chown/chmod act only on a regular file.
if [[ -L "$ONEDRIVE_CONFIG" ]]; then
  msg_error "${ONEDRIVE_CONFIG} is a symbolic link; refusing to write through it. Remove it and rerun the installer."
  exit 1
fi
if [[ -e "$ONEDRIVE_CONFIG" && ! -f "$ONEDRIVE_CONFIG" ]]; then
  msg_error "${ONEDRIVE_CONFIG} exists but is not a regular file; refusing to continue."
  exit 1
fi
if [[ ! -f "$ONEDRIVE_CONFIG" ]]; then
  # Re-check the ancestors immediately before the privileged write:
  # they are service-owned by now, so re-verify no component was
  # swapped for a symlink since the directory setup above.
  reject_symlinked_components /home/onedrive/.config /home/onedrive/.config/onedrive
  msg_info "Writing default OneDrive configuration"
  cat <<'EOF' >/home/onedrive/.config/onedrive/config
# OneDrive Client for Linux configuration.
# Full option list: the config file shipped in /usr/share/doc/onedrive/config.gz
# and https://github.com/abraunegg/onedrive/blob/master/docs/application-config-options.md
# Apply changes with: pct exec <CTID> -- systemctl restart onedrive@onedrive

sync_dir = "/home/onedrive/OneDrive"
disable_notifications = "true"
EOF
  chown --no-dereference onedrive:onedrive "$ONEDRIVE_CONFIG"
  chmod 640 "$ONEDRIVE_CONFIG"
  msg_ok "Wrote default OneDrive configuration"
fi

# Deliberately NOT enabling or starting onedrive@onedrive here: the
# client has not been authorised against any Microsoft account yet,
# and monitor mode before authorisation would just fail-loop. The
# operator authorises interactively (see the ct completion message),
# leaves the onedrive shell, then enables it from the Proxmox host:
# pct exec <CTID> -- systemctl enable --now onedrive@onedrive
msg_info "OneDrive installed but not authorised or started (manual step required)"
msg_ok "Installed OneDrive Client"

motd_ssh
customize
cleanup_lxc
