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
  jq
msg_ok "Installed Dependencies"

# The Temurin JRE package is not in the default Debian repositories; only
# setup_java configures the Adoptium APT source (and it installs
# temurin-21-jdk, which registers `java` via alternatives). Requesting the
# JRE package from plain apt-get on a clean container therefore fails
# before anything is installed, so let setup_java provide Java 21.
msg_info "Installing Java 21 (Adoptium Temurin)"
JAVA_VERSION="21" setup_java
msg_ok "Installed Java 21"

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
# Only the writable data directories belong to the service account. The
# updater, the JAR and their parent directory stay root-owned: a recursive
# chown here would let the service account replace clipcascade-update.sh
# (the parent is writable by its owner), and ct/clipcascade.sh runs that
# script as root during updates.
chown -R clipcascade:clipcascade /opt/clipcascade/database /opt/clipcascade/logs
chown root:root /opt/clipcascade /opt/clipcascade/clipcascade-update.sh "/opt/clipcascade/${CLIPCASCADE_JAR}"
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

# setup_java's temurin-21-jdk registers `java` via alternatives; resolve
# the real path now so the unit ExecStart is explicit and stable.
JAVA_BIN="$(command -v java || true)"
if [[ -z "$JAVA_BIN" || ! -x "$JAVA_BIN" ]]; then
  msg_error "java binary not found after installing Java via setup_java; refusing to write service."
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
if ! systemctl enable -q --now clipcascade; then
  msg_warn "Service installed but failed to start; check journalctl -u clipcascade."
  msg_error "Failed to enable/start the clipcascade service; installation will not continue."
  exit 1
fi
msg_ok "Created Service"

# Upstream v3.5.1 seeds the admin account with the published password
# admin123 (ServerConstants.DEFAULT_ADMIN_PASSWORD; no environment
# override exists) the first time the user table is empty, and this
# installer starts the service reachable on port 8080. Rotate that
# credential to a unique per-install password before reporting success:
# log in as admin/admin123 over loopback (login expects the SHA3-512
# digest of the password), then PUT the digest of the generated password
# to /update-password. The generated password is saved to
# /root/clipcascade.creds (mode 600) for the operator. If the rotation
# fails, do not leave the published credential active: stop the service
# and fail the installation.
msg_info "Rotating default admin password"
CLIPCASCADE_ADMIN_PASSWORD="$(openssl rand -hex 24)"
if [[ -z "${CLIPCASCADE_ADMIN_PASSWORD}" ]]; then
  msg_error "Failed to generate an admin password; refusing to leave the published default active."
  systemctl stop clipcascade 2>/dev/null || true
  exit 1
fi
CLIPCASCADE_COOKIE_JAR="$(mktemp)"
trap 'rm -f "${CLIPCASCADE_COOKIE_JAR}"' EXIT
CLIPCASCADE_BASE="http://127.0.0.1:8080"
CLIPCASCADE_ROTATED=0
for _ in {1..30}; do
  if curl --proto '=http' -fsS -o /dev/null "${CLIPCASCADE_BASE}/health" 2>/dev/null; then
    CLIPCASCADE_CSRF_TOKEN="$({
      curl --proto '=http' -fsS -c "${CLIPCASCADE_COOKIE_JAR}" "${CLIPCASCADE_BASE}/login" 2>/dev/null |
        grep -oE 'name="_csrf" value="[^"]+"' | head -n 1 | sed -E 's/.*value="([^"]+)".*/\1/'
    } || true)"
    if [[ -n "${CLIPCASCADE_CSRF_TOKEN}" ]]; then
      CLIPCASCADE_OLD_DIGEST="$(printf '%s' 'admin123' | openssl dgst -sha3-512 -hex | awk '{print $NF}')"
      CLIPCASCADE_NEW_DIGEST="$(printf '%s' "${CLIPCASCADE_ADMIN_PASSWORD}" | openssl dgst -sha3-512 -hex | awk '{print $NF}')"
      if curl --proto '=http' -fsS -o /dev/null -w '%{http_code}' -c "${CLIPCASCADE_COOKIE_JAR}" -b "${CLIPCASCADE_COOKIE_JAR}" \
        -X POST --data-urlencode "username=admin" \
        --data-urlencode "password=${CLIPCASCADE_OLD_DIGEST}" \
        --data-urlencode "_csrf=${CLIPCASCADE_CSRF_TOKEN}" \
        "${CLIPCASCADE_BASE}/login" 2>/dev/null | grep -qx '302'; then
        CLIPCASCADE_API_TOKEN="$({
          curl --proto '=http' -fsS -b "${CLIPCASCADE_COOKIE_JAR}" "${CLIPCASCADE_BASE}/csrf-token" 2>/dev/null |
            jq -r '.token'
        } || true)"
        if [[ -n "${CLIPCASCADE_API_TOKEN}" && "${CLIPCASCADE_API_TOKEN}" != "null" ]] &&
          curl --proto '=http' -fsS -o /dev/null -b "${CLIPCASCADE_COOKIE_JAR}" \
            -H "X-CSRF-TOKEN: ${CLIPCASCADE_API_TOKEN}" \
            -H 'Content-Type: application/json' \
            -X PUT --data "{\"newPassword\":\"${CLIPCASCADE_NEW_DIGEST}\"}" \
            "${CLIPCASCADE_BASE}/update-password" 2>/dev/null; then
          CLIPCASCADE_ROTATED=1
          break
        fi
      fi
    fi
  fi
  sleep 2
done
trap - EXIT
rm -f "${CLIPCASCADE_COOKIE_JAR}"
if [[ "${CLIPCASCADE_ROTATED}" != "1" ]]; then
  msg_error "Could not rotate the default admin password; stopping clipcascade so the published admin123 credential is not left active. Check journalctl -u clipcascade, then fix and start the service."
  systemctl stop clipcascade 2>/dev/null || true
  exit 1
fi
install -m 0600 /dev/null /root/clipcascade.creds
{
  printf 'ClipCascade admin credentials (generated at install; the published upstream default admin123 was rotated)\n'
  printf 'Username: admin\n'
  printf 'Password: %s\n' "${CLIPCASCADE_ADMIN_PASSWORD}"
} >/root/clipcascade.creds
msg_ok "Rotated default admin password (saved to /root/clipcascade.creds)"

motd_ssh
customize
cleanup_lxc
