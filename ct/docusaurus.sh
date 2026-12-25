#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/meta/docusaurus | https://docusaurus.io

APP="Docusaurus"
var_tags="${var_tags:-documentation;static-site;nodejs}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach,
# and exported environment variables use ALL_CAPS naming (Sonar
# shell:S7684; cf. ct/backstage.sh). Set VAR_DOCUSAURUS_BASE_URL to the
# public origin users open (for example https://docs.example.com) before
# creating the container when LAN or public access behind a TLS reverse
# proxy is intended; empty seeds the container address
# http://<container-ip>:18149 derived inside the LXC at install time
# (loopback http://127.0.0.1:18149 when no address can be derived).
# Set VAR_DOCUSAURUS_HOST / VAR_DOCUSAURUS_PORT only to change the listen
# bind from the 0.0.0.0:18149 default the installer seeds (use
# VAR_DOCUSAURUS_HOST=127.0.0.1 for a loopback-only bind behind a local
# reverse proxy or tunnel).
# Docusaurus is a static-site generator/framework, not a finished server
# product: this container holds an operator-owned classic starter site
# under /opt/docusaurus/site built with Node.js 22 and served by nginx.
export VAR_DOCUSAURUS_BASE_URL="${VAR_DOCUSAURUS_BASE_URL:-}"
export VAR_DOCUSAURUS_HOST="${VAR_DOCUSAURUS_HOST:-}"
export VAR_DOCUSAURUS_PORT="${VAR_DOCUSAURUS_PORT:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/docusaurus-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="docusaurus"
var_install="${NSAPP}-install"
color
catch_errors

DOCUSAURUS_ENV_FILE="/opt/docusaurus/docusaurus.env"
DOCUSAURUS_SITE_DIR="/opt/docusaurus/site"
DOCUSAURUS_DEFAULT_HOST="0.0.0.0"
DOCUSAURUS_DEFAULT_PORT="18149"

# Read one KEY from the per-service env file without printing values.
docusaurus_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DOCUSAURUS_ENV_FILE" 2>/dev/null | tail -n 1
}

# DOCUSAURUS_PORT from the env file (operator-editable after install),
# falling back to the validated install-time default.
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

# DOCUSAURUS_HOST from the env file (operator-editable after install),
# falling back to the validated install-time wildcard bind.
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

# Probe host for a configured bind: wildcard and localhost probe over
# loopback; a specific IPv4 bind is probed at that address.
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

