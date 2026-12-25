#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Thom-x/docker-fr24feed-piaware-dump1090

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ADS-B Multi Portal Feeder settings. All values can be preset for
# unattended installs (exported from the ct script or the environment):
#   ADSB_MULTI_PORTAL_HOST   HTTP bind address (default:
#                            var_adsb_multi_portal_host, else 0.0.0.0.
#                            The UI speaks plain HTTP with no auth; see
#                            the notes in the service env file.)
#   ADSB_MULTI_PORTAL_PORT   HTTP bind port (default:
#                            var_adsb_multi_portal_port, else 8080)
# Natively installs Debian's readsb package (the maintained fork of
# dump1090-fa, the same decoder family the upstream
# Thom-x/docker-fr24feed-piaware-dump1090 image embeds) plus the rtl-sdr
# tools, and runs a small stdlib-only Python launcher as a systemd
# service. The launcher supervises the decoder, serves its JSON output
# (aircraft.json) over HTTP on the interface port -- so the UI stays up
# even before an SDR dongle is passed through -- and optionally relays
# the decoder's Beast output to the ADS-B Exchange / adsb.fi / ADSBHub
# aggregators when their env switches are enabled. The proprietary
# FlightRadar24 / FlightAware / Radarbox feed clients are NOT bundled:
# their accounts and vendor feed binaries stay the operator's to add
# (FR24_BIN / PIAWARE_BIN hooks in the env file), because they are
# account-bound downloads rather than distro packages.
# Existing service env files are preserved across reinstalls/updates.
ADSB_MULTI_PORTAL_HOST="${ADSB_MULTI_PORTAL_HOST:-${var_adsb_multi_portal_host:-0.0.0.0}}"
ADSB_MULTI_PORTAL_PORT="${ADSB_MULTI_PORTAL_PORT:-${var_adsb_multi_portal_port:-8080}}"
ADSB_MULTI_PORTAL_DIR="/opt/ads-b-multi-portal-feeder"
ADSB_MULTI_PORTAL_ENV_FILE="${ADSB_MULTI_PORTAL_DIR}/ads-b-multi-portal-feeder.env"
ADSB_MULTI_PORTAL_LAUNCHER="/usr/local/bin/ads-b-multi-portal-feeder"
ADSB_MULTI_PORTAL_STATE="/var/lib/ads-b-multi-portal-feeder"
ADSB_MULTI_PORTAL_WEBROOT="/var/www/ads-b-multi-portal-feeder"
ADSB_MULTI_PORTAL_USER="adsbfeeder"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file or the service unit.
adsb_multi_portal_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

adsb_multi_portal_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! adsb_multi_portal_port_valid ADSB_MULTI_PORTAL_PORT "$ADSB_MULTI_PORTAL_PORT"; then
  exit 1
fi
if ! adsb_multi_portal_host_valid "$ADSB_MULTI_PORTAL_HOST"; then
  msg_error "Invalid ADSB_MULTI_PORTAL_HOST value: $ADSB_MULTI_PORTAL_HOST (expected an IPv4 bind such as 0.0.0.0, 127.0.0.1, or localhost)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values.
# Callers pass only the fixed ADSB_MULTI_PORTAL_* key names below.
adsb_multi_portal_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ADSB_MULTI_PORTAL_ENV_FILE" 2>/dev/null | tail -n 1
}

adsb_multi_portal_env_host() {
  local host=""
  if [[ -s "$ADSB_MULTI_PORTAL_ENV_FILE" ]]; then
    host="$(adsb_multi_portal_env_value ADSB_MULTI_PORTAL_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$ADSB_MULTI_PORTAL_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

adsb_multi_portal_env_port() {
  local port=""
  if [[ -s "$ADSB_MULTI_PORTAL_ENV_FILE" ]]; then
    port="$(adsb_multi_portal_env_value ADSB_MULTI_PORTAL_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ADSB_MULTI_PORTAL_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ADSB_MULTI_PORTAL_PORT"
  fi
  printf '%s\n' "$port"
}

adsb_multi_portal_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the launcher health route. GET /healthz answers
# HTTP 200 with plain body "ok" once the HTTP server is serving, even
# when no SDR dongle is attached (the decoder is supervised separately).
adsb_multi_portal_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == "ok" ]]
}

