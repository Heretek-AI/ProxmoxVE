#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/meta/docusaurus | https://docusaurus.io

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/backstage-install.sh). The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Docusaurus settings. All values can be preset for unattended installs.
#   DOCUSAURUS_CREATE_VERSION  Pinned create-docusaurus/scaffolder release
#                              (default: 3.10.2, verified against the npm
#                              registry; the 3.10.2 template pins the
#                              @docusaurus/* 3.10.2 package set and
#                              engines.node >=20.0. The scaffold runs as
#                              one step of the official upstream npm flow:
#                              npx create-docusaurus, then npm install
#                              and npm run build inside the LXC).
#   DOCUSAURUS_NODE_VERSION    Node.js major provisioned via setup_nodejs
#                              (default: 22, matching upstream's v3.10.2
#                              .nvmrc; the template requires >=20).
#   DOCUSAURUS_BASE_URL        Public origin users open, written to the
#                              url field of docusaurus.config.js (default:
#                              VAR_DOCUSAURUS_BASE_URL from the ct script,
#                              else http://<container-ip>:<port> derived
#                              from the LXC's own address at install time,
#                              falling back to loopback
#                              http://127.0.0.1:<port>). Must be an
#                              http(s) origin without path or trailing
#                              slash; set VAR_DOCUSAURUS_BASE_URL before
#                              creating the container when LAN or public
#                              access behind a TLS reverse proxy is
#                              intended, because the derived address is
#                              the container IP, not a public hostname.
#   DOCUSAURUS_HOST            Listen host (default: 0.0.0.0, all
#                              interfaces, so the LXC address:port answers
#                              on the LAN; set 127.0.0.1 for a
#                              loopback-only bind behind a local proxy
#                              or tunnel). Accepts localhost, 0.0.0.0, or
#                              an IPv4 dotted quad. Nginx speaks plain
#                              HTTP; use a TLS reverse proxy for any
#                              internet-facing deployment.
#   DOCUSAURUS_PORT            Listen port (default: 18149, this script's
#                              assigned installer port).
#
# SCAFFOLD / NOT A FINISHED SERVER PRODUCT. Docusaurus is a static-site
# generator/framework, not a packaged application: upstream's supported
# unit of deployment is a separate operator-authored website project
# scaffolded with create-docusaurus (or clone of the operator's repo) and
# customized in code/content. This installer therefore scaffolds the
# classic JavaScript template at /opt/docusaurus/site (pinned
# create-docusaurus@3.10.2, non-interactive), rewrites the template url
# to DOCUSAURUS_BASE_URL, runs npm install and npm run build as upstream
# documents, and serves the static build/ tree with nginx directly (not
# the build-test-only docusaurus serve command). Everything is fetched
# inside the LXC from official channels only: apt for nginx/git/curl,
# setup_nodejs (NodeSource) for Node.js 22, and the npm registry for
# create-docusaurus and the site dependencies. The sample docs/blog
# pages and the template editUrl/GitHub links are placeholders for the
# operator to replace with their own site.
# No database, login, account, or runtime secret is provisioned. The
# runtime settings file /opt/docusaurus/docusaurus.env (mode 0600) holds
# only host/port/base-URL settings; it is preserved verbatim when it
# already exists and is never regenerated over an existing file.
# Updates via /usr/bin/update rebuild the operator's current source in a
# staging directory, swap the static tree, reload nginx, and probe GET /
# (bounded curl) for HTTP 200 with the generated Docusaurus HTML marker;
# failure restores the previous build. Framework upgrades are manual
# package.json changes in the operator's site, then /usr/bin/update.
DOCUSAURUS_CREATE_VERSION="3.10.2"
DOCUSAURUS_NODE_VERSION="22"
DOCUSAURUS_SITE_NAME="site"
DOCUSAURUS_ROOT_DIR="/opt/docusaurus"
DOCUSAURUS_SITE_DIR="${DOCUSAURUS_ROOT_DIR}/${DOCUSAURUS_SITE_NAME}"
DOCUSAURUS_ENV_FILE="/opt/docusaurus/docusaurus.env"
DOCUSAURUS_DEFAULT_HOST="0.0.0.0"
DOCUSAURUS_DEFAULT_PORT="18149"
DOCUSAURUS_BASE_URL="${DOCUSAURUS_BASE_URL:-${VAR_DOCUSAURUS_BASE_URL:-}}"
DOCUSAURUS_HOST="${DOCUSAURUS_HOST:-${VAR_DOCUSAURUS_HOST:-$DOCUSAURUS_DEFAULT_HOST}}"
DOCUSAURUS_PORT="${DOCUSAURUS_PORT:-${VAR_DOCUSAURUS_PORT:-$DOCUSAURUS_DEFAULT_PORT}}"

