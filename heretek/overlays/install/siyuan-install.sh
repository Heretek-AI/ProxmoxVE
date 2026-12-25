#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/siyuan-note/siyuan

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
  jq \
  openssl
msg_ok "Installed Dependencies"

# ---------------------------------------------------------------------------
# Release machinery. These functions are embedded verbatim into
# /usr/local/bin/siyuan-update (see below), so they must only rely on
# msg_info/msg_ok/msg_error, which both contexts provide, and on the
# fixed /opt/siyuan layout:
#   /opt/siyuan/versions/<version>-<arch>/   app tree (contents of the
#                                            tarball's resources/ dir:
#                                            kernel/, stage/, appearance/,
#                                            pandoc/, guide/; the Electron
#                                            shell next to it is not deployed)
#   /opt/siyuan/current                      symlink to the active version
#   /opt/siyuan/workspace/                   SiYuan workspace (data)
#   /opt/siyuan/siyuan.env                   access auth code (mode 600)
# ---------------------------------------------------------------------------

# Echoes the upstream asset suffix for this CPU: "linux" (amd64 asset:
# siyuan-<v>-linux.tar.gz) or "linux-arm64".
siyuan_release_arch() {
  case "$(uname -m)" in
  x86_64 | amd64)
    printf 'linux\n'
    ;;
  aarch64 | arm64)
    printf 'linux-arm64\n'
    ;;
  *)
    return 1
    ;;
  esac
}

# Echoes the published SHA-256 digest for a release asset. Versions
# pinned here use the digest from the release SHA256SUMS.txt (verified
# against the GitHub release asset digests); any other version resolves
# the digest from the GitHub release API. Empty output fails closed in
# the caller.
# Args: <version without leading v> <asset name>
siyuan_expected_digest() {
  local version="$1" asset="$2" digest=""
  case "${version}:${asset}" in
  3.9.0:siyuan-3.9.0-linux.tar.gz)
    digest="dc0dcc6137604942661d53d03fc82a085825b54fc7d36f0e3f267e0fecb4bf8c"
    ;;
  3.9.0:siyuan-3.9.0-linux-arm64.tar.gz)
    digest="69263809c1bda092aecbec6b0e82894efedfb0edb8e01b9f85799a892430d27e"
    ;;
  esac
  if [[ -z "$digest" ]]; then
    local release_json
    release_json="$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      "https://api.github.com/repos/siyuan-note/siyuan/releases/tags/v${version}")" || return 1
    digest="$(printf '%s' "$release_json" | jq -r --arg name "$asset" '
      (.assets // [])[] | select(.name == $name) | (.digest // "")
    ' | head -n 1)"
    digest="${digest#sha256:}"
  fi
  printf '%s' "$digest"
}