adsb_multi_portal_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(adsb_multi_portal_probe_host "$(adsb_multi_portal_env_host)")"
  port="$(adsb_multi_portal_env_port)"
  probe_url="http://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if adsb_multi_portal_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  readsb \
  rtl-sdr \
  usbutils
msg_ok "Installed Dependencies"

if ! command -v readsb >/dev/null 2>&1; then
  msg_error "readsb decoder not found after installing the Debian readsb package."
  exit 1
fi

msg_info "Creating ADS-B Multi Portal Feeder User"
if ! id "$ADSB_MULTI_PORTAL_USER" >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "$ADSB_MULTI_PORTAL_STATE" \
    --shell /usr/sbin/nologin "$ADSB_MULTI_PORTAL_USER"
fi
# SDR dongles are typically group plugdev (and sometimes dialout) owned;
# joining those groups when they exist lets the unprivileged service
# open the passed-through device without running as root.
for grp in plugdev dialout; do
  if getent group "$grp" >/dev/null 2>&1; then
    $STD usermod -aG "$grp" "$ADSB_MULTI_PORTAL_USER" || true
  fi
done
msg_ok "Created ADS-B Multi Portal Feeder User"

msg_info "Writing ADS-B Multi Portal Feeder Launcher"
install -d -m 0755 "$ADSB_MULTI_PORTAL_DIR" "$ADSB_MULTI_PORTAL_STATE" \
  "${ADSB_MULTI_PORTAL_STATE}/run" "$ADSB_MULTI_PORTAL_WEBROOT"
chown -R "$ADSB_MULTI_PORTAL_USER:$ADSB_MULTI_PORTAL_USER" "$ADSB_MULTI_PORTAL_STATE"

cat <<'PYEOF' >"$ADSB_MULTI_PORTAL_LAUNCHER"
#!/usr/bin/env python3
"""ADS-B Multi Portal Feeder launcher (stdlib only).

Supervises the readsb decoder (Debian's maintained dump1090-fa fork):
starts it against the first RTL-SDR dongle (or without a device, in
which case it keeps retrying), serves its JSON output directory over
HTTP, and optionally relays the decoder Beast output to partner
aggregators. The HTTP UI comes up immediately, with or without a
dongle attached; with no signal yet the aircraft list is simply empty.
"""

import argparse
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

STATE_DIR = Path(os.environ.get("ADSB_MULTI_PORTAL_STATE", "/var/lib/ads-b-multi-portal-feeder"))
RUN_DIR = STATE_DIR / "run"
JSON_DIR = RUN_DIR / "json"
WEBROOT = Path(os.environ.get("ADSB_MULTI_PORTAL_WEBROOT", "/var/www/ads-b-multi-portal-feeder"))
DECODER_BIN = os.environ.get("ADSB_MULTI_PORTAL_DECODER_BIN", "readsb")
BIND_HOST = os.environ.get("ADSB_MULTI_PORTAL_HOST", "0.0.0.0")
BIND_PORT = int(os.environ.get("ADSB_MULTI_PORTAL_PORT", "8080") or "8080")
BEAST_PORT = 30005

stop_event = threading.Event()
decoder_proc = None
decoder_started_at = 0.0
relay_states = {}


def log(message):
    print(f"ads-b-multi-portal-feeder: {message}", flush=True)


def env_flag(name, default=False):
    value = os.environ.get(name, "")
    if not value:
        return default
    return value.strip().lower() in ("1", "true", "yes", "on")


