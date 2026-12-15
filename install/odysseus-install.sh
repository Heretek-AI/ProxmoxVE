#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/odysseus-dev/odysseus

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Odysseus settings. All values can be preset for unattended installs.
#   var_odysseus_branch   Upstream git branch to clone/track (default:
#                         main, upstream's curated branch; dev is
#                         upstream's rolling development branch). The ct
#                         script exports it; updates track the same name.
#   ODYSSEUS_ADMIN_USER   First admin username (default: admin). Only
#                         used when generating a new .env; upstream
#                         lowercases it and rejects reserved names.
#   ODYSSEUS_ADMIN_PASSWORD
#                         Pre-seeded first admin password. When unset, a
#                         random one is generated into the mode-600 .env.
# Native install path (upstream website/setup.md, "Native Linux"):
# git clone, a Python 3.12 venv (uv; upstream requires Python 3.11.5+,
# and its Debian 12 note prescribes `uv venv --python 3.12`), pip
# install from requirements.txt, `python setup.py`, then uvicorn
# app:app on port 7000. tmux is required by Odysseus Cookbook for
# background model downloads/serves; build-essential mirrors the
# upstream image's build fallback for any sdist-only dependency.
APP_DIR="/opt/odysseus"
ENV_FILE="${APP_DIR}/.env"
ODYSSEUS_PORT="7000"
ODYSSEUS_BRANCH="${var_odysseus_branch:-main}"
ODYSSEUS_ADMIN_USER="${ODYSSEUS_ADMIN_USER:-admin}"

[[ "$ODYSSEUS_BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$ODYSSEUS_BRANCH" != *".."* ]] || {
  msg_error "Invalid var_odysseus_branch value: ${ODYSSEUS_BRANCH}"
  exit 1
}
[[ "$ODYSSEUS_ADMIN_USER" =~ ^[A-Za-z0-9._-]+$ ]] || {
  msg_error "Invalid ODYSSEUS_ADMIN_USER value: ${ODYSSEUS_ADMIN_USER}"
  exit 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  python3 \
  python3-venv \
  tmux
msg_ok "Installed Dependencies"

msg_info "Creating Odysseus User"
if ! id -u odysseus >/dev/null 2>&1; then
  $STD adduser --system odysseus --group --home "${APP_DIR}" --no-create-home --shell /usr/sbin/nologin
fi
mkdir -p "${APP_DIR}"
chown odysseus:odysseus "${APP_DIR}"
chmod 755 "${APP_DIR}"
msg_ok "Created Odysseus User"

# uv provides the Python 3.12 interpreter/venv exactly as upstream's
# setup guide prescribes for older system Pythons. UV_PYTHON_INSTALL_DIR
# is pinned to a system directory so the odysseus service user (not
# root) can use the interpreter setup_uv installs; the update path in
# ct/odysseus.sh passes the same variables.
UV_PYTHON_INSTALL_DIR="/usr/local/lib/uv/python" PYTHON_VERSION="3.12" setup_uv

msg_info "Installing Odysseus (${ODYSSEUS_BRANCH})"
if [[ ! -d "${APP_DIR}/.git" ]]; then
  runuser -u odysseus -- env HOME="${APP_DIR}" \
    git clone --branch "${ODYSSEUS_BRANCH}" \
    https://github.com/odysseus-dev/odysseus.git "${APP_DIR}" || {
      msg_error "Failed to clone Odysseus"
      exit 1
    }
fi
msg_ok "Installed Odysseus Sources"

msg_info "Creating Python Virtual Environment"
if [[ ! -x "${APP_DIR}/venv/bin/python" ]]; then
  runuser -u odysseus -- env HOME="${APP_DIR}" UV_CACHE_DIR="${APP_DIR}/.cache/uv" \
    UV_PYTHON_INSTALL_DIR="/usr/local/lib/uv/python" \
    uv venv --clear --python 3.12 "${APP_DIR}/venv" || {
      msg_error "Failed to create the Odysseus virtual environment"
      exit 1
    }
fi
msg_ok "Created Python Virtual Environment"

