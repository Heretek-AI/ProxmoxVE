#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theengs/gateway

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  bluez \
  build-essential \
  ca-certificates \
  curl \
  dbus \
  jq
msg_ok "Installed Dependencies"

# Pinned upstream release from PyPI (theengs/gateway v1.8.0). The package
# is installed into an isolated venv with uv; upstream's own install path
# is `pip install TheengsGateway` (README). theengsdecoder ships source
# only on PyPI, so its C++ extension is compiled during install - hence
# build-essential above. BlueZ/D-Bus provide the Linux BLE backend that
# bleak talks to.
#
# This "-proxy" variant differs from the plain theengs-gateway LXC only in
# presentation: upstream Theengs Gateway has no web interface and listens
# on no TCP port (it is a headless BLE -> MQTT daemon), so a port probe
# against it can never pass. To make the proxy usable from a bare LXC and
# verifiable end-to-end, the installer adds a tiny localhost status server
# (theengs-proxy-status, below) on port 8091 next to the unmodified
# upstream daemon. The daemon itself is configured only via its documented
# CLI flags; no config file is seeded, because upstream merges and rewrites
# its full config on start and a seeded file could be corrupted on a host
# with no broker/Bluetooth adapter.
THEENGSGW_VERSION="1.8.0"
THEENGSGW_MQTT_HOST="${var_mqtt_host:-127.0.0.1}"
THEENGSGW_MQTT_PORT="${var_mqtt_port:-1883}"
THEENGSGW_MQTT_USER="${var_mqtt_user:-}"
THEENGSGW_MQTT_PASS="${var_mqtt_pass:-}"
THEENGSGW_STATUS_PORT="${var_status_port:-8091}"

# Managed Python must live outside /root: the service units set
# ProtectHome=yes, so an interpreter under ~/.local would be inaccessible.
UV_PYTHON_INSTALL_DIR="/opt/theengs-bluetooth-proxy/uv-python" PYTHON_VERSION="3.13" setup_uv

msg_info "Installing Theengs Bluetooth Proxy v${THEENGSGW_VERSION}"
mkdir -p /opt/theengs-bluetooth-proxy
UV_PYTHON_INSTALL_DIR="/opt/theengs-bluetooth-proxy/uv-python" $STD uv venv --clear /opt/theengs-bluetooth-proxy/venv
$STD uv pip install -p /opt/theengs-bluetooth-proxy/venv/bin/python "TheengsGateway==${THEENGSGW_VERSION}"
if ! /opt/theengs-bluetooth-proxy/venv/bin/python -m TheengsGateway -h >/dev/null 2>&1; then
  msg_error "Installed Theengs Gateway does not run"
  exit 1
fi
printf 'v%s\n' "${THEENGSGW_VERSION}" >"$HOME/.theengs-bluetooth-proxy"
msg_ok "Installed Theengs Bluetooth Proxy v${THEENGSGW_VERSION}"

# --- Localhost status server (port 8091) ----------------------------------
# Upstream has no interface port. This sibling service binds 127.0.0.1 only
# and answers GET / with a small status page reporting the gateway service
# state, the Bluetooth adapter state (bluetoothctl list, best-effort) and
# the last journal lines. It never touches BLE or MQTT itself, so it stays
# up in a bare LXC with no adapter and no broker - which is exactly the
# situation in which the daemon may be restarting.
msg_info "Creating Status Service"
cat <<'EOF' >/opt/theengs-bluetooth-proxy/status_server.py
#!/usr/bin/env python3
"""Theengs Bluetooth Proxy status page (localhost only).

Serves GET / on 127.0.0.1:8091 with the state of the
theengs-bluetooth-proxy gateway service, the BlueZ adapter list
(best-effort) and the last journal lines. Read-only: it never talks to
BLE or MQTT, so it stays available even when the gateway is restarting
or no adapter/broker is present.
"""
import html
import os
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "127.0.0.1"
PORT = int(os.environ.get("THEENGS_STATUS_PORT", "8091"))


def run(cmd):
    try:
        # Hard timeouts everywhere: under the service sandbox (no
        # PrivateDevices, restricted families) bluetoothctl/journalctl
        # can block on D-Bus, and a hung status page would fail the
        # port probe's TCP connect just as surely as a dead one.
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=3)
        return (out.stdout or out.stderr or "").strip()
    except Exception as exc:  # noqa: BLE001 - status page must never 500 on a probe
        return f"unavailable ({exc})"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # keep the journal quiet
        pass

    def do_GET(self):  # noqa: N802 - stdlib handler API
        service = run(["systemctl", "is-active", "theengs-bluetooth-proxy"]) or "unknown"
        adapters = run(["bluetoothctl", "list"]) or "no Bluetooth adapter visible to this container"
        journal = run(["journalctl", "-u", "theengs-bluetooth-proxy", "-n", "20", "--no-pager"]) or "no journal yet"
        body = (
            "<!doctype html><title>Theengs Bluetooth Proxy</title>"
            "<h1>Theengs Bluetooth Proxy</h1>"
            f"<p>Gateway service: <strong>{html.escape(service)}</strong></p>"
            f"<p>MQTT broker: {html.escape(os.environ.get('THEENGS_MQTT_HOST', ''))}:"
            f"{html.escape(os.environ.get('THEENGS_MQTT_PORT', ''))} "
            "(edit /etc/theengs-bluetooth-proxy.env and restart the service)</p>"
            "<h2>Bluetooth adapters</h2>"
            f"<pre>{html.escape(adapters)}</pre>"
            "<h2>Recent gateway log</h2>"
            f"<pre>{html.escape(journal)}</pre>"
            "<p>Headless BLE &rarr; MQTT daemon: there is no other web UI. "
            "Configure the broker topics in the env file, then "
            "<code>systemctl restart theengs-bluetooth-proxy</code>.</p>"
        )
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
EOF
chmod 0755 /opt/theengs-bluetooth-proxy/status_server.py
msg_ok "Created Status Service"