def decoder_help():
    try:
        proc = subprocess.run([DECODER_BIN, "--help"], capture_output=True, text=True, timeout=10)
        return (proc.stdout or "") + (proc.stderr or "")
    except Exception:
        return ""


def build_decoder_args(help_text):
    args = [DECODER_BIN]
    # Network outputs (verified against the binary's own --help so a
    # renamed flag can never make the decoder refuse to start).
    flag_ports = [
        ("--net-bo-port", BEAST_PORT),      # Beast binary output (feeder relays read this)
        ("--net-sbs-port", 30003),          # BaseStation/SBS output
        ("--net-raw-port", 30002),          # Raw output
        ("--net-bi-port", 30004),           # Beast binary input
        ("--net-verbatim", None),
        ("--net-heartbeat", "60"),
        ("--net-ro-size", "0"),
        ("--net-ro-interval", "0.2"),
    ]
    for flag, value in flag_ports:
        if flag in help_text:
            args.append(flag)
            if value is not None:
                args.append(str(value))
    # JSON output directory read back by the HTTP server.
    JSON_DIR.mkdir(parents=True, exist_ok=True)
    if "--json-location" in help_text:
        args += ["--json-location", str(JSON_DIR)]
    if "--json-rate" in help_text:
        args += ["--json-rate", "1000"]
    if "--write-json" in help_text:
        args.append("--write-json")
    if "--lat" in help_text and os.environ.get("ADSB_MULTI_PORTAL_LAT"):
        args += ["--lat", os.environ["ADSB_MULTI_PORTAL_LAT"]]
    if "--lon" in help_text and os.environ.get("ADSB_MULTI_PORTAL_LON"):
        args += ["--lon", os.environ["ADSB_MULTI_PORTAL_LON"]]
    # Receiver device selection (only what the operator configured).
    device = os.environ.get("ADSB_MULTI_PORTAL_DEVICE_INDEX", "")
    if device and "--device-index" in help_text:
        args += ["--device-index", device]
    elif device and "--device" in help_text:
        args += ["--device", device]
    if os.environ.get("ADSB_MULTI_PORTAL_GAIN") and "--gain" in help_text:
        args += ["--gain", os.environ["ADSB_MULTI_PORTAL_GAIN"]]
    if os.environ.get("ADSB_MULTI_PORTAL_PPM") and "--ppm" in help_text:
        args += ["--ppm", os.environ["ADSB_MULTI_PORTAL_PPM"]]
    if "--freq" in help_text:
        args += ["--freq", "1090"]
    return args


def supervise_decoder(help_text):
    global decoder_proc, decoder_started_at
    args = build_decoder_args(help_text)
    log_file = open(RUN_DIR / "decoder.log", "ab", buffering=0)
    while not stop_event.is_set():
        try:
            decoder_proc = subprocess.Popen(args, stdout=log_file, stderr=subprocess.STDOUT)
            decoder_started_at = time.time()
            log(f"decoder started (pid {decoder_proc.pid}): {' '.join(args[1:])}")
        except Exception as exc:  # binary missing etc.; keep UI up, retry slowly
            log(f"decoder failed to start: {exc}")
            stop_event.wait(10)
            continue
        while not stop_event.is_set():
            if decoder_proc.poll() is not None:
                break
            stop_event.wait(1)
        if stop_event.is_set():
            try:
                decoder_proc.terminate()
                decoder_proc.wait(timeout=5)
            except Exception:
                try:
                    decoder_proc.kill()
                except Exception:
                    pass
            break
        log(f"decoder exited (rc={decoder_proc.returncode}); restarting in 2s")
        stop_event.wait(2)


