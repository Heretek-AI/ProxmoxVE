#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Sathvik-Rao/ClipCascade

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. Upstream publishes no checksum or signature
# assets for this release (verified against the v3.5.1 release asset list:
# the server JAR, client bundles, APK and docker-compose.yml only), so the
# download is TLS-only from GitHub. Re-verify before bumping: compare the
# download against the SHA-256 documented on the PR for this pin
# (9281b487ff0af218e59674a1d81def9794232000e16de12c3b050fc8abecf8a5 for
# ClipCascade-Server-JRE_21.jar v3.5.1).
CLIPCASCADE_VERSION="v3.5.1"
CLIPCASCADE_RELEASE="https://github.com/Sathvik-Rao/ClipCascade/releases/download/${CLIPCASCADE_VERSION}"
CLIPCASCADE_JAR="ClipCascade-Server-JRE_21.jar"
CLIPCASCADE_JAR_SHA256="9281b487ff0af218e59674a1d81def9794232000e16de12c3b050fc8abecf8a5"

msg_info "Creating User"
id -u clipcascade >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin clipcascade
msg_ok "Created User"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  temurin-21-jre
msg_ok "Installed Dependencies"

msg_info "Installing ClipCascade ${CLIPCASCADE_VERSION}"
install -d -m 0755 /opt/clipcascade
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "/opt/clipcascade/${CLIPCASCADE_JAR}.tmp" \
  "${CLIPCASCADE_RELEASE}/${CLIPCASCADE_JAR}"
if ! echo "${CLIPCASCADE_JAR_SHA256}  /opt/clipcascade/${CLIPCASCADE_JAR}.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded ${CLIPCASCADE_JAR} failed SHA-256 verification; refusing to install."
  rm -f "/opt/clipcascade/${CLIPCASCADE_JAR}.tmp"
  exit 1
fi
mv "/opt/clipcascade/${CLIPCASCADE_JAR}.tmp" "/opt/clipcascade/${CLIPCASCADE_JAR}"
msg_ok "Installed ClipCascade"

# Pinned re-download updater used by update_script in ct/clipcascade.sh.
# Mirrors the install-time download (TLS + pinned SHA-256) and swaps the
# JAR atomically (stop, replace, start). Data lives under /opt/clipcascade
# (database/, logs/) and is untouched by the swap.
cat >/opt/clipcascade/clipcascade-update.sh <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
VERSION="v3.5.1"
RELEASE="https://github.com/Sathvik-Rao/ClipCascade/releases/download/${VERSION}"
JAR="ClipCascade-Server-JRE_21.jar"
JAR_SHA256="9281b487ff0af218e59674a1d81def9794232000e16de12c3b050fc8abecf8a5"
DEST="/opt/clipcascade/${JAR}"
TMP="${DEST}.tmp.$$"
trap 'rm -f "${TMP}"' EXIT
printf 'Updating ClipCascade to %s...\n' "${VERSION}"
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "${TMP}" "${RELEASE}/${JAR}"
if ! echo "${JAR_SHA256}  ${TMP}" | sha256sum -c - >/dev/null 2>&1; then
  printf 'Downloaded %s failed SHA-256 verification; refusing to install.\n' "${JAR}" >&2
  exit 1
fi
systemctl stop clipcascade 2>/dev/null || true
mv "${TMP}" "${DEST}"
chown clipcascade:clipcascade "${DEST}"
if ! systemctl start clipcascade; then
  printf 'Failed to start clipcascade after update; check journalctl -u clipcascade.\n' >&2
  exit 1
fi
UPDATEEOF
chmod +x /opt/clipcascade/clipcascade-update.sh

msg_info "Creating Directories"
install -d -m 0755 /opt/clipcascade/database /opt/clipcascade/logs
chown -R clipcascade:clipcascade /opt/clipcascade
msg_ok "Created Directories"

# Server configuration is environment-driven (upstream README "Advanced
# Details"). CC_PORT defaults to 8080; the remaining defaults match the
# upstream docker-compose defaults. Unattended installs keep the defaults;
# edit /etc/clipcascade/clipcascade.env afterwards to customise.
# CC_ALLOWED_ORIGINS is intentionally left at the upstream default (*):
# restricting it requires knowing the public origin/reverse-proxy URL, and
# setting a guessed value would break WebSocket clients. Set it in
# clipcascade.env before exposing the server publicly.
msg_info "Writing Configuration"
install -d -m 0755 /etc/clipcascade
cat >/etc/clipcascade/clipcascade.env <<'EOF'
CC_PORT=8080
CC_MAX_MESSAGE_SIZE_IN_MiB=1
CC_P2P_ENABLED=false
CC_SIGNUP_ENABLED=false
EOF
chmod 0644 /etc/clipcascade/clipcascade.env
msg_ok "Wrote Configuration"

# temurin-21-jre registers `java` via alternatives; resolve the real path
# now so the unit ExecStart is explicit and stable.
JAVA_BIN="$(command -v java || true)"
if [[ -z "$JAVA_BIN" || ! -x "$JAVA_BIN" ]]; then
  msg_error "java binary not found after installing temurin-21-jre; refusing to write service."
  exit 1
fi

msg_info "Creating Service"
cat >/etc/systemd/system/clipcascade.service <<EOF
[Unit]
Description=ClipCascade clipboard sync server
After=network.target

[Service]
Type=simple
User=clipcascade
Group=clipcascade
WorkingDirectory=/opt/clipcascade
EnvironmentFile=-/etc/clipcascade/clipcascade.env
ExecStart=${JAVA_BIN} -jar /opt/clipcascade/ClipCascade-Server-JRE_21.jar
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now clipcascade ||
  msg_warn "Service installed but failed to start; check journalctl -u clipcascade."
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