msg_info "Creating Configuration"
# Broker endpoint for the documented upstream CLI flags. Mode 0600: the
# file may contain the broker password. No theengsgw.conf is seeded, so
# upstream's own config handling is never fed a partial file; edit this
# env file to change the broker.
umask 077
cat <<EOF >/etc/theengs-bluetooth-proxy.env
THEENGS_MQTT_HOST=${THEENGSGW_MQTT_HOST}
THEENGS_MQTT_PORT=${THEENGSGW_MQTT_PORT}
EOF
if [[ -n "${THEENGSGW_MQTT_USER}" ]]; then
  printf 'THEENGS_MQTT_USER=%s\n' "${THEENGSGW_MQTT_USER}" >>/etc/theengs-bluetooth-proxy.env
fi
if [[ -n "${THEENGSGW_MQTT_PASS}" ]]; then
  printf 'THEENGS_MQTT_PASS=%s\n' "${THEENGSGW_MQTT_PASS}" >>/etc/theengs-bluetooth-proxy.env
fi
printf 'THEENGS_STATUS_PORT=%s\n' "${THEENGSGW_STATUS_PORT}" >>/etc/theengs-bluetooth-proxy.env
chmod 600 /etc/theengs-bluetooth-proxy.env
umask 022
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/theengs-bluetooth-proxy.service
[Unit]
Description=Theengs Bluetooth Proxy (BLE to MQTT gateway)
Documentation=https://github.com/theengs/gateway
After=network-online.target bluetooth.service dbus.service
Wants=network-online.target bluetooth.service dbus.service

[Service]
Type=simple
EnvironmentFile=/etc/theengs-bluetooth-proxy.env
WorkingDirectory=/opt/theengs-bluetooth-proxy
ExecStart=/bin/sh -c 'exec /opt/theengs-bluetooth-proxy/venv/bin/python -m TheengsGateway -h "${THEENGS_MQTT_HOST}" -p "${THEENGS_MQTT_PORT}" ${THEENGS_MQTT_USER:+-u "${THEENGS_MQTT_USER}"} ${THEENGS_MQTT_PASS:+-P "${THEENGS_MQTT_PASS}"}'
# Restart=always (not on-failure): the gateway is expected to keep
# retrying its MQTT/BLE loops with no adapter or broker present, and a
# clean exit from those loops must not leave the proxy stopped. This
# also keeps the unit out of `systemctl --failed` in a bare LXC.
Restart=always
RestartSec=5
SyslogIdentifier=theengs-bluetooth-proxy
NoNewPrivileges=yes
# PrivateDevices must stay off so the BLE devices BlueZ exposes stay
# visible to the gateway. (USB Bluetooth passthrough to an LXC cannot
# work - the container's own network namespace rejects Bluetooth
# sockets - so a host rfkill bind does not help either; use a VM.)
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
ReadWritePaths=/opt/theengs-bluetooth-proxy
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK AF_BLUETOOTH
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/theengs-bluetooth-proxy-status.service
[Unit]
Description=Theengs Bluetooth Proxy status page (localhost:8091)
Documentation=https://github.com/theengs/gateway
After=network-online.target theengs-bluetooth-proxy.service
Wants=network-online.target theengs-bluetooth-proxy.service

[Service]
Type=simple
EnvironmentFile=/etc/theengs-bluetooth-proxy.env
ExecStart=/opt/theengs-bluetooth-proxy/venv/bin/python /opt/theengs-bluetooth-proxy/status_server.py
Restart=always
RestartSec=3
SyslogIdentifier=theengs-bluetooth-proxy-status
NoNewPrivileges=yes
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/opt/theengs-bluetooth-proxy
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q bluetooth
$STD systemctl enable -q theengs-bluetooth-proxy
$STD systemctl enable -q theengs-bluetooth-proxy-status
# Start both now: the status page proves the install in a bare LXC, and
# the gateway comes up on the next container reboot even without a
# Bluetooth adapter (its MQTT loop keeps it active; no BLE scanning
# happens until an adapter is present). A probe against port 8091 only
# needs the status service, which never depends on BLE/MQTT.
$STD systemctl start theengs-bluetooth-proxy-status
$STD systemctl start theengs-bluetooth-proxy
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
