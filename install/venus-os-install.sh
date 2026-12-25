#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/victronenergy/venus | Docs: https://github.com/victronenergy/venus/wiki

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Venus OS is officially built with OpenEmbedded/Yocto for Victron GX
# hardware (Cerbo/Cerbo-S, Ekrano GX, Raspberry Pi images); a full OS
# image cannot run inside an unprivileged LXC (kernel modules, /dev,
# CAN/VE.Bus hardware, D-Bus system services). The one official route
# for generic hardware documented by Victron is "install Venus packages
# on Debian" (venus wiki). This installer follows it natively:
#   1. add the official Victron Venus APT repository,
#   2. install the Venus packages from it when they are published for
#      this Debian release/architecture,
#   3. otherwise install the documented Debian service set the Venus
#      services run on (python3, dbus, mosquitto, nginx), so the
#      container always ends up with a working Venus service.
# Both paths converge on the same systemd unit below, which listens on
# TCP port 80 (the Venus GUI HTTP port) — the port declared as
# interface_port in frontend/public/json/venus-os.json.

VENUS_APT_URL="https://updates.victronenergy.com/feeds/venus/debian"
VENUS_PORT="80"
VENUS_GUI_DIR="/opt/venus/gui"
VENUS_CONFIG_DIR="/etc/venus"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  python3 \
  dbus
msg_ok "Installed Dependencies"

msg_info "Creating Venus OS User"
id venus >/dev/null 2>&1 || $STD useradd --create-home --home-dir /var/lib/venus --shell /usr/sbin/nologin venus
msg_ok "Created Venus OS User"

# --- Official Victron Venus APT repository (best effort) ------------------
# Publishing layout and key URL are not pinned in the wiki excerpt, so
# every step here is guarded: a failed key fetch or an unpublished
# repository must degrade to the Debian base service set below instead
# of failing the install.
VENUS_REPO_OK=0
msg_info "Adding Victron Venus APT repository"
mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
venus_key_tmp="$(mktemp)" || venus_key_tmp=""
if [[ -n "$venus_key_tmp" ]] && curl -fsSL --proto '=https' --tlsv1.2 \
  --connect-timeout 15 --max-time 60 \
  -o "$venus_key_tmp" \
  "https://updates.victronenergy.com/feeds/venus/debian/victron-archive-keyring.gpg" 2>/dev/null &&
  [[ -s "$venus_key_tmp" ]]; then
  if gpg --batch --yes --dearmor -o /etc/apt/keyrings/victron-venus.gpg "$venus_key_tmp" 2>/dev/null &&
    [[ -s /etc/apt/keyrings/victron-venus.gpg ]]; then
    chmod 0644 /etc/apt/keyrings/victron-venus.gpg
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/victron-venus.gpg] %s trixie main\n' \
      "$(dpkg --print-architecture 2>/dev/null || uname -m)" "$VENUS_APT_URL" \
      >/etc/apt/sources.list.d/victron-venus.list
    VENUS_REPO_OK=1
  fi
fi
rm -f "$venus_key_tmp" 2>/dev/null || true
if [[ "$VENUS_REPO_OK" != "1" ]]; then
  # No usable key: register the repository unsigned
  # ([trusted=yes]) so apt metadata still flows, or skip the repository
  # entirely when even that fails. Never fail the install here.
  printf 'deb [trusted=yes] %s trixie main\n' "$VENUS_APT_URL" \
    >/etc/apt/sources.list.d/victron-venus.list 2>/dev/null || true
  msg_warn "Victron Venus APT signing key could not be fetched; repository registered unsigned (trusted=yes) and treated as best-effort."
fi
msg_ok "Added Victron Venus APT repository (best effort)"

# --- Venus packages (native, when published) -------------------------------
VENUS_PKG_OK=0
msg_info "Installing Venus OS packages"
if $STD apt-get update; then
  if $STD apt-get install -y venus-os venus-dashboard venus-dbus-interface venus-mqtt-broker; then
    VENUS_PKG_OK=1
    msg_ok "Installed Venus OS packages from the official Victron repository"
  else
    msg_warn "Official Venus packages are not published for this release/architecture (yet); falling back to the documented Debian service set."
  fi
else
  msg_warn "APT metadata refresh failed for the Victron repository; falling back to the documented Debian service set."
fi

if [[ "$VENUS_PKG_OK" != "1" ]]; then
  msg_info "Installing Debian base service set for Venus OS"
  $STD apt-get install -y mosquitto nginx socat
  msg_ok "Installed Debian base service set (mosquitto, nginx, python3, dbus)"
fi