# Downloads a SiYuan release tarball for this CPU, verifies its SHA-256,
# and stages the kernel resources tree under
# /opt/siyuan/versions/<version>-<arch> WITHOUT touching the running
# service or the current symlink. The caller activates the staged
# version only after this succeeds, so a failed download or checksum
# leaves the previous version running.
# Args: <version without leading v>
siyuan_download_release() {
  local version="$1" archsuffix asset base_url expected workdir dest stagedir
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid SiYuan version: $version"
    return 1
  }
  archsuffix="$(siyuan_release_arch)" || {
    msg_error "Unsupported architecture: $(uname -m)"
    return 1
  }

  asset="siyuan-${version}-${archsuffix}.tar.gz"
  base_url="https://github.com/siyuan-note/siyuan/releases/download/v${version}"
  dest="/opt/siyuan/versions/${version}-${archsuffix}"

  expected="$(siyuan_expected_digest "$version" "$asset")" || {
    msg_error "Could not resolve the published SHA-256 digest for ${asset}"
    return 1
  }
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No published SHA-256 digest for ${asset}; refusing to install"
    return 1
  }

  # Stage on the destination filesystem (/opt/siyuan): the version dir
  # is populated from staging, and a cross-device copy that truncates
  # the destination before writing must never be able to destroy a
  # good install.
  mkdir -p /opt/siyuan/versions
  workdir="$(mktemp -d /opt/siyuan/.stage.XXXXXX)"
  # shellcheck disable=SC2064
  trap "rm -rf '${workdir}'" RETURN

  msg_info "Downloading ${asset}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
    -o "${workdir}/${asset}" "${base_url}/${asset}" || return 1
  msg_ok "Downloaded ${asset}"

  msg_info "Verifying ${asset} against its published SHA-256"
  printf '%s  %s\n' "$expected" "${workdir}/${asset}" | sha256sum -c - || {
    msg_error "SHA256 mismatch for ${asset} - refusing to install"
    return 1
  }
  msg_ok "Verified ${asset}"

  msg_info "Staging SiYuan ${version} (${archsuffix})"
  stagedir="${workdir}/extract"
  mkdir -p "$stagedir"
  tar -xzf "${workdir}/${asset}" -C "$stagedir" --no-same-owner || return 1
  # The tarball ships the Electron desktop app with the headless kernel
  # under resources/. Only resources/ is deployed: the kernel serves
  # the same tree upstream's Docker image serves, and the Electron
  # shell (~280 MB) is unusable in a headless LXC.
  if [[ ! -x "${stagedir}/siyuan-${version}-${archsuffix}/resources/kernel/SiYuan-Kernel" ]]; then
    msg_error "SiYuan-Kernel binary missing from ${asset}; refusing to install"
    return 1
  fi
  rm -rf "$dest"
  mkdir -p "$dest"
  cp -a "${stagedir}/siyuan-${version}-${archsuffix}/resources/." "$dest/" || return 1
  chmod 755 "${dest}/kernel/SiYuan-Kernel"
  printf '%s\n' "$version" >"${dest}/.version"
  msg_ok "Staged SiYuan ${version}"
}

