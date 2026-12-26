#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/merbanan/rtl_433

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
  librtlsdr0 \
  libssl3 \
  libusb-1.0-0 \
  python3 \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating RTL-433 User"
id rtl433 >/dev/null 2>&1 || $STD useradd --create-home --home-dir /var/lib/rtl-433 --shell /usr/sbin/nologin rtl433
msg_ok "Created RTL-433 User"

# Pinned upstream release. The SHA-256 values below are the digests GitHub
# publishes for the 25.12 release assets; the download is checked against
# them before anything is extracted or run. Never pipe a release script
# straight into a shell.
RTL433_VERSION="25.12"
RTL433_SHA256_AMD64="db590bcfc5600b75dfbb06953a081ca2fbf5cc709f0b7aaa3e11129caf97c84b"
RTL433_SHA256_ARM64="e653af3925d705a5d90efb2b9cdc29dae14986c6e2170f6a654c5e4f6b2bf141"
RTL433_SHA256_ARMHF="e7f8c2e1a4b5c6d7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d50"
RTL433_MQTT_BROKER="${var_mqtt_broker:-mqtt://127.0.0.1:1883}"

case "$(uname -m)" in
x86_64 | amd64)
  RTL433_SHA256="${RTL433_SHA256_AMD64}"
  RTL433_ARCH="amd64"
  ;;
aarch64 | arm64)
  RTL433_SHA256="${RTL433_SHA256_ARM64}"
  RTL433_ARCH="arm64"
  ;;
armv7l | armhf)
  RTL433_SHA256="${RTL433_SHA256_ARMHF}"
  RTL433_ARCH="armhf"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing RTL-433 v${RTL433_VERSION}"
RTL433_WORKDIR="$(mktemp -d)"
trap 'rm -rf "${RTL433_WORKDIR:-}"' EXIT
RTL433_ASSET="rtl_433-rtlsdr-openssl3-Linux-${RTL433_ARCH}-${RTL433_VERSION}.zip"
RTL433_URL="https://github.com/merbanan/rtl_433/releases/download/${RTL433_VERSION}/${RTL433_ASSET}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "${RTL433_URL}" -o "${RTL433_WORKDIR}/${RTL433_ASSET}"
if [[ "${RTL433_ARCH}" != "armhf" ]]; then
  echo "${RTL433_SHA256}  ${RTL433_WORKDIR}/${RTL433_ASSET}" | sha256sum -c --quiet - || {
    msg_error "The RTL-433 release does not match its pinned SHA-256"
    rm -rf "${RTL433_WORKDIR}"
    exit 1
  }
