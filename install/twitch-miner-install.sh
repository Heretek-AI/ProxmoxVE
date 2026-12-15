#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rdavydov/Twitch-Channel-Points-Miner-v2

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/ztnet-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# POLICY (deliberate): the miner logs in to Twitch as the operator and
# acts on their account (watches streams, claims bonuses/drops,
# optionally places channel-point predictions). This PORT is
# rdavydov/Twitch-Channel-Points-Miner-v2 — the successor its upstream
# (Tkd-Alex/...-v2, now unmaintained) README directs users to — pinned
# to the 2.0.7 tag/commit below (fresh installs never track "latest").
# Credentials are NEVER collected at install time: the pinned tag has
# no config.json support at all (its only settings surface is the
# run.py code file you edit), password login is device-code OAuth,
# and the miner does not read credentials from the environment. So the
# installer writes NO real credentials and creates the systemd service
# but does NOT enable or start it. The service additionally refuses to
# start without a pre-seeded cookie (see the wrapper below), so
# enabling it by accident cannot trigger an interactive login.
# After install the operator, inside the container:
#   1. edits /opt/twitch-miner/run.py (your-twitch-username placeholder,
#      streamer list), noting run.py is code, not config;
#   2. runs once interactively (see footer/JSON notes) to create
#      cookies/<username>.pkl via Twitch device-code activation;
#   3. puts TWITCH_USERNAME=<name> (only, never a password) in
#      /etc/twitch-miner/twitch-miner.env (mode 0600), then
#      `systemctl enable --now twitch-miner`.
# TWITCH_MINER_VERSION may be preset (e.g. unattended/reproducible
# installs); it defaults to the pin below.
TWITCH_MINER_VERSION="${TWITCH_MINER_VERSION:-2.0.7}"
if [[ ! "${TWITCH_MINER_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid TWITCH_MINER_VERSION value: $TWITCH_MINER_VERSION"
  exit 1
fi
# Tag -> commit the install must resolve to (master head at 2.0.7).
TWITCH_MINER_COMMIT="8a35f87cd5345074003c7f6eedb48aedadc3b9b3"
if [[ "${TWITCH_MINER_VERSION}" != "2.0.7" ]]; then
  TWITCH_MINER_COMMIT=""
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  python3 \
  python3-dev \
  python3-pip \
  python3-venv
msg_ok "Installed Dependencies"

msg_info "Creating Twitch Miner User"
id twitch-miner &>/dev/null || useradd -m -d /opt/twitch-miner -s /usr/sbin/nologin twitch-miner
msg_ok "Created Twitch Miner User"

msg_info "Cloning Twitch Channel Points Miner ${TWITCH_MINER_VERSION}"
$STD git clone --branch "${TWITCH_MINER_VERSION}" --depth 1 \
  https://github.com/rdavydov/Twitch-Channel-Points-Miner-v2.git /opt/twitch-miner/app
cd /opt/twitch-miner/app || exit 1
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ -n "${TWITCH_MINER_COMMIT}" && "${CLONED_COMMIT}" != "${TWITCH_MINER_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${TWITCH_MINER_VERSION} commit ${TWITCH_MINER_COMMIT}!"
  exit 1
fi
msg_ok "Cloned Twitch Channel Points Miner ${TWITCH_MINER_VERSION}"

msg_info "Installing Python Dependencies"
# The pinned tag's requirements.txt is unpinned (that is upstream's
# only dependency surface: no lockfile, no hashes). Build a venv as
# the service user so every file it writes afterwards is service-owned.
$STD runuser -u twitch-miner -- python3 -m venv /opt/twitch-miner/venv
$STD runuser -u twitch-miner -- /opt/twitch-miner/venv/bin/pip install \
  --disable-pip-version-check --no-cache-dir -r /opt/twitch-miner/app/requirements.txt
msg_ok "Installed Python Dependencies"

msg_info "Writing Miner Configuration Template"
# run.py IS the configuration (upstream has no config.json/CLI config):
# seed it from upstream example.py verbatim (placeholder username,
# example streamers — edit before first run), and keep a pristine copy
# of the example so updates can restore future templates if needed.
# run.py must not be world-writable but holds no secret by itself.
if [[ ! -e /opt/twitch-miner/app/run.py ]]; then
  cp /opt/twitch-miner/app/example.py /opt/twitch-miner/app/run.py
  # example.py seeds Matrix(...) with placeholder credentials for
  # matrix.org; Matrix.__init__ POSTs a login request (no timeout, no
  # exception handling) before Twitch login even starts, so a matrix.org
  # failure/hang breaks first-run startup. Seed matrix=None instead
  # (LoggerSettings skips Matrix output when it is None): Matrix stays
  # opt-in. Fail closed if the seeded file does not carry the fix.
  python3 - <<'PYEOF'
import pathlib
import re

p = pathlib.Path("/opt/twitch-miner/app/run.py")
s = p.read_text()
s2 = re.sub(r"matrix=Matrix\(.*?\),\s*\n", "matrix=None,  # Matrix notifications are opt-in; configure a Matrix client here if wanted\n", s, count=1, flags=re.S)
if s2 == s or "matrix=None" not in s2:
    raise SystemExit("failed to disable seeded Matrix login in run.py")
p.write_text(s2)
PYEOF
fi
mkdir -p /opt/twitch-miner/app/cookies /opt/twitch-miner/app/logs /opt/twitch-miner/app/analytics
chown -R twitch-miner:twitch-miner /opt/twitch-miner
chmod 0755 /opt/twitch-miner/app/run.py
msg_ok "Wrote Miner Configuration Template"

msg_info "Writing Headless Startup Guard"
# The pinned miner prompts interactively ONLY at first login: with no
# cookies/<username>.pkl it runs the Twitch device-code flow (prints a
# code for twitch.tv/activate, then waits). A systemd service has no
# TTY, so that prompt can never be answered. Refuse to start until the
# operator completed the manual interactive login once (see footer);
# allow an explicit override for operators who prefer the prompt.
cat <<'EOF' >/opt/twitch-miner/start.sh
#!/usr/bin/env bash
# Headless guard for twitch-miner.service (see install comments).
set -u
cd /opt/twitch-miner/app || exit 1
if [[ "${TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN:-0}" != "1" ]]; then
  # Upstream selects cookies/<username>.pkl from the run.py constructor
  # argument, not from the environment. Resolve the account(s) run.py
  # actually constructs TwitchChannelPointsMiner with — a literal
  # username=... keyword, a literal positional string, or a qualified
  # module.TwitchChannelPointsMiner(...) call — and require a cookie
  # for each. Anything else (a variable or other expression, **kwargs,
  # no username argument, or no miner call at all) is UNRESOLVED and
  # refused: falling back to TWITCH_USERNAME could pass for a
  # different account than the one run.py will log in as (e.g.
  # username=name with name="bob" while TWITCH_USERNAME=alice), which
  # would silently start that account's interactive device-code login.
  RUN_USERNAMES="$(/opt/twitch-miner/venv/bin/python -c '
import ast, pathlib, sys
tree = ast.parse(pathlib.Path("/opt/twitch-miner/app/run.py").read_text())
usernames = []
unresolved = False
found = False
for node in ast.walk(tree):
    if not isinstance(node, ast.Call):
        continue
    func = node.func
    if isinstance(func, ast.Name):
        is_miner = func.id == "TwitchChannelPointsMiner"
    elif isinstance(func, ast.Attribute):
        is_miner = func.attr == "TwitchChannelPointsMiner"
    else:
        is_miner = False
    if not is_miner:
        continue
    found = True
    kw_expr = None
    for kw in node.keywords:
        if kw.arg == "username":
            kw_expr = kw.value
    pos_expr = node.args[0] if node.args else None
    if kw_expr is not None and pos_expr is not None:
        unresolved = True
        continue
    expr = kw_expr if kw_expr is not None else pos_expr
    if isinstance(expr, ast.Constant) and isinstance(expr.value, str) and expr.value:
        usernames.append(expr.value)
    else:
        unresolved = True
if unresolved or not found or not usernames:
    sys.exit(2)
for username in usernames:
    print(username)
' 2>/dev/null)"
  scan_status=$?
  if [[ "${scan_status}" -ne 0 || -z "${RUN_USERNAMES}" ]]; then
    echo "twitch-miner: could not resolve a literal username from a TwitchChannelPointsMiner(...) call in run.py; refusing to start rather than risk an interactive login for an unchecked account. Use a literal username in run.py (username=\"...\" or a positional string), or set TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN=1 in /etc/twitch-miner/twitch-miner.env to opt in explicitly." >&2
    exit 1
  fi
  while IFS= read -r COOKIE_USERNAME; do
    [[ -n "${COOKIE_USERNAME}" ]] || continue
    if [[ ! -f "/opt/twitch-miner/app/cookies/${COOKIE_USERNAME}.pkl" ]]; then
      echo "twitch-miner: no cookie for '${COOKIE_USERNAME}' (/opt/twitch-miner/app/cookies/${COOKIE_USERNAME}.pkl, the account configured in run.py); complete the manual interactive login first, or set TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN=1 in /etc/twitch-miner/twitch-miner.env." >&2
      exit 1
    fi
  done <<< "${RUN_USERNAMES}"
fi
exec /opt/twitch-miner/venv/bin/python run.py
EOF
chmod 0755 /opt/twitch-miner/start.sh
chown root:root /opt/twitch-miner/start.sh
msg_ok "Wrote Headless Startup Guard"

msg_info "Writing Credentials File (placeholder, no secrets)"
mkdir -p /etc/twitch-miner
# Credentials file is mode 0600 and contains NO password (device-code
# OAuth + cookie file are the credential; never add a password here).
# The operator fills TWITCH_USERNAME only after the manual login.
# The file is written unconditionally (install runs once on a fresh
# container), so no placeholder secret can survive from a prior state.
cat <<'EOF' >/etc/twitch-miner/twitch-miner.env
# Twitch Channel Points Miner credentials (mode 0600 — never commit).
# Set ONLY your Twitch username; never put a password in this file.
# Complete the manual interactive login first (see the installer
# footer / frontend notes), then: systemctl enable --now twitch-miner
TWITCH_USERNAME=
# NOTE: the startup guard resolves the account from the literal
# username in run.py (username="..." or a positional string); this
# variable alone does not authorize startup, and an unresolved
# run.py username expression is refused rather than checked against
# TWITCH_USERNAME.
# Set to 1 ONLY if you want the service itself to run the interactive
# device-code login prompt (requires a TTY on the service):
# TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN=0
EOF
chmod 0600 /etc/twitch-miner/twitch-miner.env
msg_ok "Wrote Credentials File"

msg_info "Creating Service (not enabled)"
cat <<'EOF' >/etc/systemd/system/twitch-miner.service
[Unit]
Description=Twitch Channel Points Miner (operator-configured; see /opt/twitch-miner/app/run.py)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=twitch-miner
Group=twitch-miner
WorkingDirectory=/opt/twitch-miner/app
EnvironmentFile=/etc/twitch-miner/twitch-miner.env
Environment=PYTHONUNBUFFERED=1
ExecStart=/opt/twitch-miner/start.sh
Restart=on-failure
RestartSec=10
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/opt/twitch-miner/app/cookies /opt/twitch-miner/app/logs /opt/twitch-miner/app/analytics

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/twitch-miner.service
$STD systemctl daemon-reload
# Deliberately NOT enabled and NOT started: no credentials exist yet
# and the miner must never run its interactive login unattended. The
# operator edits run.py, completes the manual login, sets
# TWITCH_USERNAME, then enables the service explicitly.
# Completion marker for update_script: VERSION + .installed-commit are
# written only after the pinned checkout, venv, config template,
# guard, env file and (disabled) service unit all succeeded.
printf '%s\n' "${TWITCH_MINER_VERSION}" >/opt/twitch-miner/VERSION
chmod 0644 /opt/twitch-miner/VERSION
chown root:root /opt/twitch-miner/VERSION
printf '%s\n' "${CLONED_COMMIT}" >/opt/twitch-miner/.installed-commit
chmod 0644 /opt/twitch-miner/.installed-commit
chown root:root /opt/twitch-miner/.installed-commit
msg_ok "Created Service (disabled; enable after manual login: systemctl enable --now twitch-miner)"

motd_ssh
customize
cleanup_lxc
