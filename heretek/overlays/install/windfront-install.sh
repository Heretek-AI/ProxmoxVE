#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Nerivec/zigbee2mqtt-windfront

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/windfront"
CONFIG_DIR="/etc/windfront"
ENV_FILE="${CONFIG_DIR}/windfront.env"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gettext-base \
  jq \
  nginx
msg_ok "Installed Dependencies"

# Pinned upstream release. The SHA-256 is the digest of the
# zigbee2mqtt-windfront-v2.15.5.tar.gz asset published on the GitHub
# release (also returned by the GitHub API as the asset digest); the
# installer verifies it before deploying. Updates (ct/windfront.sh)
# resolve the newest release + digest from the GitHub API and verify
# the same way before replacing the web root.
WINDFRONT_VERSION="2.15.5"
WINDFRONT_SHA256="c2718200724d5b4cf2a8da13340e2ed266a56420d09a3ee7e665b1dd47c02922"
WINDFRONT_ASSET="zigbee2mqtt-windfront-v${WINDFRONT_VERSION}.tar.gz"
WINDFRONT_URL="https://github.com/Nerivec/zigbee2mqtt-windfront/releases/download/v${WINDFRONT_VERSION}/${WINDFRONT_ASSET}"

msg_info "Installing Windfront ${WINDFRONT_VERSION}"
STAGE_DIR=$(mktemp -d)
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "$WINDFRONT_URL" -o "${STAGE_DIR}/${WINDFRONT_ASSET}" || {
    rm -rf "$STAGE_DIR"
    msg_error "Failed to download Windfront ${WINDFRONT_VERSION}"
    exit 1
  }
echo "${WINDFRONT_SHA256}  ${STAGE_DIR}/${WINDFRONT_ASSET}" | sha256sum -c --quiet - || {
  msg_error "The Windfront tarball does not match its SHA-256"
  rm -rf "$STAGE_DIR"
  exit 1
}
mkdir -p "${STAGE_DIR}/extracted"
tar -xzf "${STAGE_DIR}/${WINDFRONT_ASSET}" -C "${STAGE_DIR}/extracted"
INNER_DIR=$(find "${STAGE_DIR}/extracted" -mindepth 1 -maxdepth 1 -type d | head -n1)
[[ -n "$INNER_DIR" && -f "${INNER_DIR}/index.html" ]] || {
  msg_error "Unexpected Windfront tarball layout"
  rm -rf "$STAGE_DIR"
  exit 1
}
mkdir -p "$APP_DIR"
cp -r "${INNER_DIR}/." "$APP_DIR/"
rm -rf "$STAGE_DIR"
mkdir -p "$CONFIG_DIR"
echo "$WINDFRONT_VERSION" >"${CONFIG_DIR}/version"
msg_ok "Installed Windfront ${WINDFRONT_VERSION}"

msg_info "Creating Windfront Configuration"
mkdir -p "$CONFIG_DIR"
chmod 0755 "$CONFIG_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  # Scheme-less values, exactly as upstream's Docker entrypoint expects:
  # Z2M_API_URLS entries are host:port/api (the browser or the nginx
  # /ws-proxy/ location turns them into a WebSocket URL), comma-separated
  # for multiple Zigbee2MQTT instances. Leave Z2M_API_URLS empty only if
  # Zigbee2MQTT itself serves this frontend (its /api on the same host);
  # in this standalone container you must set it, e.g.:
  #   Z2M_API_URLS='zigbee2mqtt.example.lan:8080/api'
  # Z2M_API_NAMES is the matching comma-separated display-name list.
  # USE_PROXY=true routes browser WebSockets through this container's
  # /ws-proxy/ nginx location to the Z2M_API_URLS host (the upstream
  # standalone Docker mode); set it to false for a direct browser
  # connection to Zigbee2MQTT instead.
  cat <<'EOF2' >"$ENV_FILE"
# Windfront runtime configuration (substituted into the served envs.js
# asset at install/update time - see ct/windfront.sh update_script).
# After changing values, re-run the update script to re-apply them:
#   /usr/bin/update
Z2M_API_URLS=''
Z2M_API_NAMES=''
USE_PROXY='true'
EOF2
  chmod 0644 "$ENV_FILE"
fi
msg_ok "Created Windfront Configuration"

