#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/maximhq/bifrost | Docs: https://docs.getbifrost.ai/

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

msg_info "Creating Bifrost Updater"
cat <<'EOF' >/usr/local/bin/bifrost-update
#!/usr/bin/env bash
# Downloads the official Bifrost release binary (bifrost-http for
# linux/amd64 or linux/arm64 from downloads.getmaxim.ai — the same binary
# server upstream's npx wrapper and Docker image distribute), verifies its
# SHA-256 against the published .sha256 sidecar, and swaps it into
# /opt/bifrost/bifrost-http. The env file (/etc/bifrost/bifrost.env) and the
# data under /var/lib/bifrost (config.json, config.db, logs.db) are preserved
# across the swap.
# Usage: bifrost-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag=""
else
  tag="v${requested#v}"
fi
[[ "${tag}" == "latest" ]] && tag=""

case "$(uname -m)" in
x86_64 | amd64) bifrost_arch="amd64" ;;
aarch64 | arm64) bifrost_arch="arm64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m); refusing to continue" >&2
  exit 1
  ;;
esac

# The version name comes from upstream's latest-release endpoint (the same
# one the npx wrapper queries); a pinned version skips that lookup.
if [[ -z "${tag}" ]]; then
  latest_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 60 https://getbifrost.ai/latest-release 2>/dev/null || true)"
  if [[ -n "${latest_json}" ]]; then
    tag="$(printf '%s' "${latest_json}" | jq -r '.name // empty' 2>/dev/null || true)"
  fi
fi
if [[ -z "${tag}" ]]; then
  echo "ERROR: could not resolve the latest Bifrost release; refusing to continue" >&2
  exit 1
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Bifrost release version: ${tag}" >&2
  exit 1
}

if [[ -f /opt/bifrost/version && -f /opt/bifrost/bifrost-http ]]; then
  current_version="$(cat /opt/bifrost/version)"
  if [[ "${current_version}" == "${tag}" ]]; then
    echo "Bifrost ${tag} is already installed; nothing to do"
    exit 0
  fi
fi

tmpdir="$(mktemp -d)"
stopped_service=""

cleanup_updater() {
  if [[ -n "${stopped_service}" ]]; then
    systemctl start bifrost 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_updater EXIT

base_url="https://downloads.getmaxim.ai/bifrost/${tag}/linux/${bifrost_arch}"

# Upstream publishes a "<sha256>  bifrost-http" sidecar next to the binary.
# Fail closed: no sidecar, a malformed digest, or a mismatch refuses the
# install rather than deploying an unverified binary.
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 "${base_url}/bifrost-http.sha256" \
  -o "${tmpdir}/bifrost-http.sha256" 2>/dev/null || true
# The sidecar may list additional assets in future releases; take the line
# for our binary only, and require exactly one digest for it.
expected_line=""
if [[ -s "${tmpdir}/bifrost-http.sha256" ]]; then
  expected_line="$(grep -E '^[0-9a-fA-F]{64}[[:space:]]+\*?bifrost-http$' "${tmpdir}/bifrost-http.sha256" || true)"
fi
case "${expected_line}" in
*$'\n'*)
  echo "ERROR: ambiguous checksum sidecar for bifrost-http; refusing to continue" >&2
  exit 1
  ;;
esac
expected="${expected_line%%[[:space:]]*}"
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for bifrost-http ${tag} (linux/${bifrost_arch}); refusing to install unverified" >&2
  exit 1
}

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 900 "${base_url}/bifrost-http" -o "${tmpdir}/bifrost-http"
echo "${expected}  ${tmpdir}/bifrost-http" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for bifrost-http ${tag}" >&2
  exit 1
}

