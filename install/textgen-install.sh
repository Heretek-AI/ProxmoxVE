#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/oobabooga/text-generation-webui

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

msg_info "Creating TextGen Updater"
cat <<'EOF' >/usr/local/bin/textgen-update
#!/usr/bin/env bash
# Downloads the official TextGen portable Linux CPU tarball, verifies its
# SHA-256 digest (from the GitHub release asset metadata), and installs it
# under /opt/textgen. Package layout: textgen-<ver>/ with a `textgen`
# launcher, app/ (bundled portable_env python server) and user_data/
# (models, settings, characters). user_data/ is preserved across updates.
# Usage: textgen-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/oobabooga/textgen/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/oobabooga/textgen/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "ERROR: invalid TextGen release tag: ${tag}" >&2
  exit 1
}

case "$(uname -m)" in
x86_64 | amd64) ;;
*)
  echo "ERROR: TextGen portable CPU build is x86_64-only here; unsupported architecture: $(uname -m) (arm64 ships a CUDA-only portable)" >&2
  exit 1
  ;;
esac

version="${tag#v}"
asset="textgen-portable-${version}-linux-cpu.tar.gz"
base_url="https://github.com/oobabooga/textgen/releases/download/${tag}"

# Upstream publishes no checksum file; the release asset metadata carries a
# sha256 digest. Resolve and require it before downloading anything else.
# When the unauthenticated API is rate-limited (HTTP 403), fall back to the
# canonical digest recorded for this release in the installer that shipped
# with it; for any other release the API digest is mandatory and a 403 there
# fails closed instead of installing unverified.
expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/oobabooga/textgen/releases/tags/${tag}" 2>/dev/null |
  jq -r --arg asset "${asset}" \
  '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
expected="${expected#sha256:}"
if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ && "${asset}" == "textgen-portable-4.9-linux-cpu.tar.gz" ]]; then
  expected="b38b2e09c9d7fd4b314aaaf881c92e55d4d6187f1a8324f986fc8b739b48efaa"
fi
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset} in release ${tag}; refusing to install unverified" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 3600 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

topdir="textgen-${version}"
tar xzf "${tmpdir}/${asset}" -C "${tmpdir}"
[[ -x "${tmpdir}/${topdir}/textgen" && -x "${tmpdir}/${topdir}/app/portable_env/bin/python3" ]] || {
  echo "ERROR: launcher or bundled python missing from extracted ${asset}" >&2
  exit 1
}
chmod +x "${tmpdir}/${topdir}/textgen"

# Download, verification and extraction are complete and the running service
# is untouched until here. Preserve user_data/ (models, settings, CMD_FLAGS)
# across the swap, stop the service only for the app swap, and restart it on
# any failure after the stop (EXIT trap) so a failed update leaves the
# previous app serving instead of a stopped service.
mkdir -p /opt/textgen

# Seed the installed user_data dir / CMD_FLAGS from the tarball only on first
# install; never clobber an existing user_data tree on update.
installed_user_data=""
if [[ -d /opt/textgen/user_data ]]; then
  installed_user_data="$(readlink -f /opt/textgen/user_data)"
fi

# Previous selection, saved before any link changes so a failed
# activation can restore the previous installation instead of retrying
# the replacement. Empty means the link did not exist (first install).
prev_current_target=""
prev_user_data_target=""
if [[ -L /opt/textgen/current ]]; then
  prev_current_target="$(readlink /opt/textgen/current)"
fi
if [[ -L /opt/textgen/user_data ]]; then
  prev_user_data_target="$(readlink /opt/textgen/user_data)"
fi
# Highest-priority restoration target (same-version reinstall): the
# directory moved to <topdir>.old by THIS run, registered only after
# that move succeeds below. A pre-existing .old is a stale leftover
# (deleted before the move); registering it early let an earlier
# failure "restore" it over the live tree.
prev_same_version_dir=""