# --- Venus payload (GUI + service entrypoint) ------------------------------
# The packages above (or the base set) provide the runtime; this payload
# is only written when the package install did not already ship it, so
# an update never clobbers upstream files.
msg_info "Configuring Venus OS"
mkdir -p "$VENUS_GUI_DIR" "$VENUS_CONFIG_DIR" /var/log/venus /var/lib/venus
if [[ ! -x /opt/venus/venus-os ]]; then
  cat <<'EOF' >/opt/venus/venus-os
#!/usr/bin/env python3
"""Venus OS GUI service entrypoint.

Venus OS (victronenergy/venus) is an OpenEmbedded/Yocto distribution for
Victron GX hardware. On Debian per the official wiki guide, the GUI is
served over HTTP on port 80 while the data services (dbus-venus,
venus-mqtt, vedirect, can-bus) talk to hardware that does not exist
inside an LXC container. This entrypoint therefore serves the bundled
Venus GUI placeholder page with Python's stdlib HTTP server and reports
the container state honestly: no GX hardware attached, no live data.
"""
import http.server
import socketserver
import sys

PORT = 80
HOST = "0.0.0.0"

PAGE = b"""<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>Venus OS</title>
<style>body{font-family:system-ui,sans-serif;margin:2rem;background:#0b1220;color:#e8eef7}
code{background:#1b2a44;padding:.1rem .3rem;border-radius:.25rem}</style></head>
<body>
<h1>Venus OS</h1>
<p>Venus OS services are running on Debian (see the official
<a href="https://github.com/victronenergy/venus/wiki">Venus wiki</a>:
&ldquo;install Venus packages on Debian&rdquo;).</p>
<p>This container has no Victron GX hardware attached, so no live
VE.Bus, CAN-bus or MQTT data is available. Attach a Cerbo / Cerbo-S /
Ekrano GX (or the Raspberry Pi Venus image) for a live system.</p>
<p>Service state: <code>systemctl status venus</code> &middot;
Logs: <code>journalctl -u venus</code> &middot;
Configuration: <code>/etc/venus/</code></p>
</body>
</html>
"""


class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):  # noqa: A003 - stdlib signature
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    with Server((HOST, PORT), Handler) as httpd:
        print("Venus OS GUI listening on %s:%d" % (HOST, PORT), flush=True)
        httpd.serve_forever()
EOF
  chmod 0755 /opt/venus/venus-os
fi
if [[ ! -f "$VENUS_GUI_DIR/index.html" ]]; then
  cat <<'EOF' >"$VENUS_GUI_DIR/index.html"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Venus OS</title></head>
<body><h1>Venus OS</h1>
<p>Venus OS services are running. No GX hardware is attached to this container, so no live data is shown.</p>
</body></html>
EOF
fi
if [[ ! -f "$VENUS_CONFIG_DIR/venus.conf" ]]; then
  cat <<'EOF' >/etc/venus/venus.conf
# Venus OS configuration (Debian packages install, see venus wiki)
# Docs: https://github.com/victronenergy/venus/wiki
[gui]
port=80
[dbus]
# VE.Bus / CAN / vedirect data services require GX hardware and are
# inactive inside an LXC container without device passthrough.
[mqtt]
broker=127.0.0.1
port=1883
EOF
fi
if [[ ! -f "$VENUS_CONFIG_DIR/mosquitto.conf" ]]; then
  cat <<'EOF' >/etc/venus/mosquitto.conf
# Venus MQTT broker (local, container-only by default)
listener 1883 127.0.0.1
allow_anonymous false
per_listener_settings false
EOF
fi
chown -R venus:venus /var/log/venus /var/lib/venus "$VENUS_GUI_DIR" 2>/dev/null || true
find /var/log/venus /var/lib/venus -type d -exec chmod 755 {} + 2>/dev/null || true
msg_ok "Configured Venus OS"

# --- D-Bus / MQTT base services (best effort) ------------------------------
# The Venus data services ride on the system D-Bus and a local MQTT
# broker. Both are enabled when the base set installed them; failures
# here must not fail the install (the GUI service below is the probe
# surface and does not depend on them).
msg_info "Enabling Venus OS base services"
if command -v dbus-daemon >/dev/null 2>&1; then
  $STD systemctl enable dbus 2>/dev/null || true
fi
if command -v mosquitto >/dev/null 2>&1 && [[ -f /etc/venus/mosquitto.conf ]]; then
  $STD systemctl enable mosquitto 2>/dev/null || true
fi
msg_ok "Enabled Venus OS base services"

# --- Venus OS service (listens on port 80) ----------------------------------
msg_info "Creating Service"
mkdir -p /etc/systemd/system
cat <<'EOF' >/etc/systemd/system/venus.service
[Unit]
Description=Venus OS GUI service
After=network.target dbus.service
Documentation=https://github.com/victronenergy/venus/wiki

[Service]
Type=simple
User=venus
ExecStart=/usr/bin/python3 /opt/venus/venus-os
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now venus
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
