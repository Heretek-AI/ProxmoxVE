#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chartdb/chartdb | https://chartdb.io

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no release assets or checksums (Docker image and
# source only), so the install is pinned to an exact release tag and
# the commit it must resolve to. Updating later re-resolves the newest
# v* tag the same way. Upstream's `npm run build` gates on
# `eslint --max-warnings 0`, which fails on the pinned tag itself
# (580 warnings, 0 errors), so the build below runs the same compile
# steps it wraps (tsc + vite build) directly.
CHARTDB_VERSION="v1.21.0"
CHARTDB_COMMIT="ee95448d154cfdcf65264c45745f440c0480ef84"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  nginx
msg_ok "Installed Dependencies"

msg_info "Setting up Node.js"
NODE_VERSION="24" setup_nodejs
msg_ok "Set up Node.js"

msg_info "Cloning ChartDB ${CHARTDB_VERSION}"
$STD git clone --branch "${CHARTDB_VERSION}" --depth 1 https://github.com/chartdb/chartdb.git /opt/chartdb
cd /opt/chartdb || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${CHARTDB_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${CHARTDB_VERSION} commit ${CHARTDB_COMMIT}!"
  exit 1
fi
msg_ok "Cloned ChartDB ${CHARTDB_VERSION}"

msg_info "Building ChartDB"
export VITE_DISABLE_ANALYTICS=true
export NODE_OPTIONS=--max-old-space-size=3072
$STD npm ci --no-audit --no-fund
$STD npx tsc -b
$STD npx vite build
if [[ ! -f /opt/chartdb/dist/index.html ]]; then
  msg_error "ChartDB build did not produce dist/index.html!"
  exit 1
fi
msg_ok "Built ChartDB"

msg_info "Configuring ChartDB"
# Runtime configuration served at /config.js, mirroring upstream's
# Docker image (its nginx template generates the same window.env from
# container environment variables; the app falls back to build-time
# VITE_* values for anything unset here). The optional AI-export
# settings can be preset through var_chartdb_openai_api_key,
# var_chartdb_openai_api_endpoint and var_chartdb_llm_model_name, or
# edited in this file afterwards; edits apply on the next page load.
# Analytics is disabled here and at build time, unlike upstream's
# cloud/Docker default. Re-enabling it requires editing this file AND
# rebuilding without VITE_DISABLE_ANALYTICS=true, since upstream
# disables analytics if either condition holds. Note that a preset
# API key is served to anyone who can load the page, exactly as
# upstream's Docker setup
# serves OPENAI_API_KEY, because the browser calls the provider
# directly.
chartdb_js_escape() {
  printf '%s' "$1" | tr -d '\r\n' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}
CHARTDB_OPENAI_API_KEY="$(chartdb_js_escape "${var_chartdb_openai_api_key:-}")"
CHARTDB_OPENAI_API_ENDPOINT="$(chartdb_js_escape "${var_chartdb_openai_api_endpoint:-}")"
CHARTDB_LLM_MODEL_NAME="$(chartdb_js_escape "${var_chartdb_llm_model_name:-}")"
cat <<EOF >/opt/chartdb/config.js
window.env = {
    OPENAI_API_KEY: "${CHARTDB_OPENAI_API_KEY}",
    OPENAI_API_ENDPOINT: "${CHARTDB_OPENAI_API_ENDPOINT}",
    LLM_MODEL_NAME: "${CHARTDB_LLM_MODEL_NAME}",
    HIDE_CHARTDB_CLOUD: "",
    DISABLE_ANALYTICS: "true"
};
EOF
msg_ok "Configured ChartDB"

msg_info "Creating Service"
cat <<'EOF' >/etc/nginx/sites-available/chartdb
server {
    listen 8080;
    server_name _;

    root /opt/chartdb/dist;
    index index.html;

    gzip on;
    gzip_types text/plain text/css application/javascript application/json image/svg+xml;
    gzip_min_length 1024;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;

    location = /config.js {
        alias /opt/chartdb/config.js;
        default_type application/javascript;
        add_header Cache-Control "no-store" always;
    }

    location / {
        try_files $uri $uri/ /index.html;
    }
}
EOF
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/chartdb /etc/nginx/sites-enabled/chartdb
$STD nginx -t || exit 1
$STD systemctl enable -q nginx
# The nginx package may already have started a default-site process
# during the apt install above; enable --now would not reload it, so
# restart explicitly to pick up this site (also starts it if inactive).
$STD systemctl restart nginx
msg_ok "Created Service"

msg_info "Verifying ChartDB"
CHARTDB_CONFIG_OK=0
for _ in $(seq 1 10); do
  if curl -fsS --max-time 3 --connect-timeout 2 http://127.0.0.1:8080/config.js >/dev/null 2>&1; then
    CHARTDB_CONFIG_OK=1
    break
  fi
  sleep 1
done
if [[ "${CHARTDB_CONFIG_OK}" != "1" ]]; then
  msg_error "ChartDB runtime config did not answer at http://127.0.0.1:8080/config.js!"
  exit 1
fi
if ! curl -fsS --max-time 3 --connect-timeout 2 http://127.0.0.1:8080/ >/dev/null; then
  msg_error "ChartDB did not answer on port 8080!"
  exit 1
fi
# Completion marker for update_script: written only after the pinned
# build is installed and nginx answers. Updates compare against this
# marker, not the git HEAD alone, so a checkout whose build then
# fails is retried instead of being treated as already updated.
printf '%s\n' "${CHARTDB_VERSION}" >/opt/chartdb/.installed-version
msg_ok "Verified ChartDB"

motd_ssh
customize
cleanup_lxc
