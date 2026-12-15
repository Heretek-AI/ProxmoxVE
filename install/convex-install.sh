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

# Node runtime for "use node" actions: the pinned backend's LocalNodeExecutor
# spawns `node` and only accepts v22/v24/v26 (check_node_version in
# crates/node_executor/src/local.rs upstream); Debian's nodejs package is too
# old, so install via setup_nodejs and prove the convex service user can run it.
msg_info "Installing Node.js Runtime"
NODE_VERSION="22" setup_nodejs
case "$(node -v 2>/dev/null)" in
v22.* | v24.* | v26.*) ;;
*)
  msg_error "Installed Node.js ($(node -v 2>/dev/null || echo none)) is not a backend-supported v22/v24/v26 runtime."
  exit 1
  ;;
esac
if ! runuser -u convex -- node --version >/dev/null 2>&1; then
  msg_error "Node.js is not executable by the convex service user."
  exit 1
fi
msg_ok "Installed Node.js Runtime"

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
# catch_errors (above) installed the core on_exit as the EXIT trap; it writes
# the host-visible install markers and must keep running. Chain workdir
# cleanup in front of it instead of replacing the trap, preserving the exit
# status on_exit reads on entry ($?): save it, clean up with errexit off (a
# failing subshell exit would otherwise abort the handler), restore it as $?
# via the subshell, then call on_exit.
_convex_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${workdir}"
  (exit "$_rc")
  on_exit
}
trap _convex_install_exit EXIT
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

# Externally reachable origins for generated URLs (file-storage upload URLs
# etc.): the pinned backend defaults both to 127.0.0.1, which points remote
# clients at their own loopback. Default to this container's IPv4 address;
# operators behind a reverse proxy can override either value
# (var_convex_origin / var_convex_site at install time, or the CONVEX_ORIGIN
# / CONVEX_SITE entries in convex.env afterwards). Upstream requires
# --convex-origin and --convex-site together, so the unit always passes both.
CONVEX_ORIGIN="${var_convex_origin:-${CONVEX_ORIGIN:-}}"
CONVEX_SITE="${var_convex_site:-${CONVEX_SITE:-}}"
if [[ -z "$CONVEX_ORIGIN" || -z "$CONVEX_SITE" ]]; then
  convex_container_ip="$(hostname -I 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}' || true)"
  [[ -n "$convex_container_ip" ]] || convex_container_ip="127.0.0.1"
  [[ -n "$CONVEX_ORIGIN" ]] || CONVEX_ORIGIN="http://${convex_container_ip}:3210"
  [[ -n "$CONVEX_SITE" ]] || CONVEX_SITE="http://${convex_container_ip}:3211"
fi
while [[ "$CONVEX_ORIGIN" == */ ]]; do CONVEX_ORIGIN="${CONVEX_ORIGIN%/}"; done
while [[ "$CONVEX_SITE" == */ ]]; do CONVEX_SITE="${CONVEX_SITE%/}"; done
case "$CONVEX_ORIGIN" in
http://* | https://*) ;;
*)
  msg_error "Invalid CONVEX_ORIGIN '${CONVEX_ORIGIN}': must start with http:// or https://."
  exit 1
  ;;
esac
case "$CONVEX_SITE" in
http://* | https://*) ;;
*)
  msg_error "Invalid CONVEX_SITE '${CONVEX_SITE}': must start with http:// or https://."
  exit 1
  ;;
esac

# Restrictive umask from the first credential write until the admin key is
# finalized, so no credential file is ever briefly world-readable (0644
# under the inherited umask) before its chmod 0600 runs.
msg_info "Generating Instance Secret"
_old_umask="$(umask)"
umask 077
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
CONVEX_ORIGIN=${CONVEX_ORIGIN}
CONVEX_SITE=${CONVEX_SITE}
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
umask "$_old_umask"
msg_ok "Generated Admin Key"

# Updater used by update_script in ct/convex.sh. Resolves the latest
# precompiled release tag from the GitHub redirect, downloads the matching
# architecture archive, ELF-checks the binary, stages it on the destination
# filesystem and backs up the current binary before stopping the service,
# then swaps and restarts it. On stop/swap/start failure the previous
# binary is restored and the service restarted where possible (a kept
# backup is reported if even that fails). Restoring the binary does not
# roll back any database migrations a new version may already have applied.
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
# Staged/backup live next to BIN so the swap is a same-filesystem rename.
# The EXIT trap removes the workdir and any unswapped staged binary; a
# backup is removed only once the new binary is running or the old one is
# back in place, and is kept (with a diagnostic) if recovery itself fails.
staged="${BIN}.tmp.$$"
backup="${BIN}.bak.$$"
cleanup() {
  rm -rf "${workdir}"
  rm -f "${staged}"
}
trap cleanup EXIT
printf 'Updating Convex backend to %s...\n' "${tag}"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/convex.zip" \
  "${REPO}/releases/download/${tag}/${ASSET}"
