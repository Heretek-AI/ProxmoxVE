#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zurg.debridmediamanager.com/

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
  ca-certificates \
  jq \
  unzip
msg_ok "Installed Dependencies"

# Resolve the upstream release (latest by default; override with ZURG_VERSION).
# The asset SHA256 is taken from the release's own digest metadata and
# verified before anything is installed; a missing or mismatched digest
# refuses the install.
ZURG_VERSION="${ZURG_VERSION:-}"
ZURG_RELEASE_JSON=""
if [[ -z "$ZURG_VERSION" ]]; then
  ZURG_API="https://api.github.com/repos/debridmediamanager/zurg-public/releases/latest"
else
  ZURG_API="https://api.github.com/repos/debridmediamanager/zurg-public/releases/tags/${ZURG_VERSION}"
fi
ZURG_RELEASE_JSON="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$ZURG_API")" || {
  msg_error "Failed to query the Zurg release from the GitHub API"
  exit 1
}
if [[ -z "$ZURG_VERSION" ]]; then
  ZURG_VERSION="$(printf '%s' "$ZURG_RELEASE_JSON" | jq -r '.tag_name // empty')"
fi
[[ "$ZURG_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Zurg version (got: '${ZURG_VERSION}')"
  exit 1
}

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) ZURG_ARCHTAG="linux-amd64" ;;
arm64 | aarch64) ZURG_ARCHTAG="linux-arm64" ;;
*)
  msg_error "Unsupported architecture for Zurg: $(uname -m)"
  exit 1
  ;;
esac

ZURG_ASSET="zurg-${ZURG_VERSION}-${ZURG_ARCHTAG}.zip"
ZURG_REPO="https://github.com/debridmediamanager/zurg-public/releases/download/${ZURG_VERSION}"
ZURG_DIGEST="$(printf '%s' "$ZURG_RELEASE_JSON" | jq -r --arg name "$ZURG_ASSET" \
  '.assets[] | select(.name == $name) | (.digest // empty | sub("^sha256:"; ""))')"
[[ "$ZURG_DIGEST" =~ ^[0-9a-f]{64}$ ]] || {
  msg_error "No SHA256 digest published for ${ZURG_ASSET}; refusing to install unverified"
  exit 1
}

msg_info "Downloading and Verifying Zurg ${ZURG_VERSION}"
ZURG_TMP="$(mktemp -d)"
trap 'rm -rf "${ZURG_TMP}"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${ZURG_REPO}/${ZURG_ASSET}" -o "${ZURG_TMP}/${ZURG_ASSET}"
printf '%s  %s\n' "$ZURG_DIGEST" "${ZURG_TMP}/${ZURG_ASSET}" >"${ZURG_TMP}/expected.sha256"
sha256sum -c "${ZURG_TMP}/expected.sha256" >/dev/null || {
  msg_error "SHA256 verification failed for ${ZURG_ASSET}; refusing to install"
  exit 1
}
msg_ok "Verified Zurg package checksum"

msg_info "Creating Zurg User"
if ! id zurg >/dev/null 2>&1; then
  $STD useradd --system --home /opt/zurg --shell /usr/sbin/nologin zurg
fi
mkdir -p /opt/zurg/data /mnt/zurg
msg_ok "Created Zurg User"

msg_info "Installing Zurg"
unzip -qo "${ZURG_TMP}/${ZURG_ASSET}" -d "${ZURG_TMP}/extracted"
[[ -f "${ZURG_TMP}/extracted/zurg" ]] || {
  msg_error "Unexpected Zurg archive layout: no zurg binary at archive root"
  exit 1
}
install -m 0755 "${ZURG_TMP}/extracted/zurg" /opt/zurg/zurg
chown -R zurg:zurg /opt/zurg /mnt/zurg
msg_ok "Installed Zurg"

msg_info "Writing Configuration Template"
CONFIG_FILE="/opt/zurg/config.yml"
if [[ ! -f "$CONFIG_FILE" ]]; then
  # Template only: the Real-Debrid token placeholder below must be replaced
  # by the operator. The file is group-readable only (0640, owner zurg) and
  # must never be committed with a real token.
  cat <<'EOF' >"$CONFIG_FILE"
# Zurg configuration. Docs: https://notes.debridmediamanager.com/zurg/
# This file contains your Real-Debrid API token - keep it 0640 and never
# commit it anywhere. Edit token (and optionally username/password), then run:
#   systemctl restart zurg

zurg: v1
token: CHANGE_ME_REAL_DEBRID_TOKEN
host: "[::]"
port: 9999
# username:
# password:
check_for_changes_every_secs: 10
enable_repair: true

# Where rclone mounts the library (only used when zurg supervises rclone
# itself, see rclone_enabled below). Must match what your media server sees.
mount_path: "/mnt/zurg"

# Default false: mount zurg's WebDAV endpoint (http://<ip>:9999/dav/) with
# your own rclone instead, e.g. the example in /opt/zurg/rclone.conf.example.
# Set to true only if you want zurg to spawn and manage rclone itself; it
# downloads rclone and ffprobe into /opt/zurg/bin on first run.
# rclone_enabled: true

# Optional hook run after library updates (needs a plex_update.sh script):
# on_library_update: sh plex_update.sh "$@"

directories:
  anime:
    group_order: 10
    group: media
    filters:
      - regex: /\b[a-fA-F0-9]{8}\b/
      - any_file_inside_regex: /\b[a-fA-F0-9]{8}\b/

  shows:
    group_order: 20
    group: media
    filters:
      - has_episodes: true

  movies:
    group_order: 30
    group: media
    only_show_the_biggest_file: true
    filters:
      - regex: /.*/
EOF
  chown zurg:zurg "$CONFIG_FILE"
  chmod 640 "$CONFIG_FILE"
  msg_ok "Wrote configuration template to ${CONFIG_FILE} (0640) - set your Real-Debrid token there"
else
  msg_ok "Keeping existing ${CONFIG_FILE}"
fi

# Example rclone remote for mounting this LXC's WebDAV endpoint elsewhere
# (or from a Plex/Jellyfin host). No credentials: zurg serves /dav openly
# unless username/password are set in config.yml.
cat <<'EOF' >/opt/zurg/rclone.conf.example
[zurg]
type = webdav
url = http://127.0.0.1:9999/dav/
vendor = other
pacer_min_sleep = 0
EOF
chmod 644 /opt/zurg/rclone.conf.example

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/zurg.service
[Unit]
Description=Zurg (Real-Debrid WebDAV)
Documentation=https://notes.debridmediamanager.com/zurg/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=zurg
Group=zurg
WorkingDirectory=/opt/zurg
ExecStart=/opt/zurg/zurg -c /opt/zurg/config.yml
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q zurg
if ! systemctl start zurg 2>/dev/null; then
  msg_warn "Zurg did not start yet - set your Real-Debrid token in ${CONFIG_FILE} and run: systemctl restart zurg"
fi
msg_ok "Enabled Zurg Service"

motd_ssh
customize
cleanup_lxc
