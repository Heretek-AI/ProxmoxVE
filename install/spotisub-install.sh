#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/blastbeng/spotisub

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

SPOTISUB_VERSION="${var_spotisub_version:-latest}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  gcc \
  g++ \
  libffi-dev \
  ffmpeg
msg_ok "Installed Dependencies"

PYTHON_VERSION="3.12" setup_uv

msg_info "Creating Spotisub Deployer"
cat <<'DEPLOY_EOF' >/usr/local/bin/spotisub-deploy
#!/usr/bin/env bash
# Downloads the blastbeng/spotisub source tarball for a release tag,
# records its SHA-256, stages the application under /opt/spotisub.next
# with a fresh virtualenv, and atomically swaps it into /opt/spotisub. The
# previous installation is kept at /opt/spotisub.previous for manual
# rollback. Operator configuration (/etc/spotisub/spotisub.env) and
# the cache directory (/var/lib/spotisub/cache) are never rewritten.
# Usage: spotisub-deploy [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/blastbeng/spotisub/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Spotisub release tag: ${tag}" >&2
  exit 1
}

dl_dir="$(mktemp -d)"
cleanup() { rm -rf "${dl_dir}"; }
trap cleanup EXIT

tarball="${dl_dir}/spotisub-${tag}.tar.gz"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  "https://github.com/blastbeng/spotisub/archive/refs/tags/${tag}.tar.gz" -o "${tarball}"

# The GitHub API does not publish a digest for source tarballs, so
# verification falls back to a strict tag shape plus an HTTPS download
# and a recorded checksum of what was fetched.
actual_sha="$(sha256sum "${tarball}" | awk '{print $1}')"
printf 'Deploying spotisub %s (tarball sha256 %s)\n' "${tag}" "${actual_sha}" >&2

stage="$(mktemp -d /opt/.spotisub-stage.XXXXXX)"
trap 'rm -rf "${stage}" "${dl_dir}"' EXIT
tar -xzf "${tarball}" -C "${stage}" --strip-components=1

if [[ ! -f "${stage}/requirements.txt" || ! -f "${stage}/config_gunicorn.py" ]]; then
  echo "ERROR: Spotisub source archive is missing requirements.txt or config_gunicorn.py" >&2
  exit 1
fi

# The venv must live inside the staged tree (not beside it) so the
# atomic rename carries one self-contained unit into /opt/spotisub.
uv venv --python 3.12 "${stage}/.venv"
uv pip install --python "${stage}/.venv/bin/python" pip
uv pip install --python "${stage}/.venv/bin/python" -r "${stage}/requirements.txt"

rm -rf /opt/spotisub.next.new
mv "${stage}" /opt/spotisub.next.new
if [[ -d /opt/spotisub ]]; then
  rm -rf /opt/spotisub.previous
  mv /opt/spotisub /opt/spotisub.previous
fi
mv /opt/spotisub.next.new /opt/spotisub
printf '%s\n' "${tag}" >/opt/spotisub/VERSION
chmod 0755 /opt/spotisub/.venv/bin/gunicorn 2>/dev/null || true
printf 'spotisub %s deployed\n' "${tag}"
DEPLOY_EOF
chmod 0755 /usr/local/bin/spotisub-deploy
msg_ok "Created Spotisub Deployer"

msg_info "Installing Spotisub ${SPOTISUB_VERSION} (Patience)"
$STD /usr/local/bin/spotisub-deploy "${SPOTISUB_VERSION}"
msg_ok "Installed Spotisub"

msg_info "Configuring Spotisub"
$STD useradd --system --home-dir /var/lib/spotisub --shell /usr/sbin/nologin spotisub 2>/dev/null || true
install -d -m 0755 /etc/spotisub
install -d -m 0750 -o spotisub -g spotisub /var/lib/spotisub/cache
cat <<'EOF' >/etc/spotisub/spotisub.env
# Spotisub configuration — fill in the Spotify app and Subsonic server
# credentials, matching https://blastbeng.github.io/spotisub/
# SPOTIPY_CLIENT_ID=your-client-id
# SPOTIPY_CLIENT_SECRET=your-client-secret
# SPOTIPY_REDIRECT_URI=http://127.0.0.1:5183/callback
# SUBSONIC_API_HOST=http://192.168.1.10
# SUBSONIC_API_PORT=4533
# SUBSONIC_API_USER=your-subsonic-user
# SUBSONIC_API_PASS=your-subsonic-password
CACHE_DIR=/var/lib/spotisub/cache
EOF
chmod 0600 /etc/spotisub/spotisub.env
msg_ok "Configured Spotisub"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/spotisub.service
[Unit]
Description=Spotisub (Spotify playlist sync to Subsonic)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=spotisub
WorkingDirectory=/opt/spotisub
EnvironmentFile=/etc/spotisub/spotisub.env
ExecStartPre=/usr/bin/install -d -m 0750 -o spotisub -g spotisub /var/lib/spotisub/cache
ExecStart=/opt/spotisub/.venv/bin/gunicorn -k eventlet -b 0.0.0.0:5183 -c config_gunicorn.py spotisub:spotisub
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
$STD systemctl enable --now spotisub
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
