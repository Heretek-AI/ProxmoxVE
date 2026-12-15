#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://docs.convex.dev/self-hosting

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream precompiled release. Re-verify the asset names and that
# the download is still the expected archive before bumping: upstream
# publishes no checksum or signature assets for these releases (verified
# against the release asset list), so the download below is TLS-only from
# GitHub and the extracted binary is ELF-checked before it is installed.
CONVEX_VERSION="precompiled-2026-11-30-e48d3c8"
CONVEX_RELEASE="https://github.com/convex/convex-backend/releases/download/${CONVEX_VERSION}"
CONVEX_BIN="/opt/convex/convex-local-backend"
CONVEX_DATA_DIR="/var/lib/convex"
CONVEX_ENV_FILE="/opt/convex/convex.env"
CONVEX_SECRET_FILE="/opt/convex/instance-secret.txt"
CONVEX_ADMIN_KEY_FILE="/opt/convex/admin-key.txt"

# Dedicated system user for the backend (no login shell, no home directory).
msg_info "Creating User"
id -u convex >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin convex
msg_ok "Created User"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  file \
  libstdc++6 \
  openssl \
  unzip
msg_ok "Installed Dependencies"

case "$(uname -m)" in
x86_64) CONVEX_ASSET="convex-local-backend-x86_64-unknown-linux-gnu.zip" ;;
aarch64) CONVEX_ASSET="convex-local-backend-aarch64-unknown-linux-gnu.zip" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Creating Directories"
install -d -m 0755 /opt/convex
install -d -m 0750 -o convex -g convex "$CONVEX_DATA_DIR"
install -d -m 0750 -o convex -g convex "${CONVEX_DATA_DIR}/convex_local_storage"
msg_ok "Created Directories"

msg_info "Downloading Convex Backend ${CONVEX_VERSION}"
workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/convex.zip" \
  "${CONVEX_RELEASE}/${CONVEX_ASSET}"
$STD unzip -q -o "${workdir}/convex.zip" -d "${workdir}"
if [[ ! -f "${workdir}/convex-local-backend" ]] || ! file "${workdir}/convex-local-backend" | grep -q "ELF"; then
  msg_error "Downloaded convex-local-backend is not an ELF binary; refusing to install."
  exit 1
fi
install -m 0755 "${workdir}/convex-local-backend" "${CONVEX_BIN}"
chown root:convex "$CONVEX_BIN"
msg_ok "Installed Convex Backend"

