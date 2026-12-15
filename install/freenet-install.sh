#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://freenet.org

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Creating Freenet User"
id freenet >/dev/null 2>&1 || $STD useradd --create-home --home-dir /var/lib/freenet --shell /usr/sbin/nologin freenet
msg_ok "Created Freenet User"

# freenet-deploy downloads a Freenet release tarball, verifies its SHA-256,
# and installs the static musl binary to /usr/local/bin/freenet. With no
# checksum argument it verifies against the digest published in the GitHub
# release metadata instead, and refuses to deploy when no digest is
# available. Updates run it with the new release tag. The node runs with
# --disable-auto-update: updates are applied by /usr/bin/update through this
# same verified deploy path, never by the node replacing its own binary.
cat <<'EOF' >/usr/local/bin/freenet-deploy
#!/usr/bin/env bash
# Usage: freenet-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: freenet-deploy <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

case "$(uname -m)" in
  x86_64 | amd64) arch="x86_64" ;;
  aarch64 | arm64) arch="aarch64" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

asset="freenet-${arch}-unknown-linux-musl.tar.gz"
url="https://github.com/freenet/freenet-core/releases/download/v${version}/${asset}"

tmp="$(mktemp -d)"

# Preserve availability on any failure path: a failed download,
# checksum mismatch, corrupt archive, or half-finished install must
# leave the old binary in place and the service running, never
# exited with the service stopped. The binary is only replaced after
# the download is verified and the archive checked (below); once the
# replacement phase starts, the previous binary is backed up first
# and restored here if any later step fails.
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ -f "$tmp/backup/freenet" ]]; then
      cp -a "$tmp/backup/freenet" /usr/local/bin/freenet 2>/dev/null || true
    elif [[ -f "$tmp/backup/.absent-freenet" ]]; then
      rm -f /usr/local/bin/freenet 2>/dev/null || true
    fi
    # Remove this invocation's /usr/local/bin staging file (created just
    # above; a failed rename leaves it outside $tmp, where the rm -rf
    # below would not reach it).
    rm -f "/usr/local/bin/freenet.tmp.$$" 2>/dev/null || true
    if [[ -f "$tmp/backup/.credential" ]]; then
      cp -a "$tmp/backup/.credential" "${HOME:-/root}/.freenet" 2>/dev/null || true
    elif [[ -f "$tmp/backup/.absent-credential" ]]; then
      rm -f "${HOME:-/root}/.freenet" 2>/dev/null || true
    fi
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start freenet 2>/dev/null || true
    fi
  else
    # The deploy succeeded, but the backup and previous version marker
    # are kept for the caller: if the new binary then fails to start,
    # the caller restores them via freenet-rollback (see
    # ct/freenet.sh). The $tmp trap registered by freenet-rollback
    # cleans up after a restore; on a successful start the caller runs
    # freenet-rollback --commit, which deletes the backup itself.
    keep_backup=1
  fi
  if [[ "${keep_backup:-0}" -ne 1 ]]; then
    rm -rf "$tmp" 2>/dev/null || true
  fi
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

echo "Downloading ${asset}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$url" -o "$tmp/$asset"

if [[ -z "$expected_sha" ]]; then
  # Bound the metadata request: on the update path the service is
  # already stopped, so a stalled response must fail (empty digest ->
  # refusal below) instead of blocking forever with the node down.
  expected_sha=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/freenet/freenet-core/releases/tags/v${version}" |
    jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest // empty' |
    sed 's/^sha256://')