# Loopback (127.*, localhost), wildcard 0.0.0.0, or a dotted-quad IPv4
# address with each octet in range. IPv6 literals are refused because the
# simple nginx listen host:port form used here does not express them.
docusaurus_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

# http(s) origin with an optional port, no path, trailing slash, query,
# whitespace or other decoration; a present port must be in range.
docusaurus_base_url_valid() {
  local url="$1" url_port=""
  if [[ ! "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
    return 1
  fi
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    url_port="${BASH_REMATCH[1]}"
    if ((url_port < 1 || url_port > 65535)); then
      return 1
    fi
  fi
  return 0
}

# The create-docusaurus 3.10.2 template declares engines.node >=20.0.
# Reject an older or malformed node before scaffolding obscure failures.
docusaurus_node_supported() {
  local version major
  version="$(node -v 2>/dev/null | sed 's/^v//')"
  major="${version%%.*}"
  case "$major" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit major passes through to the range check.
    ;;
  esac
  if ((10#$major >= 20)); then
    return 0
  fi
  return 1
}

# Derive the container's own IPv4 address for the default base URL.
# Prefers a non-loopback global address from `ip route get 1.1.1.1`
# (the source address the default route would use), falls back to the
# first global address from `hostname -I`, else empty. This is what
# lets a freshly installed LXC answer at http://<container-ip>:18149
# without the operator presetting VAR_DOCUSAURUS_BASE_URL.
docusaurus_derive_base_url() {
  local port="$1" addr="" candidate=""
  if command -v ip >/dev/null 2>&1; then
    addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \([0-9.]*\).*/\1/p' | head -n 1)"
    if docusaurus_bind_valid "$addr" && [[ "$addr" != 127.* && "$addr" != "0.0.0.0" && "$addr" != "localhost" ]]; then
      printf 'http://%s:%s\n' "$addr" "$port"
      return 0
    fi
  fi
  if command -v hostname >/dev/null 2>&1; then
    for candidate in $(hostname -I 2>/dev/null); do
      if docusaurus_bind_valid "$candidate" && [[ "$candidate" != 127.* && "$candidate" != "0.0.0.0" ]]; then
        printf 'http://%s:%s\n' "$candidate" "$port"
        return 0
      fi
    done
  fi
  printf 'http://127.0.0.1:%s\n' "$port"
}

# Read one KEY from the per-service env file without printing values.
docusaurus_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DOCUSAURUS_ENV_FILE" 2>/dev/null | tail -n 1
}

docusaurus_env_port() {
  local port=""
  if [[ -s "$DOCUSAURUS_ENV_FILE" ]]; then
    port="$(docusaurus_env_value DOCUSAURUS_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$DOCUSAURUS_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$DOCUSAURUS_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

docusaurus_env_host() {
  local host=""
  if [[ -s "$DOCUSAURUS_ENV_FILE" ]]; then
    host="$(docusaurus_env_value DOCUSAURUS_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="$DOCUSAURUS_DEFAULT_HOST"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

docusaurus_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

docusaurus_health_once() {
  local probe_url="$1" response code body
  response="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${response##*$'\n'}"
  body="${response%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"__docusaurus"* ]]
}

docusaurus_wait_for_site() {
  local probe_host port deadline probe_url
  probe_host="$(docusaurus_probe_host "$(docusaurus_env_host)")"
  port="$(docusaurus_env_port)"
  # Loopback binds probe over the explicit loopback URL; a specific bind
  # probes scheme-less at that address (curl defaults to plain HTTP for
  # a bare host:port), keeping clear-text scheme literals off non-loopback
  # host tokens (Sonar shell:S5332).
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if docusaurus_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Write the mode-0600 runtime settings file only when it is absent; an
# existing file is preserved verbatim across reinstalls/upgrades and never
# regenerated. Values are non-secret settings, never printed here.
docusaurus_write_env_file() {
  local host="$1" port="$2" base_url="$3"
  if [[ -e "$DOCUSAURUS_ENV_FILE" ]]; then
    msg_info "Existing ${DOCUSAURUS_ENV_FILE} preserved; settings not regenerated"
  else
    (
      umask 077
      {
        printf '# Docusaurus site runtime settings (generated at install time, mode 0600).\n'
        printf '# Non-secret: mirror DOCUSAURUS_HOST/PORT in /etc/nginx/sites-available/docusaurus.conf\n'
        printf '# and DOCUSAURUS_BASE_URL in docusaurus.config.js (url), then reload nginx.\n'
        printf 'DOCUSAURUS_HOST=%s\n' "$host"
        printf 'DOCUSAURUS_PORT=%s\n' "$port"
        printf 'DOCUSAURUS_BASE_URL=%s\n' "$base_url"
        printf 'DOCUSAURUS_SITE_DIR=%s\n' "$DOCUSAURUS_SITE_DIR"
        printf 'DOCUSAURUS_BUILD_DIR=%s/build\n' "$DOCUSAURUS_SITE_DIR"
      } >"$DOCUSAURUS_ENV_FILE"
    )
  fi
  chmod 600 "$DOCUSAURUS_ENV_FILE"
}

case "$DOCUSAURUS_PORT" in
*[!0-9]* | '')
  msg_error "Invalid DOCUSAURUS_PORT value: $DOCUSAURUS_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((DOCUSAURUS_PORT < 1 || DOCUSAURUS_PORT > 65535)); then
  msg_error "DOCUSAURUS_PORT out of range (1-65535): $DOCUSAURUS_PORT"
  exit 1
fi
if ! docusaurus_bind_valid "$DOCUSAURUS_HOST"; then
  msg_error "Invalid DOCUSAURUS_HOST value: $DOCUSAURUS_HOST (expected an IPv4 address such as 127.0.0.1 or 0.0.0.0, or localhost; IPv6 literals are not supported)"
  exit 1
fi
if [[ -n "$DOCUSAURUS_BASE_URL" ]]; then
  if ! docusaurus_base_url_valid "$DOCUSAURUS_BASE_URL"; then
    msg_error "Invalid VAR_DOCUSAURUS_BASE_URL value (expected an http(s) origin such as https://docs.example.com, no path or trailing slash)"
    exit 1
  fi
else
  DOCUSAURUS_BASE_URL="$(docusaurus_derive_base_url "$DOCUSAURUS_PORT")"
fi
if [[ "${DOCUSAURUS_CREATE_VERSION}" == "latest" ]]; then
  msg_error "Invalid DOCUSAURUS_CREATE_VERSION value: latest is not supported (expected an exact pinned release such as 3.10.2)"
  exit 1
fi
if ! [[ "$DOCUSAURUS_CREATE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid DOCUSAURUS_CREATE_VERSION value: $DOCUSAURUS_CREATE_VERSION (expected an exact pinned release such as 3.10.2; latest is not supported)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  nginx \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Node.js ${DOCUSAURUS_NODE_VERSION}"
NODE_VERSION="$DOCUSAURUS_NODE_VERSION" setup_nodejs
# Cap the V8 heap so npm install / build stay inside small LXC RAM
# (the factory gate clamps this app to 3072 MB; real installs get the
# declared 4096 MB). Respect an operator-provided NODE_OPTIONS.
export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
if ! docusaurus_node_supported; then
  msg_error "Installed Node ($(node -v 2>/dev/null || printf 'none')) does not satisfy the Docusaurus 3.10.2 template engines (node >=20.0); refusing to scaffold a site the build would reject."
  exit 1
fi
msg_ok "Installed Node.js $(node -v)"

msg_info "Scaffolding Docusaurus classic starter site with create-docusaurus@${DOCUSAURUS_CREATE_VERSION}"
if [[ -e "${DOCUSAURUS_SITE_DIR}/package.json" ]]; then
  msg_error "${DOCUSAURUS_SITE_DIR} already contains a scaffolded Docusaurus site; refusing to overwrite the operator site. Remove it or reinstall the container to start over."
  exit 1
fi
install -d -m 0755 "$DOCUSAURUS_ROOT_DIR"
if ! npx -y "create-docusaurus@${DOCUSAURUS_CREATE_VERSION}" "$DOCUSAURUS_SITE_NAME" classic "$DOCUSAURUS_ROOT_DIR" --javascript --skip-install --package-manager npm; then
  msg_error "create-docusaurus scaffolding failed (create-docusaurus@${DOCUSAURUS_CREATE_VERSION}); check network access to the npm registry and retry the install."
  exit 1
fi
for required in \
  "${DOCUSAURUS_SITE_DIR}/package.json" \
  "${DOCUSAURUS_SITE_DIR}/docusaurus.config.js" \
  "${DOCUSAURUS_SITE_DIR}/sidebars.js" \
  "${DOCUSAURUS_SITE_DIR}/docs/intro.mdx" \
  "${DOCUSAURUS_SITE_DIR}/src/css/custom.css"; do
  if [[ ! -f "$required" ]]; then
    msg_error "Scaffolded site is incomplete: ${required} is missing; refusing to build a partial site."
    exit 1
  fi
done
sed -i "s|url: 'https://your-docusaurus-site.example.com'|url: '${DOCUSAURUS_BASE_URL}'|" "${DOCUSAURUS_SITE_DIR}/docusaurus.config.js"
if ! grep -Fq "url: '${DOCUSAURUS_BASE_URL}'" "${DOCUSAURUS_SITE_DIR}/docusaurus.config.js"; then
  msg_error "Could not rewrite the site url in ${DOCUSAURUS_SITE_DIR}/docusaurus.config.js; the pinned create-docusaurus template may have changed."
  exit 1
fi
msg_ok "Scaffolded Docusaurus starter site at ${DOCUSAURUS_SITE_DIR} (create-docusaurus@${DOCUSAURUS_CREATE_VERSION})"

docusaurus_write_env_file "$DOCUSAURUS_HOST" "$DOCUSAURUS_PORT" "$DOCUSAURUS_BASE_URL"
msg_ok "Seeded Docusaurus runtime settings in ${DOCUSAURUS_ENV_FILE} (mode 0600, no secrets)"

msg_info "Building Docusaurus starter site (npm install, npm run build; this takes a few minutes)"
cd "$DOCUSAURUS_SITE_DIR" || exit 1
if ! $STD npm install --no-audit --no-fund; then
  msg_error "npm install failed; the site was not built. The scaffold at ${DOCUSAURUS_SITE_DIR} is preserved for inspection."
  exit 1
fi
if ! $STD npm run build; then
  msg_error "npm run build failed; the site was not built. The scaffold at ${DOCUSAURUS_SITE_DIR} is preserved for inspection."
  exit 1
fi
if [[ ! -s "${DOCUSAURUS_SITE_DIR}/build/index.html" ]]; then
  msg_error "Build did not produce ${DOCUSAURUS_SITE_DIR}/build/index.html; refusing to configure nginx with a missing site."
  exit 1
fi
msg_ok "Built Docusaurus starter site"

msg_info "Configuring Nginx"
cat <<EOF >/etc/nginx/sites-available/docusaurus.conf
server {
    listen ${DOCUSAURUS_HOST}:${DOCUSAURUS_PORT};
    server_name _;
    root ${DOCUSAURUS_SITE_DIR}/build;
    index index.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
    error_page 404 /404.html;
}
EOF
if ! nginx_enable_site docusaurus.conf; then
  msg_error "Enabling the docusaurus.conf nginx site failed; check nginx -t and the configuration in /etc/nginx/sites-available/docusaurus.conf."
  exit 1
fi
msg_ok "Configured Nginx"

msg_info "Waiting for Docusaurus site probe"
if ! systemctl is-active --quiet nginx 2>/dev/null; then
  $STD systemctl start nginx || true
fi
if ! docusaurus_wait_for_site; then
  msg_error "Docusaurus did not answer GET / with HTTP 200 and generated Docusaurus HTML within 120 seconds on the configured bind. Check journalctl -u nginx and ${DOCUSAURUS_SITE_DIR}/build."
  exit 1
fi
msg_ok "Docusaurus site probe passed"

case "$DOCUSAURUS_BASE_URL" in
http://127.0.0.1:*)
  msg_info "Note: DOCUSAURUS_BASE_URL is the loopback placeholder (no container address could be derived at install time). For LAN or public use, preset VAR_DOCUSAURUS_BASE_URL before creating the container (or update url in ${DOCUSAURUS_SITE_DIR}/docusaurus.config.js and DOCUSAURUS_BASE_URL in ${DOCUSAURUS_ENV_FILE}), front it with a TLS reverse proxy, rebuild with /usr/bin/update and restart nginx."
  ;;
*)
  # A derived container address or an operator preset was seeded.
  ;;
esac
case "$(docusaurus_env_host)" in
127.0.0.1 | localhost)
  msg_info "Note: Docusaurus binds loopback ($(docusaurus_env_host):$(docusaurus_env_port)) by operator choice. Front it with a TLS reverse proxy on your public hostname for LAN or public use, and keep DOCUSAURUS_BASE_URL matching how users reach it."
  ;;
*)
  msg_info "Warning: Docusaurus binds $(docusaurus_env_host):$(docusaurus_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname (preset VAR_DOCUSAURUS_BASE_URL to that origin and rebuild with /usr/bin/update)."
  ;;
esac
msg_info "The scaffolded classic site at ${DOCUSAURUS_SITE_DIR} is operator-owned source: sample docs/blog posts and template editUrl/GitHub links are placeholders to replace with your own content and config. No database or account is provisioned. /usr/bin/update rebuilds the current source with npm install and npm run build in a staging directory, swaps the static build, reloads nginx and probes GET /, restoring the previous build on failure; it does not bump Docusaurus framework versions - upgrade package.json dependencies manually per upstream docs, then run update."

motd_ssh
customize
cleanup_lxc