# A native Linux binary starts with the ELF magic (7f 45 4c 46). Verify the
# layout before touching the live binary, so a malformed download can never
# replace a working one.
[[ "$(head -c 4 "${tmpdir}/bifrost-http" | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]] || {
  echo "ERROR: bifrost-http ${tag} is not an ELF binary; refusing to deploy" >&2
  exit 1
}

mkdir -p /opt/bifrost
if systemctl is-active --quiet bifrost 2>/dev/null; then
  stopped_service="bifrost"
  systemctl stop bifrost
fi

cp "${tmpdir}/bifrost-http" /opt/bifrost/.bifrost-http.new
mv /opt/bifrost/.bifrost-http.new /opt/bifrost/bifrost-http
if id bifrost >/dev/null 2>&1; then
  chown bifrost:bifrost /opt/bifrost/bifrost-http
fi
chmod 755 /opt/bifrost/bifrost-http
printf '%s\n' "${tag}" >/opt/bifrost/version

if [[ -n "${stopped_service}" ]]; then
  systemctl start bifrost
  stopped_service=""
fi
echo "Installed Bifrost ${tag}"
EOF
chmod +x /usr/local/bin/bifrost-update
msg_ok "Created Bifrost Updater"

msg_info "Setting Up Bifrost User and Directories"
id bifrost >/dev/null 2>&1 || $STD useradd --system --user-group --home-dir /var/lib/bifrost --shell /usr/sbin/nologin bifrost
mkdir -p /opt/bifrost /var/lib/bifrost /etc/bifrost
chown -R bifrost:bifrost /var/lib/bifrost
msg_ok "Set Up Bifrost User and Directories"

msg_info "Creating Bifrost Configuration"
if [[ ! -f /var/lib/bifrost/config.json ]]; then
  cat <<'EOF' >/var/lib/bifrost/config.json
{
  "$schema": "https://www.getbifrost.ai/schema",
  "encryption_key": "env.BIFROST_ENCRYPTION_KEY",
  "providers": {
    "openai": {
      "keys": [
        {
          "name": "openai-primary",
          "value": "env.OPENAI_API_KEY",
          "models": ["*"],
          "weight": 1.0
        }
      ]
    },
    "anthropic": {
      "keys": [
        {
          "name": "anthropic-primary",
          "value": "env.ANTHROPIC_API_KEY",
          "models": ["*"],
          "weight": 1.0
        }
      ]
    }
  }
}
EOF
  chown bifrost:bifrost /var/lib/bifrost/config.json
  chmod 644 /var/lib/bifrost/config.json
fi
msg_ok "Created Bifrost Configuration"

msg_info "Creating Bifrost Environment"
# Bifrost reads its secrets from the environment: the encryption key
# encrypts provider keys stored in its SQLite config store, and the setup
# token gates creation of the first admin account in the dashboard. Both
# are generated once here and never rotated by updates (changing
# BIFROST_ENCRYPTION_KEY would orphan every key Bifrost has stored).
# Provider API keys are NOT set here: add real values for whichever
# providers you use (OPENAI_API_KEY, ANTHROPIC_API_KEY, ...), then restart.
if [[ ! -f /etc/bifrost/bifrost.env ]]; then
  bifrost_encryption_key="$(openssl rand -hex 32)"
  bifrost_setup_token="$(openssl rand -hex 32)"
  cat >/etc/bifrost/bifrost.env <<EOF
# Bifrost secrets and provider keys. This file is loaded by the bifrost
# systemd service (EnvironmentFile) and must stay root-only: it holds the
# encryption key that protects every provider key stored in Bifrost's
# config database. Never commit a copy of it anywhere.
BIFROST_ENCRYPTION_KEY=${bifrost_encryption_key}
BIFROST_SETUP_TOKEN=${bifrost_setup_token}
# Provider API keys referenced as env.<NAME> in /var/lib/bifrost/config.json.
# Fill in the providers you use, then restart: systemctl restart bifrost
OPENAI_API_KEY=
ANTHROPIC_API_KEY=
EOF
  chown root:bifrost /etc/bifrost/bifrost.env
  chmod 640 /etc/bifrost/bifrost.env
fi
msg_ok "Created Bifrost Environment"

msg_info "Creating Bifrost Service"
cat <<EOF >/etc/systemd/system/bifrost.service
[Unit]
Description=Bifrost AI Gateway
After=network.target

[Service]
Type=simple
User=bifrost
Group=bifrost
WorkingDirectory=/var/lib/bifrost
EnvironmentFile=/etc/bifrost/bifrost.env
ExecStart=/opt/bifrost/bifrost-http -app-dir /var/lib/bifrost -host 0.0.0.0 -port 8080
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/lib/bifrost

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Bifrost Service"

msg_info "Installing Bifrost"
$STD /usr/local/bin/bifrost-update latest
msg_ok "Installed Bifrost"

msg_info "Enabling Bifrost Service"
$STD systemctl daemon-reload
$STD systemctl enable -q --now bifrost
if ! systemctl is-active --quiet bifrost; then
  msg_error "Bifrost failed to start; check: journalctl -u bifrost"
  exit 1
fi
msg_ok "Started Bifrost Service"

motd_ssh
customize
cleanup_lxc