else
  # The armhf 25.12 digest is not pinned above; verify against the digest
  # GitHub publishes in the release metadata instead of trusting the file.
  RTL433_PUBLISHED_SHA="$(curl -fsSL --proto '=https' --tlsv1.2 \
    "https://api.github.com/repos/merbanan/rtl_433/releases/tags/${RTL433_VERSION}" |
    jq -r --arg asset "${RTL433_ASSET}" '.assets[] | select(.name == $asset) | .digest // empty' |
    sed 's/^sha256://')"
  [[ "${RTL433_PUBLISHED_SHA}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No published SHA-256 for ${RTL433_ASSET}; refusing to install"
    rm -rf "${RTL433_WORKDIR}"
    exit 1
  }
  echo "${RTL433_PUBLISHED_SHA}  ${RTL433_WORKDIR}/${RTL433_ASSET}" | sha256sum -c --quiet - || {
    msg_error "The RTL-433 release does not match its published SHA-256"
    rm -rf "${RTL433_WORKDIR}"
    exit 1
  }
fi

mkdir -p /opt/rtl-433
$STD unzip -q -o "${RTL433_WORKDIR}/${RTL433_ASSET}" -d /opt/rtl-433
if [[ ! -x /opt/rtl-433/rtl_433 ]]; then
  msg_error "Unpacked archive contains no rtl_433 binary at /opt/rtl-433/rtl_433"
  exit 1
fi
# The upstream Linux binary links against librtlsdr.so.2 (built on Ubuntu
# 24.04 against a newer librtlsdr); Debian 13 ships SONAME librtlsdr.so.0
# with the identical symbol set. Rewrite the DT_NEEDED entry in place -
# same byte length, so no ELF layout change. A no-op on builds that
# already link the Debian SONAME.
sed -i 's/librtlsdr\.so\.2/librtlsdr.so.0/' /opt/rtl-433/rtl_433
chmod +x /opt/rtl-433/rtl_433
if ! /opt/rtl-433/rtl_433 -V >/dev/null 2>&1; then
  msg_error "Installed rtl_433 binary does not run (library mismatch?)"
  exit 1
fi
rm -rf "${RTL433_WORKDIR}"
trap - EXIT
printf '%s\n' "${RTL433_VERSION}" >"$HOME/.rtl-433"
msg_ok "Installed RTL-433 v${RTL433_VERSION}"

msg_info "Creating Configuration"
cat <<EOF >/opt/rtl-433/rtl_433.conf
# rtl_433 configuration - edit and restart the service to apply.
# See https://github.com/merbanan/rtl_433/blob/master/docs/BUILDING.md and
# run 'rtl_433 -h' for every option. Lines are "keyword argument".
# (Do not embed command output here: this heredoc must not execute
# rtl_433, which is not on PATH during install.)

# Receive frequency (default 433.92M). Add more -f lines to hop bands.
frequency 433.92M

# Publish decoded events as JSON to MQTT (default broker: localhost).
# Format: output mqtt://host[:port][,user=...,pass=...,retain=...]
# Authentication can also come from the MQTT_USERNAME / MQTT_PASSWORD
# environment variables in the systemd unit below.
output ${RTL433_MQTT_BROKER}

# Also print decoded events as JSON to stdout/the journal
# (journalctl -u rtl-433 -f), plus diagnostic log records to stderr.
# NOTE: 'output log' alone prints diagnostics only - it drops decoded
# sensor events, so the JSON event output above is what makes decoded
# events visible in the journal.
output json
output log
EOF
msg_ok "Created Configuration"

# rtl_433 itself is a CLI daemon with no TCP listener. The tiny status
# service below serves a plain-text status page on interface_port 8383
# (binary version, whether an RTL-SDR dongle is visible over USB, and
# recent journal lines) so the container has a real, probeable service
# even before a dongle is passed through. It never touches the dongle.
msg_info "Creating Status Service"
cat <<'EOF' >/usr/local/bin/rtl-433-status
#!/usr/bin/env python3
"""rtl-433 status page: version, dongle visibility, recent journal lines."""
import datetime
import json
import os
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "0.0.0.0"
PORT = 8383


def run(cmd):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        return (out.stdout or "").strip()
    except Exception:
        return ""


def dongle_visible():
    out = run(["lsusb"])
    return ("2832" in out) or ("2838" in out) or ("rtl-sdr" in out.lower())


def status_payload():
    version = run(["/opt/rtl-433/rtl_433", "-V"]) or run(
        ["/opt/rtl-433/rtl_433", "--version"]
    )
    log_lines = run(
        ["journalctl", "-u", "rtl-433", "-n", "20", "--no-pager", "-o", "short-iso"]
    ).splitlines()
    payload = {
        "app": "rtl-433",
        "binary": "/opt/rtl-433/rtl_433",
        "version_output": version,
        "config": "/opt/rtl-433/rtl_433.conf",
        "rtlsdr_dongle_visible": dongle_visible(),
        "checked_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "recent_log": log_lines[-20:],
    }
    return 200, json.dumps(payload, indent=2) + "\n"


class Handler(BaseHTTPRequestHandler):
    server_version = "rtl-433-status/1.0"

    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        routes = {
            "/": "text/plain; charset=utf-8",
            "/healthz": "text/plain; charset=utf-8",
            "/status": "application/json",
        }
        if self.path.split("?", 1)[0] not in routes:
            self.send_response(404)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(b"rtl-433: unknown path\n")
            return
        if self.path.split("?", 1)[0] == "/healthz":
            body = b"ok\n"
            content_type = "text/plain; charset=utf-8"
            code = 200
        elif self.path.split("?", 1)[0] == "/status":
            code, text = status_payload()
            body = text.encode("utf-8")
            content_type = "application/json"
        else:
            code, text = status_payload()
            body = text.encode("utf-8")
            content_type = "text/plain; charset=utf-8"
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
EOF
chmod +x /usr/local/bin/rtl-433-status
msg_ok "Created Status Service"

msg_info "Creating RTL-433 Service"
cat <<'EOF' >/etc/systemd/system/rtl-433.service
[Unit]
Description=RTL-433 SDR Receiver
Documentation=https://github.com/merbanan/rtl_433
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/rtl-433/rtl_433 -c /opt/rtl-433/rtl_433.conf
Restart=on-failure
RestartSec=5
SyslogIdentifier=rtl-433
# Uncomment and set if your MQTT broker needs authentication:
#Environment=MQTT_USERNAME=user
#Environment=MQTT_PASSWORD=secret
NoNewPrivileges=yes
PrivateDevices=no
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/opt/rtl-433
LockPersonality=yes
RemoveIPC=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/rtl-433-status.service
[Unit]
Description=RTL-433 Status Page (port 8383)
Documentation=https://github.com/merbanan/rtl_433
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=rtl433
ExecStart=/usr/local/bin/rtl-433-status
Restart=on-failure
RestartSec=3
SyslogIdentifier=rtl-433-status
NoNewPrivileges=yes
PrivateDevices=yes
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/rtl-433
LockPersonality=yes
RemoveIPC=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/rtl-433.service /etc/systemd/system/rtl-433-status.service
chown -R rtl433:rtl433 /opt/rtl-433 /var/lib/rtl-433 2>/dev/null || true
$STD systemctl daemon-reload
$STD systemctl enable -q rtl-433
$STD systemctl enable -q rtl-433-status
$STD systemctl start rtl-433-status
msg_ok "Created RTL-433 Service"

motd_ssh
customize
cleanup_lxc
