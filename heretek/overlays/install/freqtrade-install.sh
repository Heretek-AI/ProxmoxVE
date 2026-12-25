#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/freqtrade/freqtrade

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/freqtrade"
VENV_DIR="${APP_DIR}/venv"
USER_DATA_DIR="${APP_DIR}/user_data"
CONFIG_FILE="${USER_DATA_DIR}/config.json"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libffi-dev \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating Freqtrade User"
if ! id freqtrade >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${APP_DIR}" --shell /usr/sbin/nologin freqtrade
fi
mkdir -p "${APP_DIR}"
chown freqtrade:freqtrade "${APP_DIR}"
msg_ok "Created Freqtrade User"

# Pinned upstream release from PyPI (freqtrade/freqtrade 2026.11, the
# current stable tag at authoring time). Upstream's documented install
# path is a Python >= 3.12 venv plus `pip install freqtrade` followed
# by `freqtrade trade` (docs/installation); here uv provides the
# interpreter and the venv, exactly as upstream's setup.sh does.
# Managed Python lives under /opt/freqtrade (not /root) so the
# hardened service unit can execute it (ProtectHome).
FREQTRADE_VERSION="2026.11"
UV_PYTHON_INSTALL_DIR="${APP_DIR}/uv-python" PYTHON_VERSION="3.13" setup_uv

msg_info "Installing Freqtrade ${FREQTRADE_VERSION}"
UV_PYTHON_INSTALL_DIR="${APP_DIR}/uv-python" $STD uv venv --clear "${VENV_DIR}"
$STD uv pip install -p "${VENV_DIR}/bin/python" "freqtrade==${FREQTRADE_VERSION}"
if ! "${VENV_DIR}/bin/freqtrade" --version >/dev/null 2>&1; then
  msg_error "Installed Freqtrade does not run"
  exit 1
fi
msg_ok "Installed Freqtrade ${FREQTRADE_VERSION}"

msg_info "Installing FreqUI"
# FreqUI is not part of the pip package: upstream serves it from files
# inside the venv that its own `freqtrade install-ui` command downloads
# from the freqtrade/frequi GitHub release (docs/freq-ui). Running it
# here means the REST API on port 8080 serves the web UI directly.
if ! $STD "${VENV_DIR}/bin/freqtrade" install-ui; then
  msg_error "Failed to install FreqUI (freqtrade install-ui)"
  exit 1
fi
ui_index=""
for candidate in "${VENV_DIR}"/lib/python*/site-packages/freqtrade/rpc/api_server/ui/installed/index.html; do
  if [[ -f "${candidate}" ]]; then
    ui_index="${candidate}"
  fi
done
if [[ -z "${ui_index}" ]]; then
  msg_error "FreqUI files missing after install-ui (no index.html in the venv)"
  exit 1
fi
msg_ok "Installed FreqUI"

msg_info "Creating Freqtrade User Data"
mkdir -p "${USER_DATA_DIR}"
chown freqtrade:freqtrade "${USER_DATA_DIR}"
# Seeds user_data/{strategies,hyperopt,notebooks,...} including
# strategies/sample_strategy.py (SampleStrategy), upstream's sample
# strategy that the service below runs in dry-run mode.
runuser -u freqtrade -- env HOME="${APP_DIR}" \
  "${VENV_DIR}/bin/freqtrade" create-userdir --userdir "${USER_DATA_DIR}"
msg_ok "Created Freqtrade User Data"

msg_info "Creating Configuration"
# Secrets are generated guest-locally and never leave the container in
# this repository: the API password, the JWT signing key and the
# websocket token all live only in the mode-0600 config below (plus
# the operator copy of the login in /root/freqtrade-credentials).
# Create the file at mode 0600 owned by the service user BEFORE
# writing any secret: a plain redirection would create it at the
# inherited umask (0644 under the common 022) and leave it
# world-readable until a later chmod.
api_username="freqtrader"
api_password="$(openssl rand -hex 16)"
jwt_secret_key="$(openssl rand -hex 32)"
ws_token="$(openssl rand -hex 24)"
if [[ -z "${api_password}" || -z "${jwt_secret_key}" || -z "${ws_token}" ]]; then
  msg_error "Failed to generate Freqtrade API secrets"
  exit 1