msg_info "Installing Python Dependencies"
runuser -u odysseus -- env HOME="${APP_DIR}" UV_CACHE_DIR="${APP_DIR}/.cache/uv" \
  UV_PYTHON_INSTALL_DIR="/usr/local/lib/uv/python" \
  uv pip install --python "${APP_DIR}/venv/bin/python" \
  -r "${APP_DIR}/requirements.txt" || {
    msg_error "Failed to install Odysseus dependencies"
    exit 1
  }
msg_ok "Installed Python Dependencies"

# Deployment-level configuration. The generated admin password lives
# only in this mode-600 file (never in this repository); the values
# below are the upstream deployment defaults that matter for a
# network-accessible install (upstream website/setup.md security
# notes): authentication stays on and the loopback bypass stays off,
# even though the service binds 0.0.0.0 inside its own LXC. Model
# providers, API keys and search endpoints are configured in the
# Odysseus Settings UI afterwards. Never overwrite an existing file:
# rotating the admin password is an operator action done in Settings
# (upstream setup.py skips account creation when data/auth.json
# already exists, so editing this file and re-running setup does not
# change the password).
msg_info "Generating Odysseus Configuration"
if [[ ! -f "${ENV_FILE}" ]]; then
  admin_password="${ODYSSEUS_ADMIN_PASSWORD:-}"
  if [[ -z "${admin_password}" ]]; then
    admin_password="$(openssl rand -hex 24)"
  fi
  [[ "${admin_password}" =~ ^[A-Za-z0-9._-]+$ ]] && [[ ${#admin_password} -ge 8 ]] || {
    msg_error "ODYSSEUS_ADMIN_PASSWORD must be at least 8 characters and use a safe character set"
    exit 1
  }
  (
    umask 077
    cat <<EOF >"${ENV_FILE}"
# Odysseus deployment configuration, generated at install.
# First admin login: user ODYSSEUS_ADMIN_USER, password
# ODYSSEUS_ADMIN_PASSWORD below (change it in Settings after login).
AUTH_ENABLED=true
LOCALHOST_BYPASS=false
ODYSSEUS_ADMIN_USER=${ODYSSEUS_ADMIN_USER}
ODYSSEUS_ADMIN_PASSWORD=${admin_password}
DATABASE_URL=sqlite:///./data/app.db
EOF
  )
  chown odysseus:odysseus "${ENV_FILE}"
  chmod 600 "${ENV_FILE}"
fi
msg_ok "Generated Odysseus Configuration"

msg_info "Running Odysseus Setup"
(cd "${APP_DIR}" && umask 077 && runuser -u odysseus -- env HOME="${APP_DIR}" \
  ./venv/bin/python setup.py </dev/null) || {
    msg_error "Odysseus setup failed"
    exit 1
  }
# setup.py exits 0 even when admin creation fails, so verify the
# artifacts the service cannot start meaningfully without.
if [[ ! -f "${APP_DIR}/data/auth.json" ]]; then
  msg_error "Odysseus setup did not create the admin account (${APP_DIR}/data/auth.json missing) - check journal output above and re-run the installer"
  exit 1
fi
msg_ok "Ran Odysseus Setup"

msg_info "Creating Odysseus Service"
cat <<EOF >/etc/systemd/system/odysseus.service
[Unit]
Description=Odysseus self-hosted AI workspace
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=odysseus
Group=odysseus
EnvironmentFile=${ENV_FILE}
Environment=HOME=${APP_DIR}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/venv/bin/python -m uvicorn app:app --host 0.0.0.0 --port ${ODYSSEUS_PORT}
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
ReadWritePaths=${APP_DIR}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q odysseus
msg_ok "Created Odysseus Service"

msg_info "Starting Odysseus Service"
systemctl start odysseus
msg_info "Waiting for Odysseus HTTP server"
api_ready=0
for _ in $(seq 1 60); do
  if curl -fsS --max-time 5 "http://127.0.0.1:${ODYSSEUS_PORT}/api/auth/status" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 2
done
if [[ "${api_ready}" != "1" ]]; then
  msg_error "Odysseus HTTP server did not become ready on port ${ODYSSEUS_PORT} (check: journalctl -u odysseus -n 50)"
  exit 1
fi
msg_ok "Started Odysseus Service"

motd_ssh
customize
cleanup_lxc