fi
[[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || {
  echo "No published SHA-256 for ${asset}; refusing to deploy" >&2
  exit 1
}
echo "${expected_sha}  $tmp/$asset" | sha256sum -c --quiet - || {
  echo "SHA-256 mismatch for ${asset}; refusing to deploy" >&2
  exit 1
}

mkdir -p "$tmp/extracted"
tar -xzf "$tmp/$asset" -C "$tmp/extracted"
[[ -f "$tmp/extracted/freenet" ]] || {
  echo "freenet binary missing in ${asset}" >&2
  exit 1
}
# The tarball ships the binary without the executable bit, so set it
# before the install below.
chmod 0755 "$tmp/extracted/freenet"
# Back up the binary about to be replaced before touching it, then
# install via a temporary file + rename in /usr/local/bin so a failure
# mid-copy cannot leave a partial binary behind (the EXIT trap above
# restores this backup and restarts the service).
mkdir -p "$tmp/backup"
if [[ -e /usr/local/bin/freenet ]]; then
  cp -a /usr/local/bin/freenet "$tmp/backup/.freenet staging"
  mv -f "$tmp/backup/.freenet staging" "$tmp/backup/freenet"
else
  : >"$tmp/backup/.absent-freenet"
fi
# Preserve the previous version marker with the backup: a caller-side
# rollback (freenet-rollback) restores it so the stamp never claims a
# version whose binary is not installed.
if [[ -f "${HOME:-/root}/.freenet" ]]; then
  cp -a "${HOME:-/root}/.freenet" "$tmp/backup/.credential"
else
  : >"$tmp/backup/.absent-credential"
fi
install -m 0755 "$tmp/extracted/freenet" "/usr/local/bin/freenet.tmp.$$"
mv -f "/usr/local/bin/freenet.tmp.$$" /usr/local/bin/freenet

echo "$version" >"${HOME:-/root}/.freenet"

# Success path: no staging file remains (the rename consumed it), but
# remove any straggler defensively. The backup directory deliberately
# survives (deploy_cleanup_on_exit keeps $tmp on success): the caller
# decides when the new binary is proven by committing
# (freenet-rollback --commit deletes it) or rolling back.
rm -f "/usr/local/bin/freenet.tmp.$$"
echo "$tmp" >"${HOME:-/root}/.freenet-backup-dir"
EOF
chmod +x /usr/local/bin/freenet-deploy

# freenet-rollback <new-tmpdir> restores the previous binary and
# version marker preserved by freenet-deploy; freenet-rollback
# --commit <new-tmpdir> deletes that backup once the new binary is
# proven running. The pointer file ${HOME}/.freenet-backup-dir holds
# the temp directory freenet-deploy kept, so the caller (ct/freenet.sh
# update_script and the fresh install below) can find the backup after
# freenet-deploy exits.
cat <<'EOF' >/usr/local/bin/freenet-rollback
#!/usr/bin/env bash
# Usage: freenet-rollback [--commit] <deploy-tmpdir>
set -euo pipefail

tmp="${1:-}"
if [[ "${1:-}" == "--commit" ]]; then
  tmp="${2:-}"
  rm -rf "$tmp" 2>/dev/null || true
  rm -f "${HOME:-/root}/.freenet-backup-dir" 2>/dev/null || true
  exit 0
fi
[[ -n "$tmp" ]] || {
  echo "usage: freenet-rollback [--commit] <deploy-tmpdir>" >&2
  exit 1
}

rollback_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 && -f "$tmp/backup/freenet" ]]; then
    cp -a "$tmp/backup/freenet" /usr/local/bin/freenet 2>/dev/null || true
  fi
  # Delete the backup and its pointer only after a successful
  # restore: on failure keep both so freenet-rollback can be rerun
  # once the write problem (e.g. /usr/local unwritable) is fixed.
  if [[ "${status}" -eq 0 ]]; then
    rm -rf "$tmp" 2>/dev/null || true
    rm -f "${HOME:-/root}/.freenet-backup-dir" 2>/dev/null || true
  fi
  exit "${status}"
}
trap rollback_cleanup_on_exit EXIT

systemctl stop freenet 2>/dev/null || true
if [[ -f "$tmp/backup/freenet" ]]; then
  cp -a "$tmp/backup/freenet" /usr/local/bin/freenet
elif [[ -f "$tmp/backup/.absent-freenet" ]]; then
  rm -f /usr/local/bin/freenet
