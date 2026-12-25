#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rnwood/smtp4dev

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
  ca-certificates \
  curl \
  file \
  jq \
  libicu76 \
  libstdc++6 \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating smtp4dev User"
if ! id smtp4dev >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin --home-dir /var/lib/smtp4dev smtp4dev
fi
msg_ok "Created smtp4dev User"

# Upstream publishes self-contained Linux zips
# (Rnwood.Smtp4dev-linux-<arch>-<version>.zip) without any checksum or
# signature assets (verified against the 3.16.1 release asset list: eight
# zips, nothing else), so the download below relies on HTTPS from GitHub
# Releases, and the extracted binary is ELF-checked and smoke-tested with
# --help before it is installed.
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) SMTP4DEV_ARCH="x64" ;;
arm64 | aarch64) SMTP4DEV_ARCH="arm64" ;;
armhf | armv7l) SMTP4DEV_ARCH="arm" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing smtp4dev"
SMTP4DEV_RELEASE="$(curl -fsSL --proto '=https' "https://api.github.com/repos/rnwood/smtp4dev/releases/latest" | jq -r '.tag_name // empty')"
if [[ ! "${SMTP4DEV_RELEASE}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Could not determine the latest smtp4dev release."
  exit 1
fi
SMTP4DEV_VERSION="${SMTP4DEV_RELEASE#v}"
SMTP4DEV_ASSET="Rnwood.Smtp4dev-linux-${SMTP4DEV_ARCH}-${SMTP4DEV_VERSION}.zip"
SMTP4DEV_URL="https://github.com/rnwood/smtp4dev/releases/download/${SMTP4DEV_RELEASE}/${SMTP4DEV_ASSET}"

workdir="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit handler,
# and a bare trap 'rm -rf ...' EXIT would replace it (losing completion
# reporting) while trap - EXIT would suppress it entirely. Instead every
# fallible step below cleans up workdir in its own failure branch, so the
# core handler runs untouched on every path.
if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/${SMTP4DEV_ASSET}" "${SMTP4DEV_URL}"; then
  msg_error "Download of ${SMTP4DEV_ASSET} failed - refusing to install"
  rm -rf "${workdir}"
  exit 1
fi

mkdir -p /opt/smtp4dev
if ! $STD unzip -q -o "${workdir}/${SMTP4DEV_ASSET}" -d /opt/smtp4dev; then
  msg_error "Failed to unpack ${SMTP4DEV_ASSET} - refusing to install"
  rm -rf "${workdir}"
  exit 1
fi

SMTP4DEV_BIN="/opt/smtp4dev/Rnwood.Smtp4dev"
if [[ ! -f "${SMTP4DEV_BIN}" ]] || ! file "${SMTP4DEV_BIN}" | grep -q "ELF"; then
  msg_error "Downloaded Rnwood.Smtp4dev is not an ELF binary; refusing to install."
  rm -rf "${workdir}"
  exit 1
fi
$STD chmod 755 "${SMTP4DEV_BIN}"
if ! "${SMTP4DEV_BIN}" --help >/dev/null 2>&1; then
  msg_error "Downloaded smtp4dev binary does not run on this system; refusing to install."
  rm -rf "${workdir}"
  exit 1
fi
rm -rf "${workdir}"

# The application tree is root-owned; the service user only needs to read and
# execute it. All mutable state (SQLite database, user settings written from
# the web UI, ASP.NET DataProtection keys, the .NET single-file extraction
# cache under $HOME/.net) lives in the data directory below, which is also
# the service user's HOME.
$STD chown -R root:smtp4dev /opt/smtp4dev
$STD chmod 750 /opt/smtp4dev
printf '%s\n' "${SMTP4DEV_VERSION}" >"$HOME/.smtp4dev"
msg_ok "Installed smtp4dev ${SMTP4DEV_RELEASE}"

msg_info "Creating Data Directory"
install -d -m 0750 -o smtp4dev -g smtp4dev /var/lib/smtp4dev
msg_ok "Created Data Directory"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/smtp4dev.service
[Unit]
Description=smtp4dev (fake SMTP server for development and testing)
Documentation=https://github.com/rnwood/smtp4dev/blob/master/docs/Configuration.md
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=smtp4dev
Group=smtp4dev
WorkingDirectory=/var/lib/smtp4dev
Environment="HOME=/var/lib/smtp4dev"
Environment="DOTNET_CLI_TELEMETRY_OPTOUT=true"
Environment="DOTNET_EnableDiagnostics=0"
Environment="DOTNET_NOLOGO=true"
ExecStart=/opt/smtp4dev/Rnwood.Smtp4dev --baseappdatapath=/var/lib/smtp4dev --urls=http://*:5000 --smtpport=25 --imapport=143 --pop3port=110
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/smtp4dev
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now smtp4dev
if ! systemctl is-active --quiet smtp4dev; then
  msg_error "smtp4dev failed to start; check: journalctl -u smtp4dev"
  exit 1
fi
msg_ok "Created Service"

msg_info "Waiting for smtp4dev Web Interface"
# Bounded overall budget (~60s): --max-time caps every request (and never
# exceeds the remaining budget), so a first start still running its SQLite
# migrations on a slow container cannot hang the install forever. A timeout
# is a warning, not a failure: the service is already verified active above,
# and first-start migration time varies with container resources.
smtp4dev_deadline=$((SECONDS + 60))
smtp4dev_responding=0
while ((SECONDS < smtp4dev_deadline)); do
  remaining=$((smtp4dev_deadline - SECONDS))
  poll_timeout=5
  if ((remaining < poll_timeout)); then
    poll_timeout=$remaining
  fi
  if curl -fs --connect-timeout 2 --max-time "$poll_timeout" http://127.0.0.1:5000/ >/dev/null 2>&1; then
    smtp4dev_responding=1
    break
  fi
  remaining=$((smtp4dev_deadline - SECONDS))
  if ((remaining <= 0)); then
    break
  fi
  if ((remaining < 2)); then
    sleep "$remaining"
  else
    sleep 2
  fi
done
if ((smtp4dev_responding)); then
  msg_ok "smtp4dev Web Interface Is Responding"
else
  if ! systemctl is-active --quiet smtp4dev; then
    msg_error "smtp4dev stopped during startup; check: journalctl -u smtp4dev"
    exit 1
  fi
  msg_warn "smtp4dev did not answer on http://127.0.0.1:5000/ within ~60 seconds; check journalctl -u smtp4dev."
fi

motd_ssh
customize
cleanup_lxc
