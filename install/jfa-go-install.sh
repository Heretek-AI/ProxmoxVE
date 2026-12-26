#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hrfee/jfa-go

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (misc/build.func fetches misc/install.func and exports its
# contents), like every other install/*-install.sh; the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
readonly CURL_HTTPS_PROTO="=https"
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

msg_info "Creating jfa-go User"
if ! id jfa-go &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin jfa-go
fi
msg_ok "Created jfa-go User"

msg_info "Installing jfa-go"
mkdir -p /opt/jfa-go

asset_suffix=
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) asset_suffix="x86_64" ;;
arm64 | aarch64) asset_suffix="arm64" ;;
armhf | armv7l | armel) asset_suffix="arm" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

# Resolve the upstream release (latest by default; override with JFA_GO_VERSION, e.g. 0.6.0).
jfa_go_version="${JFA_GO_VERSION:-}"
jfa_go_version="${jfa_go_version#v}"
if [[ -z "$jfa_go_version" ]]; then
  # Capture the full API body before parsing: piping curl straight into
  # grep -m1 lets grep exit after the first match while curl is still
  # writing, so curl fails with exit 23 (write error) under pipefail.
  # Parse with jq (installed above): grep|sed on the raw body is also
  # wrong on compact one-line JSON, where a greedy sed captures the
  # last quoted string on the line (observed: "mentions_count")
  # instead of tag_name. Fall back to the /releases/latest redirect
  # Location header when the API call yields no usable tag.
  jfa_go_empty=""
  jfa_go_release="$jfa_go_empty"
  if ! jfa_go_release="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://api.github.com/repos/hrfee/jfa-go/releases/latest 2>/dev/null)"; then
    jfa_go_release="$jfa_go_empty"
  fi
  jfa_go_version="$(printf '%s' "$jfa_go_release" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  jfa_go_version="${jfa_go_version#v}"
  if [[ -z "$jfa_go_version" ]] && ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    jfa_go_version="$(curl -fsSI --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://github.com/hrfee/jfa-go/releases/latest 2>/dev/null | grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
    jfa_go_version="${jfa_go_version#v}"
  fi
fi
if ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Could not resolve a valid jfa-go version (got: '${jfa_go_version}')"
  exit 1
fi
release_base="https://github.com/hrfee/jfa-go/releases/download/v${jfa_go_version}"
asset_zip="jfa-go_${jfa_go_version}_Linux_${asset_suffix}.zip"

# Upstream publishes checksums.txt with every release; verify the zip against
# it before extracting anything, and refuse to install on any mismatch.
jfa_go_tmp="$(mktemp -d)" || {
  msg_error "Failed to create staging directory for jfa-go install"
  exit 1
}
trap 'rm -rf "${jfa_go_tmp:-}"' EXIT

msg_info "Downloading jfa-go ${jfa_go_version}"
curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${release_base}/${asset_zip}" \
  -o "${jfa_go_tmp}/${asset_zip}" || {
    msg_error "Failed to download ${asset_zip}"
    exit 1
  }
curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${release_base}/checksums.txt" \
  -o "${jfa_go_tmp}/checksums.txt" || {
    msg_error "Failed to download checksums.txt"
    exit 1
  }
grep -E "[[:space:]][*]?${asset_zip}\$" "${jfa_go_tmp}/checksums.txt" >"${jfa_go_tmp}/expected.sha256" || true
if [[ ! -s "${jfa_go_tmp}/expected.sha256" ]]; then
  msg_error "No checksum entry found for ${asset_zip} in upstream checksums.txt"
  exit 1
fi
(cd "${jfa_go_tmp}" && sha256sum -c "expected.sha256" >/dev/null) || {
  msg_error "SHA256 verification failed for ${asset_zip}; refusing to install"
  exit 1
}
msg_ok "Verified jfa-go package checksum"

mkdir -p "${jfa_go_tmp}/extract"
unzip -q -o "${jfa_go_tmp}/${asset_zip}" -d "${jfa_go_tmp}/extract" || {
  msg_error "Failed to extract ${asset_zip}"
  exit 1
}
if [[ ! -x "${jfa_go_tmp}/extract/jfa-go" ]]; then
  msg_error "No jfa-go binary found in ${asset_zip}; refusing to install"
  exit 1
fi
# jfa-go has no --version flag (it exits 2 and prints usage); -help exits 0.
if ! "${jfa_go_tmp}/extract/jfa-go" -help >/dev/null 2>&1; then
  msg_error "Downloaded jfa-go binary does not run on this system"
  exit 1
fi

install -m 0755 "${jfa_go_tmp}/extract/jfa-go" /opt/jfa-go/jfa-go
ln -sf /opt/jfa-go/jfa-go /usr/local/bin/jfa-go
printf '%s\n' "${jfa_go_version}" >"$HOME/.jfa-go"
msg_ok "Installed jfa-go ${jfa_go_version}"

msg_info "Creating Configuration"
# jfa-go generates the full default config.ini on first start (data dir =
# /opt/jfa-go, see the -data/-config flags in the systemd unit). Seed only
# first_run and the self-updater disable here: without first_run=true the
# binary blocks on Jellyfin-auth retries before serving the setup wizard,
# and updates must stay managed by the ProxmoxVE core (/usr/bin/update),
# which tracks the installed version in ~/.jfa-go itself.
if [[ ! -f /opt/jfa-go/config.ini ]]; then
  cat <<'EOF' >/opt/jfa-go/config.ini
; jfa-go configuration. Complete the setup wizard in your browser, then edit
; settings there or in this file (restart the service after manual edits):
;   systemctl restart jfa-go
first_run = true

[updates]
; Enable/disable updating notifications and downloading/applying updates.
; Keep this false: updates are managed by /usr/bin/update (ProxmoxVE core).
enabled = false
EOF
fi
msg_ok "Created Configuration"

msg_info "Setting Permissions"
chown -R jfa-go:jfa-go /opt/jfa-go
chown root:jfa-go /opt/jfa-go/jfa-go
chmod 750 /opt/jfa-go
chmod 755 /opt/jfa-go/jfa-go
# config.ini holds the Jellyfin admin credentials entered in the wizard.
chmod 640 /opt/jfa-go/config.ini
msg_ok "Set Permissions"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/jfa-go.service
[Unit]
Description=jfa-go (Jellyfin user management and invite portal)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=jfa-go
Group=jfa-go
ExecStart=/opt/jfa-go/jfa-go -data /opt/jfa-go -config /opt/jfa-go/config.ini -host 0.0.0.0 -port 8056
WorkingDirectory=/opt/jfa-go
Restart=on-failure
RestartSec=5
TimeoutStopSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/opt/jfa-go

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now jfa-go
if ! systemctl is-active --quiet jfa-go; then
  msg_error "jfa-go failed to start; check: journalctl -u jfa-go"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
