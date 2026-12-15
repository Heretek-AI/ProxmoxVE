#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Lookyloo/lookyloo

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
  tcl \
  git \
  curl \
  ca-certificates \
  python3 \
  python3-dev \
  python3-venv \
  libmagic1 \
  libnss3 \
  libnspr4 \
  libatk1.0-0 \
  libatk-bridge2.0-0 \
  libcups2 \
  libxkbcommon0 \
  libxdamage1 \
  libxcomposite1 \
  libxfixes3 \
  libxrandr2 \
  libgbm1 \
  libpango-1.0-0 \
  libcairo2 \
  libasound2 \
  libatspi2.0-0
msg_ok "Installed Dependencies"

# Debian 13 ships Python 3.13, inside upstream's supported range
# (requires-python >=3.11,<3.16, docs recommend 3.12 as the starting
# point and list 3.13 as supported), so Poetry uses the system python3
# and no uv-managed interpreter is needed.

msg_info "Creating lookyloo service user"
if ! id lookyloo >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /home/lookyloo --shell /bin/bash lookyloo
fi
msg_ok "Created lookyloo service user"

# Valkey is required at major 8 (the shipped cache/run_redis.sh refuses
# v7). Upstream builds it from source as a sibling checkout of the
# lookyloo repo: ../../valkey/src/valkey-server relative to cache/.
msg_info "Building Valkey 8.0 (Patience)"
VALKEY_VERSION_FILE="$HOME/.valkey"
VALKEY_NEW_VERSION=""
if [[ ! -x /opt/valkey/src/valkey-server ]]; then
  if [[ ! -d /opt/valkey/.git ]]; then
    $STD git clone --depth 1 --branch 8.0 https://github.com/valkey-io/valkey.git /opt/valkey
  fi
  VALKEY_NEW_VERSION="$(git -C /opt/valkey rev-parse HEAD 2>/dev/null || true)"
  $STD make -C /opt/valkey -j"$(nproc)"
  msg_ok "Built Valkey"
else
  msg_ok "Valkey binary already present"
fi

# fetch_and_deploy_gh_release records the new version in ~/.lookyloo
# immediately. Hold it back until poetry install and the first service
# start below succeed, so a failed install is retried instead of being
# mistaken for a completed one.
fetch_and_deploy_gh_release "lookyloo" "Lookyloo/lookyloo" "tarball"

LOOKYLOO_VERSION_FILE="$HOME/.lookyloo"
LOOKYLOO_NEW_VERSION=""
if [[ -f "$LOOKYLOO_VERSION_FILE" ]]; then
  LOOKYLOO_NEW_VERSION="$(cat "$LOOKYLOO_VERSION_FILE")"
  rm -f "$LOOKYLOO_VERSION_FILE"
fi

msg_info "Configuring ${APP:-Lookyloo}"
mkdir -p /opt/lookyloo/cache /opt/lookyloo/indexing /opt/lookyloo/scraped \
  /opt/lookyloo/logs /opt/lookyloo/user_agents /opt/lookyloo/known_content_user \
  /opt/lookyloo/archived_captures /opt/lookyloo/discarded_captures \
  /opt/lookyloo/website/logs
printf "%s\n" "LOOKYLOO_HOME='/opt/lookyloo'" >/opt/lookyloo/.env
if [[ ! -f /opt/lookyloo/config/generic.json && -f /opt/lookyloo/config/generic.json.sample ]]; then
  cp /opt/lookyloo/config/generic.json.sample /opt/lookyloo/config/generic.json
fi
if [[ ! -f /opt/lookyloo/config/modules.json && -f /opt/lookyloo/config/modules.json.sample ]]; then
  cp /opt/lookyloo/config/modules.json.sample /opt/lookyloo/config/modules.json
fi
# Pin the shipped config to this container: listen on all interfaces on
# the upstream default port 5100, and point public_domain at the CT IP
# so generated links work without a DNS name. Edit config/generic.json
# afterwards for public_domain, auth or proxy settings.
# Caveat: upstream builds share/comparator links (og:url, og:image) as
# https://{public_domain}/tree/... with no port, so resolving them
# needs an HTTPS reverse proxy on port 443 serving public_domain in
# front of this container; direct http://<IP>:5100 access works
# regardless. Changing public_domain alone cannot fix the scheme/port.
if [[ -f /opt/lookyloo/config/generic.json ]] && command -v python3 >/dev/null 2>&1; then
  LOCAL_IP_VALUE="${LOCAL_IP:-$(hostname -I | awk '{print $1}')}"
  python3 - <<PYEOF
import json
from pathlib import Path

path = Path("/opt/lookyloo/config/generic.json")
data = json.loads(path.read_text(encoding="utf-8"))
data["website_listen_ip"] = "0.0.0.0"
data["website_listen_port"] = 5100
data["public_domain"] = "${LOCAL_IP_VALUE}"
data["public_instance"] = False
# Keep the full-text kvrocks indexer off: it needs a separate kvrocks
# sibling build that this installer deliberately does not ship.
data["index_everything"] = False
data["kvrocks_index"] = False
path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PYEOF
fi
chown -R lookyloo:lookyloo /opt/lookyloo
msg_ok "Configured ${APP:-Lookyloo}"

msg_info "Installing Poetry"
runuser -u lookyloo -- bash -c 'curl -fsSL --proto "=https" --proto-redir "=https" --tlsv1.2 https://install.python-poetry.org | python3 -'
msg_ok "Installed Poetry"