def relay_loop(name, host, port, uuid="", extra=b""):
    relay_states[name] = {"host": host, "port": port, "connected": False, "bytes_sent": 0}
    while not stop_event.is_set():
        sock = None
        try:
            sock = socket.create_connection((host, port), timeout=10)
            sock.settimeout(30)
            if uuid:
                sock.sendall((uuid + "\n").encode())
            relay_states[name]["connected"] = True
            log(f"relay {name}: connected to {host}:{port}")
            while not stop_event.is_set():
                data_sock = socket.create_connection(("127.0.0.1", BEAST_PORT), timeout=5)
                data_sock.settimeout(None)
                try:
                    while not stop_event.is_set():
                        chunk = data_sock.recv(65536)
                        if not chunk:
                            break
                        if extra:
                            chunk = extra + chunk
                        sock.sendall(chunk)
                        relay_states[name]["bytes_sent"] += len(chunk)
                finally:
                    data_sock.close()
                log(f"relay {name}: decoder stream dropped; reconnecting")
                stop_event.wait(2)
        except Exception as exc:
            relay_states[name]["connected"] = False
            log(f"relay {name}: {exc} (retrying in 10s)")
            stop_event.wait(10)
        finally:
            if sock is not None:
                try:
                    sock.close()
                except Exception:
                    pass


# name, enabled env, host env (default), port env (default), uuid env
RELAYS = [
    ("adsbexchange", "ADSB_EXCHANGE_ENABLED", "ADSB_EXCHANGE_HOST", "feed.adsbexchange.com",
     "ADSB_EXCHANGE_PORT", 30004, "ADSB_EXCHANGE_UUID"),
    ("adsbfi", "ADSBFI_ENABLED", "ADSBFI_HOST", "feed.adsb.fi",
     "ADSBFI_PORT", 30004, ""),
    ("adsbhub", "ADSBHUB_ENABLED", "ADSBHUB_HOST", "hub.adsbhub.org",
     "ADSBHUB_PORT", 30004, ""),
]


def start_relays():
    for name, enabled_env, host_env, host_default, port_env, port_default, uuid_env in RELAYS:
        if not env_flag(enabled_env):
            continue
        host = os.environ.get(host_env, host_default)
        try:
            port = int(os.environ.get(port_env, str(port_default)))
        except ValueError:
            port = port_default
        uuid = os.environ.get(uuid_env, "") if uuid_env else ""
        thread = threading.Thread(
            target=relay_loop, args=(name, host, port, uuid), daemon=True, name=f"relay-{name}"
        )
        thread.start()
        log(f"relay {name}: enabled ({host}:{port})")


def start_optional_binaries():
    """Run operator-supplied proprietary feeder binaries, if configured.

    FlightRadar24 (fr24feed) and FlightAware (piaware) and Radarbox
    (rbfeeder) are account-bound vendor downloads, not distro packages,
    so they are deliberately not bundled. When the operator places one
    and points FR24_BIN / PIAWARE_BIN / RBFEEDER_BIN at it (with the
    matching key env set), it is started alongside the decoder.
    """
    specs = [
        ("fr24feed", "FR24_BIN", ["--fr24key", os.environ.get("FR24_KEY", "")]),
        ("piaware", "PIAWARE_BIN", []),
        ("rbfeeder", "RBFEEDER_BIN", ["--key", os.environ.get("RADARBOX_KEY", "")]),
    ]
    for name, bin_env, extra_args in specs:
        binary = os.environ.get(bin_env, "")
        if not binary or not Path(binary).is_file() or not os.access(binary, os.X_OK):
            continue
        argv = [binary] + [a for a in extra_args if a]
        try:
            proc = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
            log(f"{name}: started operator binary (pid {proc.pid})")
        except Exception as exc:
            log(f"{name}: failed to start operator binary at {binary}: {exc}")


def empty_aircraft():
    return {"now": int(time.time()), "messages": 0, "aircraft": []}


def load_aircraft():
    path = JSON_DIR / "aircraft.json"
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return empty_aircraft()