# Points /opt/siyuan/current at a staged version (atomic symlink swap),
# records it in /opt/siyuan/VERSION, and prunes superseded version dirs
# except the one active immediately before the swap (rollback kept).
# Args: <version without leading v>
siyuan_activate_release() {
  local version="$1" archsuffix dest target previous current_target d keep
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid SiYuan version: $version"
    return 1
  }
  archsuffix="$(siyuan_release_arch)" || {
    msg_error "Unsupported architecture: $(uname -m)"
    return 1
  }
  dest="/opt/siyuan/versions/${version}-${archsuffix}"
  [[ -x "${dest}/kernel/SiYuan-Kernel" ]] || {
    msg_error "Staged SiYuan ${version} not found at ${dest}"
    return 1
  }

  previous=""
  if [[ -L /opt/siyuan/current ]]; then
    current_target="$(readlink /opt/siyuan/current)"
    if [[ "$current_target" != "versions/${version}-${archsuffix}" ]]; then
      previous="$current_target"
    fi
  fi

  target="versions/${version}-${archsuffix}"
  ln -sfn "$target" /opt/siyuan/.current.new
  mv -Tf /opt/siyuan/.current.new /opt/siyuan/current
  printf '%s\n' "$version" >"${dest}/.version"
  printf '%s\n' "$version" >/opt/siyuan/VERSION

  # Prune older staged versions, keeping the rollback target.
  keep="$(readlink -f /opt/siyuan/current)"
  for d in /opt/siyuan/versions/*; do
    [[ -d "$d" ]] || continue
    [[ "$d" == "$keep" ]] && continue
    if [[ -n "$previous" && "/opt/siyuan/${previous}" == "$d" ]]; then
      continue
    fi
    rm -rf "$d"
  done
  msg_ok "Activated SiYuan ${version}"
}

msg_info "Creating SiYuan User"
if ! id -u siyuan >/dev/null 2>&1; then
  $STD adduser --system siyuan --group --home /opt/siyuan --no-create-home
fi
msg_ok "Created SiYuan User"

msg_info "Creating SiYuan Directories"
mkdir -p /opt/siyuan/versions /opt/siyuan/workspace
chown siyuan:siyuan /opt/siyuan/workspace
chmod 750 /opt/siyuan/workspace
chmod 755 /opt/siyuan /opt/siyuan/versions
msg_ok "Created SiYuan Directories"

msg_info "Installing SiYuan 3.9.0"
siyuan_download_release 3.9.0
siyuan_activate_release 3.9.0
msg_ok "Installed SiYuan 3.9.0"

# The access auth code is the lock-screen password for the web UI.
# Generate a per-install code into a mode-600 env file; the kernel
# reads SIYUAN_ACCESS_AUTH_CODE when no --accessAuthCode flag is given.
# Never overwrite an existing file (rotating the code is an operator
# action: edit the file, then restart the service).
msg_info "Generating SiYuan Access Auth Code"
if [[ ! -f /opt/siyuan/siyuan.env ]]; then
  access_code="$(openssl rand -hex 24)"
  [[ "$access_code" =~ ^[0-9a-f]{48}$ ]] || {
    msg_error "Failed to generate access auth code"
    exit 1
  }
  (
    umask 077
    printf 'SIYUAN_ACCESS_AUTH_CODE=%s\n' "$access_code" >/opt/siyuan/siyuan.env
  )
  chown siyuan:siyuan /opt/siyuan/siyuan.env
  chmod 600 /opt/siyuan/siyuan.env
fi
msg_ok "Generated SiYuan Access Auth Code"

# /usr/bin/update calls this: resolves the latest stable release,
# downloads and verifies it BEFORE stopping the service, swaps the
# versioned app directory, and restarts. Workspace and the access
# auth code env file are left untouched.
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
HDR
  declare -f siyuan_release_arch siyuan_expected_digest siyuan_download_release siyuan_activate_release
  cat <<'MAIN'
CURRENT="$(cat /opt/siyuan/VERSION 2>/dev/null || true)"
LATEST_TAG="$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
  https://api.github.com/repos/siyuan-note/siyuan/releases/latest | jq -r '.tag_name')"
[[ -n "$LATEST_TAG" && "$LATEST_TAG" != "null" ]] || { msg_error "Could not read the latest SiYuan release"; exit 1; }
[[ "$LATEST_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { msg_error "Unexpected SiYuan release tag: ${LATEST_TAG}"; exit 1; }
LATEST="${LATEST_TAG#v}"
if [[ "$CURRENT" == "$LATEST" ]]; then
  msg_ok "SiYuan ${LATEST} already installed; nothing to do."
  exit 0
fi
mkdir -p /opt/siyuan/versions
# Download + verify + stage BEFORE stopping the service: a failed
# download or checksum leaves the running version untouched.
siyuan_download_release "$LATEST"
systemctl stop siyuan 2>/dev/null || true
# Belt and braces: if the swap itself fails, restart the old version.
trap 'systemctl start siyuan 2>/dev/null || true' ERR
siyuan_activate_release "$LATEST"
trap - ERR
systemctl start siyuan
msg_ok "SiYuan ${LATEST} installed"
MAIN
} >/usr/local/bin/siyuan-update
chmod +x /usr/local/bin/siyuan-update
msg_ok "Created SiYuan Updater"

msg_info "Creating SiYuan Service"
cat <<'EOF' >/etc/systemd/system/siyuan.service
[Unit]
Description=SiYuan personal knowledge base server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=siyuan
Group=siyuan
EnvironmentFile=/opt/siyuan/siyuan.env
Environment=HOME=/opt/siyuan
WorkingDirectory=/opt/siyuan/current
ExecStart=/opt/siyuan/current/kernel/SiYuan-Kernel serve --workspace=/opt/siyuan/workspace --port=6806 --wd=/opt/siyuan/current
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
LockPersonality=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
ReadWritePaths=/opt/siyuan/workspace

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q siyuan
msg_ok "Created SiYuan Service"

msg_info "Starting SiYuan Service"
systemctl start siyuan
msg_info "Waiting for SiYuan HTTP server"
api_ready=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 http://127.0.0.1:6806/api/system/version >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 2
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "SiYuan HTTP server did not become ready on port 6806 (check: journalctl -u siyuan -n 50)"
  exit 1
fi
msg_ok "Started SiYuan Service"

motd_ssh
customize
cleanup_lxc
