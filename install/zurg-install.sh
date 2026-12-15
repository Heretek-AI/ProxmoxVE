#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zurg.debridmediamanager.com/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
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
# No EXIT trap here: catch_errors already installed the core on_exit
# handler (which writes the .done marker a detached install waits for);
# a bare trap would replace it. Every failure branch below removes
# ZURG_TMP explicitly, so the core handler runs untouched on every path.
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${ZURG_REPO}/${ZURG_ASSET}" -o "${ZURG_TMP}/${ZURG_ASSET}"; then
  msg_error "Download of ${ZURG_ASSET} failed; refusing to install"
  rm -rf "${ZURG_TMP}"
  exit 1
fi
printf '%s  %s\n' "$ZURG_DIGEST" "${ZURG_TMP}/${ZURG_ASSET}" >"${ZURG_TMP}/expected.sha256"
sha256sum -c "${ZURG_TMP}/expected.sha256" >/dev/null || {
  msg_error "SHA256 verification failed for ${ZURG_ASSET}; refusing to install"
  rm -rf "${ZURG_TMP}"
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
if ! unzip -qo "${ZURG_TMP}/${ZURG_ASSET}" -d "${ZURG_TMP}/extracted"; then
  msg_error "Failed to extract ${ZURG_ASSET}; refusing to install"
  rm -rf "${ZURG_TMP}"
  exit 1
fi
[[ -f "${ZURG_TMP}/extracted/zurg" ]] || {
  msg_error "Unexpected Zurg archive layout: no zurg binary at archive root"
  rm -rf "${ZURG_TMP}"
  exit 1
}
install -m 0755 "${ZURG_TMP}/extracted/zurg" /opt/zurg/zurg
rm -rf "${ZURG_TMP}"
chown -R zurg:zurg /opt/zurg /mnt/zurg
# Record the deployed release; check_for_gh_release compares against
# $HOME/.zurg on update, so without this marker every update check would
# report the same release as available and re-download it.
printf '%s\n' "${ZURG_VERSION#v}" >"$HOME/.zurg"
msg_ok "Installed Zurg"

msg_info "Writing Configuration Template"
CONFIG_FILE="/opt/zurg/config.yml"
if [[ ! -f "$CONFIG_FILE" ]]; then
  # Template only: the Real-Debrid token placeholder below must be replaced
  # by the operator. The file is group-readable only (0640, owner zurg) and
  # must never be committed with a real token. The bind defaults to
  # loopback and fresh credentials are generated below so that, once a real
  # token is stored, no unauthenticated client can reach the dashboard,
  # WebDAV, or API (which accept token writes via POST /config).
  ZURG_USERNAME="zurg-$(LC_ALL=C od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  ZURG_PASSWORD="$(LC_ALL=C od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  cat <<EOF >"$CONFIG_FILE"
# Zurg configuration. Docs: https://notes.debridmediamanager.com/zurg/
# This file contains your Real-Debrid API token - keep it 0640 and never
# commit it anywhere. Edit token, then run:
#   systemctl restart zurg
# Change username/password below to your own before exposing port 9999
# beyond loopback: they gate the dashboard (/config/), WebDAV (/dav/),
# and the API together. With both empty, zurg disables HTTP basic auth
# for every route, so anyone who can reach the listener could rewrite
# the token through the dashboard.

zurg: v1
token: CHANGE_ME_REAL_DEBRID_TOKEN
host: "127.0.0.1"
port: 9999
username: "${ZURG_USERNAME}"
password: "${ZURG_PASSWORD}"
check_for_changes_every_secs: 10
enable_repair: true

# Where rclone mounts the library (only used when zurg supervises rclone
# itself, see rclone_enabled below). Must match what your media server sees.
mount_path: "/mnt/zurg"

# Default false: mount zurg's WebDAV endpoint with your own rclone
# instead, e.g. the example in /opt/zurg/rclone.conf.example (point its
# url at this container's IP and use the username/password above). Set to
# true only if you want zurg to spawn and manage rclone itself; it
# downloads rclone and ffprobe into /opt/zurg/bin on first run.
# rclone_enabled: true

# Optional hook run after library updates (needs a plex_update.sh script):
# on_library_update: sh plex_update.sh "\$@"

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
  msg_ok "Wrote configuration template to ${CONFIG_FILE} (0640, loopback bind with generated credentials) - set your Real-Debrid token there"
else
  msg_ok "Keeping existing ${CONFIG_FILE}"
fi

# Example rclone remote for mounting this LXC's WebDAV endpoint from
# the same host (loopback). For a remote Plex/Jellyfin host, point url at
# this container's IP, change the config.yml bind from 127.0.0.1, and
# restart zurg. rclone's `pass` is NOT the plaintext password: the WebDAV
# backend treats it as an obscured value (obscure.Reveal), so the
# generated hex password pasted verbatim would decode to a different
# password and authentication would fail. Replace the pass placeholder
# below with the output of `rclone obscure "<password from config.yml>"`
# (or configure the remote interactively via `rclone config`); keep the
# original plaintext password in config.yml itself.
cat <<'EOF' >/opt/zurg/rclone.conf.example
[zurg]
type = webdav
url = http://127.0.0.1:9999/dav/
vendor = other
user = <username from config.yml>
pass = <output of: rclone obscure "<password from config.yml>">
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
