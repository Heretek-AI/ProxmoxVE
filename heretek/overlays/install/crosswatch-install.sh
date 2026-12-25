#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cenodude/CrossWatch | https://www.crosswatch.app/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no release assets or checksums (Docker images only), so
# the install is pinned to an exact release tag and the commit it must resolve
# to. Updating later re-resolves the newest v* tag the same way.
# Upstream's Dockerfile uses python:3.13-slim with requirements.txt only
# (all wheels; no compiler needed), which is the path followed here.
CROSSWATCH_VERSION="v0.16.4"
CROSSWATCH_COMMIT="b773cc98f4d8ccef632756a00d49e26bf2587239"
export UV_PYTHON_INSTALL_DIR="/opt/uv-python"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git
msg_ok "Installed Dependencies"

msg_info "Setting up Python 3.13"
PYTHON_VERSION="3.13" setup_uv
msg_ok "Set up Python 3.13"

msg_info "Creating CrossWatch User"
if ! id -u crosswatch &>/dev/null; then
  $STD useradd --system --home-dir /opt/crosswatch --shell /usr/sbin/nologin crosswatch
fi
msg_ok "Created CrossWatch User"

msg_info "Cloning CrossWatch ${CROSSWATCH_VERSION}"
$STD git clone --branch "${CROSSWATCH_VERSION}" --depth 1 https://github.com/cenodude/CrossWatch.git /opt/crosswatch
cd /opt/crosswatch || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${CROSSWATCH_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${CROSSWATCH_VERSION} commit ${CROSSWATCH_COMMIT}!"
  exit 1
fi
msg_ok "Cloned CrossWatch ${CROSSWATCH_VERSION}"

msg_info "Installing CrossWatch"
cd /opt/crosswatch || exit
$STD uv venv .venv --python 3.13
$STD uv pip install -r requirements.txt -p /opt/crosswatch/.venv/bin/python
mkdir -p /opt/crosswatch/config
msg_ok "Installed CrossWatch"

get_lxc_ip

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/crosswatch.service
[Unit]
Description=CrossWatch Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=crosswatch
WorkingDirectory=/opt/crosswatch
Environment=CONFIG_BASE=/opt/crosswatch/config
Environment=PYTHONPATH=/opt/crosswatch
Environment=PYTHONUNBUFFERED=1
Environment=WEB_HOST=0.0.0.0
Environment=WEB_PORT=8787
ExecStart=/opt/crosswatch/.venv/bin/python -m crosswatch --host 0.0.0.0 --port 8787
Restart=on-failure
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
$STD chown -R crosswatch:crosswatch /opt/crosswatch
# The updater runs as root in this crosswatch-owned checkout; without
# safe.directory Git refuses it as dubious ownership on every update.
# Add only when absent so other safe.directory entries are preserved
# and reruns do not accumulate duplicates.
if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/crosswatch; then
  git config --system --add safe.directory /opt/crosswatch 2>/dev/null || true
fi
systemctl enable -q --now crosswatch
# Type=simple lets systemctl return before Python is listening, so
# verify the app itself answers (/healthz is upstream's public health
# endpoint) before recording completion.
CROSSWATCH_READY=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 3 --connect-timeout 2 http://127.0.0.1:8787/healthz >/dev/null 2>&1; then
    CROSSWATCH_READY=1
    break
  fi
  sleep 2
done
if [[ "${CROSSWATCH_READY}" != "1" ]]; then
  msg_error "CrossWatch did not answer on http://127.0.0.1:8787/healthz; not writing completion marker!"
  exit 1
fi
# Completion marker for update_script: written only after the pinned
# checkout is installed and the service answers. Updates compare
# against this marker, not the git HEAD alone, so a checkout whose dep
# install then fails is retried instead of being treated as updated.
printf '%s\n' "${CROSSWATCH_VERSION}" >/opt/crosswatch/.installed-version
chown crosswatch:crosswatch /opt/crosswatch/.installed-version 2>/dev/null || true
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