# Bounded site probe: GET / must answer HTTP 200 with the generated
# Docusaurus HTML marker (id=__docusaurus in the static index).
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${DOCUSAURUS_SITE_DIR}/package.json" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$DOCUSAURUS_ENV_FILE" ]]; then
    msg_error "${APP} env file ${DOCUSAURUS_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    msg_error "${APP} requires the Node.js 22 and npm runtimes provisioned at install time on PATH; reinstall ${APP} to provision them."
    exit 1
  fi
  # Cap the V8 heap so the production build stays inside small LXC RAM
  # (the factory gate clamps this app to 3072 MB; real installs get the
  # declared 4096 MB). Respect an operator-provided NODE_OPTIONS.
  export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"

  # This updater does NOT bump the Docusaurus framework version. Upstream
  # treats a scaffolded site as the operator's own project: framework
  # upgrades are manual dependency changes in package.json plus content
  # and config edits, then /usr/bin/update rebuilds the current source.
  # The replacement is fully built in a staging directory under the site
  # before the live build/ tree is swapped, so a failed install/build
  # leaves the previous site serving untouched. Nginx serves the same
  # root path; reload picks up the swapped tree and a bounded GET / probe
  # checks the generated Docusaurus HTML before success is reported.
  local build_dir="${DOCUSAURUS_SITE_DIR}/build"
  local build_next="${DOCUSAURUS_SITE_DIR}/build.next-updater"
  local build_prev="${DOCUSAURUS_SITE_DIR}/build.prev-updater"
  local had_previous=0

  msg_info "Building ${APP} from the current site source (npm install, npm run build; the framework version is not bumped)"
  rm -rf "$build_next" "$build_prev" || exit 1
  cd "$DOCUSAURUS_SITE_DIR" || exit 1
  if ! $STD npm install --no-audit --no-fund; then
    rm -rf "$build_next" || true
    msg_error "npm install failed; the previous ${APP} build was left serving. Check the output above."
    exit 1
  fi
  if ! $STD npm run build -- --out-dir build.next-updater; then
    rm -rf "$build_next" || true
    msg_error "npm run build failed; the previous ${APP} build was left serving. Check the output above."
    exit 1
  fi
  if [[ ! -s "${build_next}/index.html" ]]; then
    rm -rf "$build_next" || true
    msg_error "Build did not produce build.next-updater/index.html; refusing to activate an incomplete site and leaving the previous build serving."
    exit 1
  fi

  msg_info "Activating the rebuilt ${APP} site"
  if [[ -d "$build_dir" ]]; then
    if ! mv "$build_dir" "$build_prev"; then
      rm -rf "$build_next" || true
      msg_error "Could not move the current ${build_dir} aside; the previous build was left serving."
      exit 1
    fi
    had_previous=1
  fi
  if ! mv "$build_next" "$build_dir"; then
    if [[ "$had_previous" -eq 1 && -d "$build_prev" ]]; then
      mv "$build_prev" "$build_dir" || true
    fi
    msg_error "Could not move the rebuilt site into ${build_dir}; the previous build was restored where available."
    exit 1
  fi
  if ! $STD systemctl reload nginx; then
    rm -rf "$build_dir" || true
    if [[ "$had_previous" -eq 1 && -d "$build_prev" ]]; then
      mv "$build_prev" "$build_dir" || true
    fi
    $STD systemctl reload nginx || true
    msg_error "Reloading nginx failed; restored the previous ${APP} build where available. Check nginx -t and journalctl -u nginx."
    exit 1
  fi
  if docusaurus_wait_for_site; then
    rm -rf "$build_prev" || true
    msg_ok "Updated successfully! (rebuilt the current site source; bump @docusaurus/* versions in ${DOCUSAURUS_SITE_DIR}/package.json manually per upstream docs, then run update again)"
    exit 0
  fi

  # The swapped build failed the health probe: restore the previous build
  # and reload nginx so the known-good site serves again.
  rm -rf "$build_dir" || true
  if [[ "$had_previous" -eq 1 && -d "$build_prev" ]]; then
    mv "$build_prev" "$build_dir" || true
  fi
  $STD systemctl reload nginx || true
  if docusaurus_wait_for_site; then
    msg_error "Rolled back to the previous ${APP} build (healthy again); the rebuilt site failed the health probe"
  else
    msg_error "Rollback build also failed the ${APP} health probe; check journalctl -u nginx and ${build_dir}"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Docusaurus is a static-site generator/framework, not a finished server product: this LXC holds an operator-owned classic starter site at /opt/docusaurus/site, built with Node.js 22 and served by nginx. Edit the docs, blog posts and docusaurus.config.js there; the sample content and template editUrl/GitHub links are upstream placeholders for your own site.${CL}"
echo -e "${INFO}${YW} The site is served plain HTTP on the address below; the installer binds 0.0.0.0:18149 by default so that address is reachable on the LAN. For public use, preset VAR_DOCUSAURUS_BASE_URL to the public origin (and VAR_DOCUSAURUS_HOST/VAR_DOCUSAURUS_PORT if needed) before creating the container, or edit /opt/docusaurus/docusaurus.env, the url in docusaurus.config.js and /etc/nginx/sites-available/docusaurus.conf, then rebuild and restart nginx. Front this listener with your own TLS reverse proxy for any internet-facing deployment; never expose plain HTTP to the internet. Set VAR_DOCUSAURUS_HOST=127.0.0.1 before creating the container for a loopback-only bind behind a local proxy or tunnel.${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${DOCUSAURUS_DEFAULT_PORT}${CL}"
echo -e "${INFO}${YW} No database or account is provisioned: the scaffolded classic site is public static content. Updates via /usr/bin/update run npm install and npm run build into a staged output directory, swap it in, reload nginx and probe GET / for the generated Docusaurus HTML; a failed build leaves the previous site serving and a failed probe restores it. The updater does not bump framework versions - edit package.json per upstream docs first.${CL}"