# Substitute the environment values into the served envs asset, the same
# way upstream's Docker entrypoint (100-envsubst-on-app-envs.sh) does.
# Only non-empty values are substituted: an empty Z2M_API_URLS keeps the
# upstream "${Z2M_API_URLS}" placeholder, which makes the frontend fall
# back to its same-host /api default instead of an empty URL list.
apply_windfront_env() {
  local target_dir="$1"
  local envs_asset=""
  envs_asset=$(ls -t "${target_dir}"/assets/envs*.js 2>/dev/null | head -n1)
  [[ -n "$envs_asset" && -f "$envs_asset" ]] || return 1
  # Keep a pristine copy outside the web root so config-only changes can
  # be re-applied without re-downloading (update_script does this).
  cp "$envs_asset" "${CONFIG_DIR}/envs.js.template" 2>/dev/null || true
  local vars=''
  [[ -n "${Z2M_API_URLS:-}" ]] && vars+='${Z2M_API_URLS}'
  [[ -n "${Z2M_API_NAMES:-}" ]] && vars+='${Z2M_API_NAMES}'
  [[ -n "${USE_PROXY:-}" ]] && vars+='${USE_PROXY}'
  if [[ -n "$vars" ]]; then
    envsubst "$vars" <"$envs_asset" >"${envs_asset}.tmp" || return 1
    mv "${envs_asset}.tmp" "$envs_asset"
  fi
}

msg_info "Applying Windfront Runtime Configuration"
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a
apply_windfront_env "$APP_DIR" || {
  msg_error "Failed to apply Windfront runtime configuration"
  exit 1
}
msg_ok "Applied Windfront Runtime Configuration"

msg_info "Configuring Nginx"
# Resolver for the variable-based /ws-proxy/ upstream: take the first
# nameserver from the container's own resolv.conf so hostnames in
# Z2M_API_URLS resolve at request time (upstream's Docker image uses
# its embedded DNS resolver instead).
RESOLVER_LINE=""
RESOLVER_IP=$(awk '/^nameserver[[:space:]]+/ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
if [[ -n "$RESOLVER_IP" ]]; then
  RESOLVER_LINE="resolver ${RESOLVER_IP} valid=30s ipv6=off;"
fi
# Server block adapted from upstream's .docker/nginx.conf (the standalone
# Docker deployment): SPA fallback with no-store on index.html so a new
# release is picked up immediately, and the /ws-proxy/<host>[/path]
# WebSocket proxy the frontend uses when USE_PROXY=true.
cat <<EOF >/etc/nginx/sites-available/windfront
map \$http_upgrade \$connection_upgrade {
  default upgrade;
  ''      close;
}

server {
  listen 8080 default_server;
  listen [::]:8080 default_server;

  server_name _;

  gzip on;
  gzip_vary on;
  gzip_proxied any;
  gzip_comp_level 4;
  gzip_buffers 16 8k;
  gzip_http_version 1.1;
  gzip_types text/plain text/css text/xml text/javascript application/x-javascript application/json application/xml;

  root ${APP_DIR};

  index index.html;

  client_max_body_size 4G;

  proxy_request_buffering off;

  ${RESOLVER_LINE}

  location / {
    try_files \$uri \$uri/ /index.html;

    add_header Last-Modified \$date_gmt;
    add_header Cache-Control 'private no-store, no-cache, must-revalidate, proxy-revalidate, max-age=0';

    if_modified_since off;
    expires off;
    etag off;
  }

  location = /healthz {
    access_log off;
    default_type text/plain;
    return 200 "ok\n";
  }

  # Proxy WebSocket connections to the configured Zigbee2MQTT instance
  # (frontend requests /ws-proxy/<host:port>/api when USE_PROXY=true).
  location ~ ^/ws-proxy/([^/]+)(/.*)? {
    set \$backend_host \$1;
    set \$backend_path \$2;

    if (\$backend_path = "") {
      set \$backend_path /;
    }

    proxy_pass \$scheme://\$backend_host\$backend_path;
    proxy_http_version 1.1;
    proxy_ignore_client_abort off;
    proxy_read_timeout 86400s;
    proxy_redirect off;
    proxy_send_timeout 86400s;
    proxy_max_temp_file_size 0;
    proxy_buffering off;
    proxy_no_cache 1;
    proxy_cache_bypass 1;

    proxy_set_header Accept-Encoding "";
    proxy_set_header Connection \$connection_upgrade;
    proxy_set_header Host \$backend_host;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-NginX-Proxy true;
    proxy_set_header X-Real-IP \$remote_addr;
  }
}
EOF
ln -sf /etc/nginx/sites-available/windfront /etc/nginx/sites-enabled/windfront
rm -f /etc/nginx/sites-enabled/default
$STD nginx -t
msg_ok "Configured Nginx"

msg_info "Enabling Nginx Service"
$STD systemctl enable nginx
# enable --now does not reload an already-running nginx (the package may
# have started it before the Windfront site was written), so restart explicitly.
$STD systemctl restart nginx
msg_ok "Started Nginx"

motd_ssh
customize
cleanup_lxc