FALLBACK_INDEX = b"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>ADS-B Multi Portal Feeder</title></head>
<body><h1>ADS-B Multi Portal Feeder</h1>
<p>Decoder JSON is served at <a href="/data/aircraft.json">/data/aircraft.json</a>;
service status at <a href="/status.json">/status.json</a>.</p>
</body></html>
"""


class Handler(BaseHTTPRequestHandler):
    server_version = "AdsBMultiPortalFeeder/1.0"

    def log_message(self, fmt, *args):  # keep the journal readable
        pass

    def send_bytes(self, code, body, content_type="text/plain; charset=utf-8"):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        self.handle_request()

    def do_HEAD(self):
        self.handle_request()

    def handle_request(self):
        path = self.path.split("?", 1)[0]
        if path in ("/healthz",):
            self.send_bytes(200, b"ok\n")
            return
        if path == "/status.json":
            aircraft = load_aircraft()
            payload = {
                "service": "ads-b-multi-portal-feeder",
                "uptime_seconds": int(time.time() - decoder_started_at) if decoder_started_at else 0,
                "decoder_running": bool(decoder_proc and decoder_proc.poll() is None),
                "decoder_bin": DECODER_BIN,
                "json_messages": aircraft.get("messages", 0),
                "aircraft_tracked": len(aircraft.get("aircraft", [])),
                "relays": relay_states,
            }
            self.send_bytes(200, json.dumps(payload).encode(), "application/json")
            return
        if path in ("/", "/index.html"):
            index = WEBROOT / "index.html"
            if index.is_file():
                self.send_bytes(200, index.read_bytes(), "text/html; charset=utf-8")
            else:
                self.send_bytes(200, FALLBACK_INDEX, "text/html; charset=utf-8")
            return
        if path == "/data/aircraft.json":
            path_file = JSON_DIR / "aircraft.json"
            if path_file.is_file():
                self.send_bytes(200, path_file.read_bytes(), "application/json")
            else:
                self.send_bytes(200, json.dumps(empty_aircraft()).encode(), "application/json")
            return
        if path.startswith("/data/"):
            # Basename only: no directory traversal out of the JSON dir.
            name = Path(path).name
            candidate = JSON_DIR / name
            if name and candidate.is_file() and JSON_DIR in candidate.resolve().parents:
                self.send_bytes(200, candidate.read_bytes(), "application/json")
            else:
                self.send_bytes(404, b"not found\n")
            return
        self.send_bytes(404, b"not found\n")


def handle_signal(signum, frame):
    stop_event.set()


def main():
    parser = argparse.ArgumentParser(description="ADS-B Multi Portal Feeder")
    parser.add_argument("--version", action="store_true", help="print version and exit")
    parser.add_argument("--check", action="store_true", help="verify the decoder binary and exit")
    args = parser.parse_args()
    if args.version:
        print("ads-b-multi-portal-feeder 1.0 (native readsb decoder)")
        return 0
    if args.check:
        binary = shutil.which(DECODER_BIN)
        if not binary:
            print(f"decoder binary not found: {DECODER_BIN}", file=sys.stderr)
            return 1
        print(f"ok: {binary}")
        return 0

    if not (0 < BIND_PORT < 65536):
        print(f"invalid ADSB_MULTI_PORTAL_PORT: {BIND_PORT}", file=sys.stderr)
        return 1
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    JSON_DIR.mkdir(parents=True, exist_ok=True)

    help_text = decoder_help()
    if not help_text:
        log(f"warning: could not read {DECODER_BIN} --help; starting with minimal flags")

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    decoder_thread = threading.Thread(target=supervise_decoder, args=(help_text,), daemon=True)
    decoder_thread.start()
    start_relays()
    start_optional_binaries()

    server = ThreadingHTTPServer((BIND_HOST, BIND_PORT), Handler)
    log(f"serving HTTP on {BIND_HOST}:{BIND_PORT} (decoder beast output on 127.0.0.1:{BEAST_PORT})")
    try:
        while not stop_event.is_set():
            server.timeout = 0.5
            server.handle_request()
    finally:
        stop_event.set()
        server.server_close()
    decoder_thread.join(timeout=10)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF
chmod 0755 "$ADSB_MULTI_PORTAL_LAUNCHER"

if ! "$ADSB_MULTI_PORTAL_LAUNCHER" --check >/dev/null 2>&1; then
  msg_error "ADS-B Multi Portal Feeder runtime check failed (readsb decoder missing?)."
  exit 1
fi
msg_ok "Wrote ADS-B Multi Portal Feeder launcher"

msg_info "Writing ADS-B Multi Portal Feeder Web UI"
cat <<'EOF' >"${ADSB_MULTI_PORTAL_WEBROOT}/index.html"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>ADS-B Multi Portal Feeder</title>
<style>
body{font-family:system-ui,sans-serif;margin:2rem;background:#0f1419;color:#d6deeb}
table{border-collapse:collapse;margin-top:1rem}
th,td{border:1px solid #26313d;padding:.35rem .6rem;text-align:left}
th{background:#16202b}
a{color:#7dd3fc}
</style>
</head>
<body>
<h1>ADS-B Multi Portal Feeder</h1>
<p id="summary">Loading aircraft data&hellip;</p>
<p>Decoder JSON: <a href="/data/aircraft.json">/data/aircraft.json</a> &middot;
Service status: <a href="/status.json">/status.json</a></p>
<table>
<thead><tr><th>ICAO</th><th>Callsign</th><th>Altitude (ft)</th><th>Speed (kt)</th><th>Latitude</th><th>Longitude</th></tr></thead>
<tbody id="rows"></tbody>
</table>
<script>
async function refresh() {
  try {
    const r = await fetch('/data/aircraft.json', {cache: 'no-store'});
    const d = await r.json();
    const list = d.aircraft || [];
    document.getElementById('summary').textContent =
      list.length + ' aircraft tracked (' + (d.messages || 0) + ' messages)';
    const rows = document.getElementById('rows');
    rows.replaceChildren();
    for (const a of list) {
      const tr = document.createElement('tr');
      for (const v of [a.hex || '', (a.flight || '').trim(), a.alt_baro ?? '',
                       a.gs ?? '', a.lat ?? '', a.lon ?? '']) {
        const td = document.createElement('td');
        td.textContent = v;
        tr.appendChild(td);
      }
      rows.appendChild(tr);
    }
  } catch (e) {
    document.getElementById('summary').textContent = 'Waiting for decoder data...';
  }
}
refresh();
setInterval(refresh, 5000);
</script>
</body>
</html>
EOF
chmod 0644 "${ADSB_MULTI_PORTAL_WEBROOT}/index.html"
msg_ok "Wrote ADS-B Multi Portal Feeder Web UI"

msg_info "Seeding ADS-B Multi Portal Feeder service environment"
if [[ -s "$ADSB_MULTI_PORTAL_ENV_FILE" ]]; then
  msg_info "Existing ${ADSB_MULTI_PORTAL_ENV_FILE} preserved; bind and feeder settings not regenerated"
else
  install -d -m 0700 "$ADSB_MULTI_PORTAL_DIR"
  (
    umask 077
    cat >"$ADSB_MULTI_PORTAL_ENV_FILE" <<EOF
# ADS-B Multi Portal Feeder service environment (systemd EnvironmentFile, mode 0600).
# Apply edits with: systemctl restart ads-b-multi-portal-feeder
# WARNING: the HTTP UI on this port speaks plain HTTP and has no
# authentication. Keep it on a trusted LAN or behind a reverse proxy;
# never expose it raw to the internet.
ADSB_MULTI_PORTAL_HOST=${ADSB_MULTI_PORTAL_HOST}
ADSB_MULTI_PORTAL_PORT=${ADSB_MULTI_PORTAL_PORT}
# Decoder (readsb) receiver settings; empty = autodetect first RTL-SDR.
ADSB_MULTI_PORTAL_DEVICE_INDEX=
ADSB_MULTI_PORTAL_GAIN=
ADSB_MULTI_PORTAL_PPM=
# Receiver position for MLAT/multilateration portals (decimal degrees).
ADSB_MULTI_PORTAL_LAT=
ADSB_MULTI_PORTAL_LON=
# --- Aggregator relays (decoder Beast output, TCP) -------------------
# Enable each portal you feed, with your own credentials. Relay
# endpoints are overridable via the *_HOST / *_PORT variables.
ADSB_EXCHANGE_ENABLED=0
ADSB_EXCHANGE_UUID=
ADSB_EXCHANGE_HOST=feed.adsbexchange.com
ADSB_EXCHANGE_PORT=30004
ADSBFI_ENABLED=0
ADSBFI_HOST=feed.adsb.fi
ADSBFI_PORT=30004
ADSBHUB_ENABLED=0
ADSBHUB_HOST=hub.adsbhub.org
ADSBHUB_PORT=30004
# --- Optional operator-supplied proprietary feeder binaries ----------
# FlightRadar24 / FlightAware / Radarbox feed clients are account-bound
# vendor downloads and are NOT installed by this script. Download one
# yourself, then point *_BIN at it (and set its key) to run it alongside
# the decoder under this service.
FR24_BIN=
FR24_KEY=
PIAWARE_BIN=
RADARBOX_KEY=
RBFEEDER_BIN=
EOF
  )
  chmod 600 "$ADSB_MULTI_PORTAL_ENV_FILE"
  msg_ok "Wrote ${ADSB_MULTI_PORTAL_ENV_FILE} (mode 0600)"
fi
chmod 600 "$ADSB_MULTI_PORTAL_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/ads-b-multi-portal-feeder.service
[Unit]
Description=ADS-B Multi Portal Feeder (readsb decoder + JSON UI)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${ADSB_MULTI_PORTAL_USER}
EnvironmentFile=${ADSB_MULTI_PORTAL_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${ADSB_MULTI_PORTAL_LAUNCHER}
WorkingDirectory=${ADSB_MULTI_PORTAL_STATE}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q ads-b-multi-portal-feeder
systemctl restart ads-b-multi-portal-feeder
msg_ok "Created Service"

msg_info "Waiting for ADS-B Multi Portal Feeder health probe"
if ! adsb_multi_portal_wait_for_health; then
  msg_error "ADS-B Multi Portal Feeder did not pass the /healthz probe within 180 seconds on $(adsb_multi_portal_env_host):$(adsb_multi_portal_env_port). Check: journalctl -u ads-b-multi-portal-feeder"
  exit 1
fi
msg_ok "ADS-B Multi Portal Feeder health probe passed"

if command -v lsusb >/dev/null 2>&1; then
  msg_info "USB devices visible in this container:"
  lsusb 2>/dev/null | sed 's/^/  /' || true
  msg_info "Note: aircraft reception needs an RTL-SDR (RTL2832U) dongle passed through to this container (Proxmox LXC USB passthrough: device cgroup/allow rules, or a network SDR). Without one the UI still serves, but the aircraft list stays empty. The decoder also accepts network receivers via the Beast ports (30004 input / 30005 output)."
fi
msg_info "Note: FlightRadar24, FlightAware and Radarbox feed via their own account-bound vendor binaries, which are not installed here; see the FR24_BIN / PIAWARE_BIN / RBFEEDER_BIN hooks in ${ADSB_MULTI_PORTAL_ENV_FILE}. Aggregator relays (ADS-B Exchange, adsb.fi, ADSBHub) are enabled per-portal in the same file."
msg_info "Outputs when a dongle is attached: HTTP UI on port $(adsb_multi_portal_env_port), decoder JSON at /data/aircraft.json, raw TCP 30002, SBS/BaseStation TCP 30003, Beast input TCP 30004, Beast output TCP 30005."

motd_ssh
customize
cleanup_lxc
