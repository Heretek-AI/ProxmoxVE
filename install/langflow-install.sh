#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/langflow-ai/langflow | Docs: https://docs.langflow.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libffi-dev \
  openssl \
  python3-dev
msg_ok "Installed Dependencies"

msg_info "Setting Up Python with uv"
# Keep the uv-managed interpreter out of /root (mode 700 on Debian): the
# venvs live under /opt/langflow and their pyvenv.cfg/python symlinks
# point at the interpreter, but the langflow service user cannot traverse
# /root to reach it, so the service would fail to start. /opt/uv-python
# is world-traversable like the venvs themselves.
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-/opt/uv-python}"
PYTHON_VERSION="3.12" setup_uv
msg_ok "Set Up Python with uv"

msg_info "Creating Langflow Updater"
cat <<'EOF' >/usr/local/bin/langflow-update
#!/usr/bin/env bash
# Upgrades the Langflow PyPI package inside the existing venv at
# /opt/langflow/.venv (the same package the install script installs), then
# restarts the service. The env file (/etc/langflow/langflow.env, holding
# LANGFLOW_SUPERUSER_PASSWORD and LANGFLOW_SECRET_KEY) and the data under
# /var/lib/langflow (SQLite database, config, uploads) are preserved across
# the upgrade.
# Usage: langflow-update [latest | X.Y.Z]
set -euo pipefail

# The uv-managed interpreter must stay reachable by the langflow user: if
# it lives under /root (uv's default when setup_uv ran as root on a
# container without UV_PYTHON_INSTALL_DIR), the service cannot traverse
# /root (mode 700) to reach /opt/langflow/.venv. Point uv at the shared
# install dir install-time provisioning uses (no-op if python is already
# resolved inside the venv).
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-/opt/uv-python}"

# Serialize standalone updater invocations before any state checks: two
# concurrent runs could stage environments, interleave the venv swap and
# deploy the wrong requested environment. Hold the lock on fd 9 through
# staging, deployment, the service restart and cleanup; the EXIT trap
# releases it implicitly at process exit.
exec 9>/var/lock/langflow-update.lock
if ! flock -n 9; then
  echo "ERROR: another langflow-update is already running" >&2
  exit 1
fi

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  package_spec="langflow"
else
  version="${requested#v}"
  [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "ERROR: invalid Langflow version: ${requested} (expected latest or X.Y.Z)" >&2
    exit 1
  }
  package_spec="langflow==${version}"
fi