unzip -q -o "${workdir}/convex.zip" -d "${workdir}"
if ! file "${workdir}/convex-local-backend" | grep -q 'ELF'; then
  printf 'Downloaded convex-local-backend is not an ELF binary; refusing to install.\n' >&2
  exit 1
fi

# Stage on the destination filesystem and retain the previous executable
# BEFORE stopping the service, so stop/swap/start failures are recoverable
# and a failed swap never truncates the running binary.
if ! install -m 0755 "${workdir}/convex-local-backend" "${staged}"; then
  printf 'Failed to stage the new convex binary next to %s; aborting update.\n' "${BIN}" >&2
  exit 1
fi
have_backup=0
if [ -f "${BIN}" ]; then
  if ! cp -p "${BIN}" "${backup}"; then
    printf 'Failed to back up the current convex binary to %s; aborting update.\n' "${backup}" >&2
    rm -f "${backup}"
    exit 1
  fi
  have_backup=1
fi

if ! systemctl stop convex; then
  printf 'Failed to stop convex before update; previous binary left in place.\n' >&2
  rm -f "${backup}"
  if ! systemctl start convex; then
    printf 'Warning: convex did not restart after the failed stop; check journalctl -u convex.\n' >&2
  fi
  exit 1
fi

if ! mv "${staged}" "${BIN}"; then
  printf 'Failed to install the new convex binary; restarting the previous version.\n' >&2
  rm -f "${backup}"
  if ! systemctl start convex; then
    printf 'Warning: convex did not restart after the failed swap; check journalctl -u convex.\n' >&2
  fi
  exit 1
fi

if ! systemctl start convex; then
  printf 'Failed to start convex after update; restoring the previous binary.\n' >&2
  if [ "${have_backup}" = "0" ]; then
    printf 'No previous binary was backed up, so nothing can be restored; check journalctl -u convex.\n' >&2
    exit 1
  fi
  if ! mv "${backup}" "${BIN}"; then
    printf 'Failed to restore the previous binary; backup kept at %s. Restoring a binary does not roll back database migrations. Check journalctl -u convex.\n' "${backup}" >&2
    exit 1
  fi
  have_backup=0
  if ! systemctl start convex; then
    printf 'Previous binary restored but convex failed to start; check journalctl -u convex. Note: restoring the binary does not roll back database migrations.\n' >&2
    exit 1
  fi
  printf 'Previous convex binary restored and service restarted. Note: restoring the binary does not roll back database migrations the new version may have applied; check journalctl -u convex.\n' >&2
  exit 1
fi

rm -f "${backup}"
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
ExecStart=${CONVEX_BIN} --instance-name \${CONVEX_INSTANCE_NAME} --instance-secret \${CONVEX_INSTANCE_SECRET} --convex-origin \${CONVEX_ORIGIN} --convex-site \${CONVEX_SITE} --port 3210 --site-proxy-port 3211 --local-storage ${CONVEX_DATA_DIR}/convex_local_storage ${CONVEX_DATA_DIR}/convex_local_backend.sqlite3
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
# Bounded overall budget (~30s): --max-time caps every request (and never
# exceeds the remaining budget), so a backend that accepts a connection
# but never answers cannot hang the install before its final cleanup.
health_deadline=$((SECONDS + 30))
convex_responding=0
while ((SECONDS < health_deadline)); do
  remaining=$((health_deadline - SECONDS))
  poll_timeout=5
  if ((remaining < poll_timeout)); then
    poll_timeout=$remaining
  fi
  if curl -fs --connect-timeout 2 --max-time "$poll_timeout" http://127.0.0.1:3210/version >/dev/null 2>&1; then
    convex_responding=1
    break
  fi
  remaining=$((health_deadline - SECONDS))
  if ((remaining <= 0)); then
    break
  fi
  if ((remaining < 2)); then
    sleep "$remaining"
  else
    sleep 2
  fi
done
if ((convex_responding)); then
  msg_ok "Convex Backend Is Responding"
else
  msg_warn "Convex backend did not answer on http://127.0.0.1:3210/version within ~30 seconds; check journalctl -u convex."
fi

motd_ssh
customize
cleanup_lxc