else
  echo "No preserved previous binary in $tmp/backup; nothing to restore" >&2
  exit 1
fi
if [[ -f "$tmp/backup/.credential" ]]; then
  cp -a "$tmp/backup/.credential" "${HOME:-/root}/.freenet"
elif [[ -f "$tmp/backup/.absent-credential" ]]; then
  rm -f "${HOME:-/root}/.freenet"
fi
EOF
chmod +x /usr/local/bin/freenet-rollback

# Freenet v0.2.177 release tarballs (github.com/freenet/freenet-core tag
# v0.2.177). The digests are the values published in the release's
# SHA256SUMS.txt; the pinned install never fetches them at runtime.
FREENET_VERSION="0.2.177"
case "$(uname -m)" in
x86_64 | amd64) FREENET_SHA256="d3778f3a80ff913ab5c34772689aa3c91098de8f2e8549df473d46aa2a58479d" ;;
aarch64 | arm64) FREENET_SHA256="6a06769b3318527ab0197a0860ac00ae301393485f0899be320231194f2e8326" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Freenet ${FREENET_VERSION}"
$STD /usr/local/bin/freenet-deploy "$FREENET_VERSION" "$FREENET_SHA256"
# freenet-deploy keeps its rollback backup until startup is checked;
# commit it now that the deploy succeeded (a first install has no
# previous binary to restore, so --commit just removes the backup).
FREENET_DEPLOY_TMP="$(cat "${HOME:-/root}/.freenet-backup-dir" 2>/dev/null)"
if [[ -n "$FREENET_DEPLOY_TMP" ]]; then
  $STD /usr/local/bin/freenet-rollback --commit "$FREENET_DEPLOY_TMP"
fi
msg_ok "Installed Freenet ${FREENET_VERSION}"

msg_info "Creating Service"
mkdir -p /var/lib/freenet/.config/freenet /var/lib/freenet/.local/state/freenet /var/lib/freenet/.local/share/freenet
chown -R freenet:freenet /var/lib/freenet
find /var/lib/freenet/.config -type d -exec chmod 750 {} +
find /var/lib/freenet/.local -type d -exec chmod 750 {} +
# Size MemoryMax like the upstream service installer does (3/4 of RAM,
# between 2 GiB and 4 GiB) so the bounded contract-compile worker has
# headroom beside the node; fall back to 2G when MemTotal is unreadable.
mem_total_kib=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)
memory_max="2G"
if [[ "$mem_total_kib" =~ ^[0-9]+$ ]]; then
  mem_gib=$((mem_total_kib / 1048576))
  memory_max="$(((mem_gib * 3) / 4))G"
  if [[ "$mem_gib" -lt 3 ]]; then
    memory_max="2G"
  elif [[ "$mem_gib" -gt 5 ]]; then
    memory_max="4G"
  fi
fi
cat <<EOF >/etc/systemd/system/freenet.service
[Unit]
Description=Freenet Node
Documentation=https://freenet.org
After=network-online.target
Wants=network-online.target
StartLimitBurst=5
StartLimitIntervalSec=120
StartLimitAction=none

[Service]
Type=simple
User=freenet
Environment=HOME=/var/lib/freenet
# The node is run and updated by this script set, not by itself: disable
# the node's own auto-update check (--disable-auto-update in ExecStart) so
# it never exits 42 expecting a supervisor that is not there. /usr/bin/update
# runs freenet-deploy instead, which verifies the new release's SHA-256
# before anything is installed.
ExecStart=/usr/local/bin/freenet network --disable-auto-update --ws-api-address :: --network-port 31337
TimeoutStartSec=120
Restart=always
RestartSec=10
TimeoutStopSec=45
SuccessExitStatus=42 43
RestartPreventExitStatus=43
StandardOutput=journal
StandardError=journal
SyslogIdentifier=freenet
LimitNOFILE=65536
MemoryMax=${memory_max}
CPUQuota=200%
OOMPolicy=continue

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable --now freenet
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