[[ -x /opt/langflow/.venv/bin/python ]] || {
  echo "ERROR: Langflow venv not found at /opt/langflow/.venv; refusing to continue" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
stopped_service=""
backup_venv="${tmpdir}/.venv-backup"
backup_moved=false
deployed=false

# Deployment state for the EXIT handler. Once the live venv has been moved
# into the backup, every failure below (a failed deployment move, a failed
# service start, or the health-check rollback) must restore that backup
# BEFORE cleanup deletes tmpdir -- otherwise the previous environment is
# destroyed and retrying `systemctl start` cannot bring it back. The
# backup is only deleted with tmpdir after deployment has succeeded.
cleanup_updater() {
  local status=$?
  if [[ "${deployed}" != true && "${backup_moved}" == true ]]; then
    systemctl stop langflow 2>/dev/null || true
    rm -rf /opt/langflow/.venv
    if [[ -d "${backup_venv}" ]]; then
      if mv "${backup_venv}" /opt/langflow/.venv; then
        backup_moved=false
        if id langflow >/dev/null 2>&1; then
          chown -R langflow:langflow /opt/langflow/.venv 2>/dev/null || true
        fi
      else
        echo "ERROR: failed to restore the previous Langflow venv from ${backup_venv}; manual recovery required" >&2
        status=1
      fi
    fi
  fi
  if [[ -n "${stopped_service}" ]]; then
    systemctl start langflow 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
  exit "${status}"
}
trap cleanup_updater EXIT

if systemctl is-active --quiet langflow 2>/dev/null; then
  stopped_service="langflow"
  systemctl stop langflow
fi

# Install into a staging venv first so a failed upgrade never leaves the
# live venv half-upgraded: build a throwaway venv, verify its langflow
# entry point runs, then swap it into place. The live /opt/langflow/.venv
# is only replaced after the staging build succeeds.
# --relocatable: plain uv console scripts embed the staging venv's
# absolute interpreter path, so moving the staging venv into place would
# leave them pointing at the (soon deleted) staging directory and every
# deployed entry point would exit 127. Relocatable scripts resolve their
# interpreter relative to their own location and survive the move.
staging_venv="${tmpdir}/.venv"
uv venv --relocatable --python 3.12 "${staging_venv}" >/dev/null
uv pip install --python "${staging_venv}/bin/python" "${package_spec}"
[[ -x "${staging_venv}/bin/langflow" ]] || {
  echo "ERROR: staged Langflow venv has no langflow entry point; refusing to deploy" >&2
  exit 1
}
"${staging_venv}/bin/langflow" --help >/dev/null 2>&1 || {
  echo "ERROR: staged Langflow CLI failed its --help check; refusing to deploy" >&2
  exit 1
}

if [[ -d /opt/langflow/.venv ]]; then
  mv /opt/langflow/.venv "${backup_venv}"
  backup_moved=true
fi
mv "${staging_venv}" /opt/langflow/.venv
if id langflow >/dev/null 2>&1; then
  chown -R langflow:langflow /opt/langflow/.venv 2>/dev/null || true
fi

# Validate the environment at its deployed path: this catches a
# non-relocatable entry point (127) that the staging check cannot see.
"/opt/langflow/.venv/bin/langflow" --help >/dev/null 2>&1 || {
  echo "ERROR: deployed Langflow CLI failed its --help check; rolling back" >&2
  exit 1
}

# Publish the version record only after the candidate has been accepted:
# a failed start/health check below rolls the environment back to the
# previous version, and /opt/langflow/version must keep naming that
# version rather than the rejected candidate.
record_version() {
  local v
  v="$(/opt/langflow/.venv/bin/langflow --version 2>/dev/null || true)"
  if [[ -n "${v}" ]]; then
    printf '%s\n' "${v}" >/opt/langflow/version 2>/dev/null || true
  fi
}

if [[ -n "${stopped_service}" ]]; then
  systemctl start langflow
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 5 http://127.0.0.1:7860/health_check >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
  if ! curl -fsS --max-time 5 http://127.0.0.1:7860/health_check >/dev/null 2>&1; then
    echo "ERROR: Langflow did not become healthy after upgrade; rolling back the code venv" >&2
    exit 1
  fi
  deployed=true
  record_version
  stopped_service=""
else
  deployed=true
  record_version
fi
installed_version="$(cat /opt/langflow/version 2>/dev/null || true)"
echo "Installed Langflow ${installed_version:-${package_spec}}"
EOF
chmod +x /usr/local/bin/langflow-update
msg_ok "Created Langflow Updater"

msg_info "Setting Up Langflow User and Directories"
id langflow >/dev/null 2>&1 || $STD useradd --system --user-group --home-dir /var/lib/langflow --shell /usr/sbin/nologin langflow
mkdir -p /opt/langflow /var/lib/langflow /etc/langflow
chown -R langflow:langflow /var/lib/langflow
msg_ok "Set Up Langflow User and Directories"

msg_info "Creating Langflow Environment"
# Langflow 1.13+ disables automatic login in release packages: a superuser
# password must be set before first start, and LANGFLOW_SECRET_KEY encrypts
# stored component credentials. Both are generated once here (never the
# legacy 'langflow' password, which Langflow refuses) and never regenerated
# by updates, because changing the secret key would orphan every credential
# Langflow has stored. This file is the only place the generated superuser
# password is written; it is never printed to the console or logs.
# Usage: read LANGFLOW_SUPERUSER_PASSWORD from here to sign in as
# 'langflow', then change it in the UI. Add provider keys (OPENAI_API_KEY,
# ANTHROPIC_API_KEY, ...) here too, then restart the service.
if [[ ! -f /etc/langflow/langflow.env ]]; then
  langflow_superuser_password="$(openssl rand -base64 24 | tr -d '\n')"
  langflow_secret_key="$(openssl rand -base64 32 | tr -d '\n')"
  (
    umask 077
    cat >/etc/langflow/langflow.env <<EOF
# Langflow secrets and configuration. This file is loaded by the langflow
# systemd service (EnvironmentFile) and must stay root-only (mode 600): it
# holds the superuser password and the encryption secret key. Never commit
# a copy of it anywhere.
LANGFLOW_AUTO_LOGIN=false
LANGFLOW_SUPERUSER=langflow
LANGFLOW_SUPERUSER_PASSWORD=${langflow_superuser_password}
LANGFLOW_SECRET_KEY=${langflow_secret_key}
LANGFLOW_HOST=0.0.0.0
LANGFLOW_PORT=7860
LANGFLOW_CONFIG_DIR=/var/lib/langflow
LANGFLOW_DATABASE_URL=sqlite:////var/lib/langflow/langflow.db
LANGFLOW_KNOWLEDGE_BASES_DIR=/var/lib/langflow/knowledge_bases
# Provider API keys referenced by Langflow components (also manageable in
# the UI under Settings > Variables). Fill in the providers you use, then
# restart: systemctl restart langflow
OPENAI_API_KEY=
ANTHROPIC_API_KEY=
EOF
  )
  chown root:root /etc/langflow/langflow.env
  chmod 600 /etc/langflow/langflow.env
fi
msg_ok "Created Langflow Environment"

msg_info "Creating Langflow Service"
cat <<'EOF' >/etc/systemd/system/langflow.service
[Unit]
Description=Langflow (visual agent/flow builder)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=langflow
Group=langflow
WorkingDirectory=/var/lib/langflow
EnvironmentFile=/etc/langflow/langflow.env
ExecStart=/opt/langflow/.venv/bin/langflow run --host 0.0.0.0 --port 7860
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/lib/langflow

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Langflow Service"

msg_info "Installing Langflow"
mkdir -p /opt/langflow
$STD uv venv --python 3.12 /opt/langflow/.venv
$STD uv pip install --python /opt/langflow/.venv/bin/python "langflow==1.14.0"
LANGFLOW_VERSION="$(/opt/langflow/.venv/bin/langflow --version 2>/dev/null || echo '1.14.0')"
printf '%s\n' "${LANGFLOW_VERSION}" >/opt/langflow/version
if id langflow >/dev/null 2>&1; then
  chown -R langflow:langflow /opt/langflow/.venv /opt/langflow/version 2>/dev/null || true
fi
msg_ok "Installed Langflow"

msg_info "Enabling Langflow Service"
$STD systemctl daemon-reload
$STD systemctl enable -q --now langflow
for _ in $(seq 1 45); do
  if curl -fsS --max-time 5 http://127.0.0.1:7860/health_check >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
if ! curl -fsS --max-time 5 http://127.0.0.1:7860/health_check >/dev/null 2>&1; then
  msg_error "Langflow failed its health check; check: journalctl -u langflow"
  exit 1
fi
msg_ok "Started Langflow Service"

motd_ssh
customize
cleanup_lxc