fi
install -m 0600 -o freqtrade -g freqtrade /dev/null "${CONFIG_FILE}"
if ! jq -n \
  --arg jwt_secret_key "${jwt_secret_key}" \
  --arg ws_token "${ws_token}" \
  --arg api_username "${api_username}" \
  --arg api_password "${api_password}" \
  '{
    "$schema": "https://schema.freqtrade.io/schema.json",
    max_open_trades: 3,
    stake_currency: "USDT",
    stake_amount: 30,
    tradable_balance_ratio: 0.99,
    fiat_display_currency: "USD",
    timeframe: "5m",
    dry_run: true,
    dry_run_wallet: 1000,
    cancel_open_orders_on_exit: false,
    trading_mode: "spot",
    margin_mode: "",
    unfilledtimeout: {entry: 10, exit: 10, exit_timeout_count: 0, unit: "minutes"},
    entry_pricing: {
      price_side: "same",
      use_order_book: true,
      order_book_top: 1,
      price_last_balance: 0.0,
      check_depth_of_market: {enabled: false, bids_to_ask_delta: 1}
    },
    exit_pricing: {price_side: "same", use_order_book: true, order_book_top: 1},
    exchange: {
      name: "binance",
      key: "",
      secret: "",
      ccxt_config: {},
      ccxt_async_config: {},
      pair_whitelist: ["BTC/USDT", "ETH/USDT", "SOL/USDT", "XRP/USDT", "ADA/USDT"],
      pair_blacklist: []
    },
    pairlists: [{method: "StaticPairList"}],
    telegram: {enabled: false, token: "", chat_id: ""},
    api_server: {
      enabled: true,
      listen_ip_address: "0.0.0.0",
      listen_port: 8080,
      verbosity: "error",
      enable_openapi: false,
      jwt_secret_key: $jwt_secret_key,
      ws_token: $ws_token,
      CORS_origins: [],
      username: $api_username,
      password: $api_password
    },
    bot_name: "freqtrade",
    initial_state: "running",
    force_entry_enable: false,
    internals: {process_throttle_secs: 5},
    db_url: "sqlite:////opt/freqtrade/user_data/tradesv3.sqlite"
  }' >"${CONFIG_FILE}"; then
  msg_error "Failed to generate Freqtrade configuration (check jq)"
  exit 1
fi
chown -R freqtrade:freqtrade "${USER_DATA_DIR}"
chmod 0600 "${CONFIG_FILE}"
msg_ok "Created Configuration"

msg_info "Validating Configuration Offline"
# list-strategies validates the full config schema and loads
# SampleStrategy (including its TA-Lib/technical imports) without
# connecting to any exchange, so a broken config or venv fails the
# install here instead of at first service start.
validation_output="$(runuser -u freqtrade -- env HOME="${APP_DIR}" \
  "${VENV_DIR}/bin/freqtrade" list-strategies --config "${CONFIG_FILE}" 2>&1)" || {
    msg_error "Freqtrade configuration/strategy validation failed"
    echo "${validation_output}"
    exit 1
  }
if ! grep -q "SampleStrategy" <<<"${validation_output}"; then
  msg_error "SampleStrategy not found/loaded during validation"
  echo "${validation_output}"
  exit 1
fi
msg_ok "Validated Configuration"

msg_info "Creating Credentials File"
install -m 0600 /dev/null /root/freqtrade-credentials
cat <<EOF >/root/freqtrade-credentials
Freqtrade Credentials
=====================
FreqUI / REST API URL: <container-ip>:8080
API Username: ${api_username}
API Password: ${api_password}
Config: ${CONFIG_FILE} (mode 0600; also holds jwt_secret_key and ws_token)

The bot runs with dry_run=true and empty exchange keys: no real
orders are placed. Set your exchange key/secret and dry_run=false
in the config yourself before any live trading (backtest first).
EOF
chmod 0600 /root/freqtrade-credentials
msg_ok "Created Credentials File"

printf '%s\n' "${FREQTRADE_VERSION}" >"${HOME}/.freqtrade"
printf '%s\n' "${FREQTRADE_VERSION}" >"${APP_DIR}/VERSION"
chown freqtrade:freqtrade "${APP_DIR}/VERSION"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/freqtrade.service
[Unit]
Description=Freqtrade Crypto Trading Bot (dry-run by default)
Documentation=https://www.freqtrade.io/en/stable/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=freqtrade
Group=freqtrade
WorkingDirectory=/opt/freqtrade/user_data
Environment=HOME=/opt/freqtrade
Environment=PYTHONUNBUFFERED=1
ExecStart=/opt/freqtrade/venv/bin/freqtrade trade --config /opt/freqtrade/user_data/config.json --strategy SampleStrategy
Restart=on-failure
RestartSec=10
SyslogIdentifier=freqtrade
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/opt/freqtrade/user_data
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now freqtrade
msg_ok "Created Service"

# Bounded API probe: warn, do not fail the install. The bot loads
# exchange markets before the API server comes up and exits (then
# systemd restarts it) if the exchange is unreachable or geo-blocks
# this container (Binance answers HTTP 451 from restricted
# locations). The install itself - package, FreqUI, config and
# strategy - was already verified offline above.
msg_info "Checking Freqtrade API"
api_ready=0
for attempt in $(seq 1 30); do
  if curl -fsS --max-time 3 http://127.0.0.1:8080/api/v1/ping 2>/dev/null | grep -q pong; then
    api_ready=1
    break
  fi
  sleep 2
done
if [[ "${api_ready}" -eq 1 ]]; then
  msg_ok "Freqtrade API responding on port 8080 (dry-run)"
else
  msg_warn "Freqtrade API not answering yet: the bot cannot start until it can load markets from the configured exchange (binance by default). Check: journalctl -u freqtrade -f - if Binance geo-blocks this location, edit exchange.name/pair_whitelist in ${CONFIG_FILE} and restart the service"
fi

motd_ssh
customize
cleanup_lxc