# Instance name + secret. The secret is the root secret of the deployment:
# anyone holding it can deploy code and read data, so it is kept in a 0600
# file owned by the service user and never printed to the journal.
CONVEX_INSTANCE_NAME="${var_convex_instance_name:-convex-self-hosted}"
if [[ ! "$CONVEX_INSTANCE_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  msg_error "Invalid instance name: ${CONVEX_INSTANCE_NAME}"
  exit 1
fi

msg_info "Generating Instance Secret"
if [[ -f "$CONVEX_SECRET_FILE" ]]; then
  CONVEX_INSTANCE_SECRET="$(cat "$CONVEX_SECRET_FILE")"
else
  CONVEX_INSTANCE_SECRET="$(openssl rand -hex 32)"
  printf '%s\n' "$CONVEX_INSTANCE_SECRET" >"$CONVEX_SECRET_FILE"
fi
if [[ ! "$CONVEX_INSTANCE_SECRET" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Instance secret file does not contain a 64-character hex secret; refusing to continue."
  exit 1
fi
chmod 0600 "$CONVEX_SECRET_FILE"
chown convex:convex "$CONVEX_SECRET_FILE"
cat >"$CONVEX_ENV_FILE" <<EOF
CONVEX_INSTANCE_NAME=${CONVEX_INSTANCE_NAME}
CONVEX_INSTANCE_SECRET=${CONVEX_INSTANCE_SECRET}
EOF
chmod 0600 "$CONVEX_ENV_FILE"
chown convex:convex "$CONVEX_ENV_FILE"
msg_ok "Generated Instance Secret"

msg_info "Generating Admin Key"
"$CONVEX_BIN" keygen admin-key \
  --instance-name "$CONVEX_INSTANCE_NAME" \
  --instance-secret "$CONVEX_INSTANCE_SECRET" >"$CONVEX_ADMIN_KEY_FILE"
chmod 0600 "$CONVEX_ADMIN_KEY_FILE"
chown convex:convex "$CONVEX_ADMIN_KEY_FILE"
msg_ok "Generated Admin Key"

# Updater used by update_script in ct/convex.sh. Resolves the latest
# precompiled release tag from the GitHub redirect, downloads the matching
# architecture archive, ELF-checks the binary, swaps it in while the
# service is stopped and restarts it. Any failure leaves the running
# binary (and its data directory) untouched.
msg_info "Installing Updater"
cat >/opt/convex/convex-update-src <<'UPDATEEOF'
#!/usr/bin/env sh
set -eu
BIN="/opt/convex/convex-local-backend"
REPO="https://github.com/convex/convex-backend"

case "$(uname -m)" in
  x86_64) ASSET="convex-local-backend-x86_64-unknown-linux-gnu.zip" ;;
  aarch64) ASSET="convex-local-backend-aarch64-unknown-linux-gnu.zip" ;;
  *) printf 'Unsupported architecture: %s\n' "$(uname -m)" >&2; exit 1 ;;
esac

latest_url="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL -o /dev/null -w '%{url_effective}' "${REPO}/releases/latest")"
tag="${latest_url##*/}"
case "${tag}" in
  precompiled-[0-9-]*-[0-9a-f]*) ;;
  *) printf 'Unexpected latest release tag: %s\n' "${tag}" >&2; exit 1 ;;
esac

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
printf 'Updating Convex backend to %s...\n' "${tag}"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/convex.zip" \
  "${REPO}/releases/download/${tag}/${ASSET}"
unzip -q -o "${workdir}/convex.zip" -d "${workdir}"
if ! file "${workdir}/convex-local-backend" | grep -q 'ELF'; then
  printf 'Downloaded convex-local-backend is not an ELF binary; refusing to install.\n' >&2
  exit 1
fi
chmod 0755 "${workdir}/convex-local-backend"
systemctl stop convex 2>/dev/null || true
mv "${workdir}/convex-local-backend" "${BIN}.tmp.$$"
mv "${BIN}.tmp.$$" "${BIN}"
if ! systemctl start convex; then
  printf 'Failed to start convex after update; check journalctl -u convex.\n' >&2
  exit 1
fi
printf 'Convex backend updated to %s.\n' "${tag}"
UPDATEEOF
chmod 0755 /opt/convex/convex-update-src
msg_ok "Installed Updater"

msg_info "Creating Service"
cat >/etc/systemd/system/convex.service <<EOF
[Unit]
Description=Convex self-hosted backend
After=network.target
Wants=network.target

[Service]
Type=simple
User=convex
Group=convex
WorkingDirectory=${CONVEX_DATA_DIR}
EnvironmentFile=${CONVEX_ENV_FILE}
ExecStart=${CONVEX_BIN} --instance-name \${CONVEX_INSTANCE_NAME} --instance-secret \${CONVEX_INSTANCE_SECRET} --port 3210 --site-proxy-port 3211 --local-storage ${CONVEX_DATA_DIR}/convex_local_storage ${CONVEX_DATA_DIR}/convex_local_backend.sqlite3
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${CONVEX_DATA_DIR}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now convex ||
  msg_warn "Convex service installed but failed to start; check journalctl -u convex."
msg_ok "Created Service"

msg_info "Waiting for Convex Backend"
for _ in $(seq 1 15); do
  if curl -fs http://127.0.0.1:3210/version >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
if curl -fs http://127.0.0.1:3210/version >/dev/null 2>&1; then
  msg_ok "Convex Backend Is Responding"
else
  msg_warn "Convex backend did not answer on http://127.0.0.1:3210/version yet; check journalctl -u convex."
fi

motd_ssh
customize
cleanup_lxc