service_stopped=0
# Completed-mutation flags, set immediately after each mutation so a
# failure part-way through the swap (tree moved/promotion/link
# change) still restores what was actually changed. links_swapped
# alone was set only after BOTH links changed: a failed promotion
# left `current` pointing at the moved-away (now missing) tree, and a
# failed second link left the first link changed, with the trap
# skipping restoration either way.
tree_moved=0
current_link_changed=0
user_data_link_changed=0
update_succeeded=0
restore_previous_installation() {
  # Restore both previous link targets (or drop links that did not
  # exist before this run) so the service restarts the previous tree.
  if [[ -n "${prev_current_target}" ]]; then
    ln -sfn "${prev_current_target}" /opt/textgen/current || true
  else
    rm -f /opt/textgen/current || true
  fi
  if [[ -n "${prev_user_data_target}" ]]; then
    ln -sfn "${prev_user_data_target}" /opt/textgen/user_data || true
  else
    rm -f /opt/textgen/user_data || true
  fi
  # Same-version reinstall: the previous tree is the moved-aside .old
  # directory; put it back as the live tree (the failed replacement is
  # the directory currently at <topdir>).
  if [[ -n "${prev_same_version_dir}" && -d "${prev_same_version_dir}" ]]; then
    rm -rf "/opt/textgen/${topdir}" || true
    mv "${prev_same_version_dir}" "/opt/textgen/${topdir}" || true
  fi
}
restart_stopped_service() {
  # Activation of the new tree failed (or an earlier step failed after
  # a tree/link mutation): restore each completed mutation instead of
  # retrying the replacement or starting through a link to a
  # moved-away tree. Never restore over a succeeded activation.
  # Restoration runs even when the service was already inactive when
  # this run started (direct same-version update, service_stopped=0):
  # gating it on the stop would strand the previous tree in .old
  # behind a link to the missing live tree, and a retry would delete
  # the preserved user data. Only the restart stays gated, so a
  # service that was stopped before this run is not started by it.
  if [[ "${update_succeeded}" -ne 1 ]]; then
    if [[ "${tree_moved}" -eq 1 || "${current_link_changed}" -eq 1 || "${user_data_link_changed}" -eq 1 ]]; then
      restore_previous_installation
    fi
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start textgen 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

# Stop before copying user_data so the staged copy is complete; the
# EXIT trap above restarts the service if anything after the stop fails.
if systemctl is-active --quiet textgen 2>/dev/null; then
  service_stopped=1
  systemctl stop textgen
fi

if [[ -n "${installed_user_data}" ]]; then
  rm -rf "${tmpdir}/${topdir}/user_data"
  cp -a "${installed_user_data}" "${tmpdir}/${topdir}/user_data"
fi

rm -rf "/opt/textgen/${topdir}.new"
mv "${tmpdir}/${topdir}" "/opt/textgen/${topdir}.new"
rm -rf "/opt/textgen/${topdir}.old"
prev_same_version_dir=""
if [[ -e "/opt/textgen/${topdir}" ]]; then
  mv "/opt/textgen/${topdir}" "/opt/textgen/${topdir}.old"
  tree_moved=1
  # Same-version reinstall: register the moved-aside tree as the
  # rollback target only AFTER its move succeeded (a stale .old
  # leftover from an interrupted earlier run must never be
  # "restored"). The links already point at this topdir name, which
  # is now missing until promotion below.
  if [[ "${prev_current_target}" == "${topdir}" ]]; then
    prev_same_version_dir="/opt/textgen/${topdir}.old"
  fi
fi
mv "/opt/textgen/${topdir}.new" "/opt/textgen/${topdir}"

# Stable paths the systemd unit and operators use: user_data symlink keeps
# models/settings in one place across version swaps. Select the new tree
# BEFORE starting the service (ExecStart/WorkingDirectory use current),
# and retain the .old rollback tree until startup has succeeded. Each
# link mutation is flagged immediately (see the EXIT trap): a failure
# between the two links restores the completed partial swap.
ln -sfn "${topdir}" /opt/textgen/current
current_link_changed=1
ln -sfn "/opt/textgen/${topdir}/user_data" /opt/textgen/user_data
user_data_link_changed=1
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start textgen
  service_stopped=0
fi
# Activation succeeded: the replacement stays selected and the
# rollback tree can go. Mark success so the EXIT trap cannot restore
# the previous installation over a healthy new one.
update_succeeded=1
rm -rf "/opt/textgen/${topdir}.old"
printf '%s\n' "${version}" >/opt/textgen/VERSION
printf '%s\n' "${version}" >"${HOME:-/root}/.textgen"
echo "Installed TextGen ${tag}"
EOF
chmod +x /usr/local/bin/textgen-update
msg_ok "Created TextGen Updater"

msg_info "Installing TextGen"
$STD /usr/local/bin/textgen-update "${var_textgen_version:-latest}"
msg_ok "Installed TextGen"

msg_info "Creating TextGen User"
if ! id textgen >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/textgen --shell /usr/sbin/nologin textgen
fi
mkdir -p /var/lib/textgen /var/cache/textgen
chown textgen:textgen /var/lib/textgen /var/cache/textgen
chmod 0750 /var/lib/textgen
# The portable tree is read/executed by the service user; user_data must be
# writable for chats, settings and downloaded models.
chown -R textgen:textgen /opt/textgen
msg_ok "Created TextGen User"

installed="$(readlink -f /opt/textgen/current)"
[[ -d "${installed}/user_data" ]] || {
  echo "ERROR: user_data missing from installed TextGen at ${installed}" >&2
  exit 1
}
mkdir -p "${installed}/user_data/models"
# Default flags: listen on the LAN (127.0.0.1 is useless inside a container
# for the operator) with the API enabled, but no public share tunnel.
# CMD_FLAGS.txt is appended to argv by upstream; CLI args take precedence.
if [[ ! -f "${installed}/user_data/CMD_FLAGS.txt" ]]; then
  printf '%s\n' '--listen' '--api' >"${installed}/user_data/CMD_FLAGS.txt"
fi
chown -R textgen:textgen /opt/textgen

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/textgen.service
[Unit]
Description=TextGen (text-generation-webui portable)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=textgen
Group=textgen
Environment=HOME=/var/lib/textgen
Environment=XDG_CACHE_HOME=/var/cache/textgen
Environment=PYTHONNOUSERSITE=1
Environment=PYTHONUNBUFFERED=1
# Headless server mode: the portable launcher maps --listen to
# `python server.py --portable --api "$@"` and --listen binds 0.0.0.0
# (Gradio UI on upstream default port 7860, API on 5000; --listen-port
# can override). --nowebui is deliberately omitted: it would select
# standalone API mode and skip the browser UI. --share is deliberately
# not enabled - no public tunnel.
ExecStart=/opt/textgen/current/textgen --listen
WorkingDirectory=/opt/textgen/current/app
Restart=on-failure
RestartSec=5
ReadWritePaths=/opt/textgen /var/lib/textgen /var/cache/textgen
CapabilityBoundingSet=
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
PrivateDevices=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now textgen
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