# Poetry in-project venv keeps the interpreter and browsers inside
# /opt/lookyloo/.venv, matching the Dockerfile layout. Playwright
# system libraries come from the apt packages above (the same list
# playwright install-deps installs); this script deliberately does not
# run playwright install-deps itself so updates stay reproducible.
msg_info "Installing ${APP:-Lookyloo} (Patience)"
runuser -u lookyloo -- env HOME=/home/lookyloo PATH=/home/lookyloo/.local/bin:/usr/local/bin:/usr/bin:/bin bash -c 'set -e; cd /opt/lookyloo; poetry config virtualenvs.in-project true; poetry install; poetry run playwright install; poetry run tools/validate_config_files.py --update; poetry run tools/validate_config_files.py --check; poetry run tools/3rdparty.py'

# Upstream tools/3rdparty.py saves each CDN response without checking
# its HTTP status, so a transient CDN error page is saved as the
# asset while the script exits 0; SRI hashing and the root-page probe
# would still pass and the version marker would record a broken
# install. Validate the downloaded files before SRI generation and
# version markers. A rerun re-runs tools/3rdparty.py, which
# unconditionally re-downloads and overwrites every asset.
msg_info "Validating vendor assets"
python3 - <<'PYEOF'
import pathlib
import sys

base = pathlib.Path("/opt/lookyloo/website/web/static/vendor")
assets = (
    "d3.min.js jquery.min.js datatables.min.js"
    " datatables.min.css jquery.json-viewer.js jquery.json-viewer.css"
).split()
bad = []
for name in assets:
    path = base / name
    try:
        data = path.read_bytes()
    except OSError:
        bad.append(f"{name}: missing")
        continue
    if len(data) < 200:
        bad.append(f"{name}: suspiciously small ({len(data)} bytes)")
    elif data.lstrip()[:1] == b"<":
        bad.append(f"{name}: looks like an HTML error page")
if bad:
    print("vendor asset validation failed: " + "; ".join(bad), file=sys.stderr)
    sys.exit(1)
PYEOF
msg_ok "Vendor assets valid"

runuser -u lookyloo -- env HOME=/home/lookyloo PATH=/home/lookyloo/.local/bin:/usr/local/bin:/usr/bin:/bin bash -c 'set -e; cd /opt/lookyloo; poetry run tools/generate_sri.py'
msg_ok "Installed ${APP:-Lookyloo}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/lookyloo.service
[Unit]
Description=Lookyloo website capture and analysis
Documentation=https://www.lookyloo.eu/docs/main/
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=lookyloo
Group=lookyloo
WorkingDirectory=/opt/lookyloo
Environment=HOME=/home/lookyloo
Environment=PATH=/home/lookyloo/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/bin/bash -c "exec /home/lookyloo/.local/bin/poetry run start"
ExecStop=/bin/bash -c "exec /home/lookyloo/.local/bin/poetry run stop"
Restart=on-failure
RestartSec=5
StandardOutput=append:/var/log/lookyloo_message.log
StandardError=append:/var/log/lookyloo_error.log

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now lookyloo
msg_ok "Created Service"

msg_info "Waiting for ${APP:-Lookyloo} to become healthy"
LOOKYLOO_HEALTHY=""
LOOKYLOO_HEALTH_DEADLINE=$((SECONDS + 120))
while ((SECONDS < LOOKYLOO_HEALTH_DEADLINE)); do
  LOOKYLOO_TIME_LEFT=$((LOOKYLOO_HEALTH_DEADLINE - SECONDS))
  if ((LOOKYLOO_TIME_LEFT <= 0)); then
    break
  fi
  LOOKYLOO_CURL_MAX_TIME=5
  if ((LOOKYLOO_TIME_LEFT < LOOKYLOO_CURL_MAX_TIME)); then
    LOOKYLOO_CURL_MAX_TIME=$LOOKYLOO_TIME_LEFT
  fi
  # Loopback-only probe of the plain-HTTP listener installed above;
  # pin the protocol so a future redirect flag cannot downgrade it.
  if curl --proto '=http' -fsS --connect-timeout 2 --max-time "${LOOKYLOO_CURL_MAX_TIME}" "http://127.0.0.1:5100/" >/dev/null 2>&1; then
    LOOKYLOO_HEALTHY="yes"
    break
  fi
  if ((LOOKYLOO_TIME_LEFT > 1)); then
    sleep 1
  fi
done
if [[ -z "$LOOKYLOO_HEALTHY" ]]; then
  msg_error "${APP:-Lookyloo} did not become healthy on port 5100 within 120 seconds. Check: journalctl -u lookyloo"
  exit 1
fi
msg_ok "${APP:-Lookyloo} is healthy"

# Poetry install, Playwright browsers and first start succeeded:
# record the deployed versions now (see fetch hold-back above).
if [[ -n "$LOOKYLOO_NEW_VERSION" ]]; then
  printf '%s\n' "$LOOKYLOO_NEW_VERSION" >"$LOOKYLOO_VERSION_FILE"
fi
if [[ -n "$VALKEY_NEW_VERSION" ]]; then
  printf '%s\n' "$VALKEY_NEW_VERSION" >"$VALKEY_VERSION_FILE"
fi

motd_ssh
customize
cleanup_lxc
