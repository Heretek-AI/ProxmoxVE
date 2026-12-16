#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/backstage/backstage | https://backstage.io

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Backstage settings. All values can be preset for unattended installs.
#   BACKSTAGE_CREATE_APP_VERSION  Pinned scaffolder release (default:
#                                 0.9.5, verified live as the latest
#                                 @backstage/create-app release; the
#                                 0.9.5 template pins the Backstage
#                                 1.58.0 package set. Never "latest":
#                                 the template is the product here.)
#   BACKSTAGE_BASE_URL            Public origin users open, written to
#                                 app.baseUrl/backend.baseUrl (default:
#                                 var_backstage_base_url from the ct
#                                 script, else the loopback
#                                 http://127.0.0.1:<port>). Preset it
#                                 before creating the container when
#                                 LAN or public access is intended.
#   BACKSTAGE_HOST                Listen host (default: 127.0.0.1, the
#                                 loopback bind. Set 0.0.0.0 or a LAN
#                                 IPv4 address only behind a TLS
#                                 reverse proxy on a trusted network:
#                                 the backend itself speaks plain HTTP.
#                                 The installer accepts IPv4, localhost
#                                 and the wildcard only, because its
#                                 eval override uses the string listen
#                                 form upstream's production config
#                                 uses, which cannot express an IPv6
#                                 literal.)
#   BACKSTAGE_PORT                Listen port (default: 7007, the
#                                 upstream production backend port;
#                                 the built frontend is served by the
#                                 backend itself on this same port)
#
# EVALUATION SCAFFOLD ONLY. Backstage is a framework for building your
# own developer portal, not a finished server product: upstream's
# supported unit of deployment is a new app scaffolded by the operator
# with @backstage/create-app and then customized in code. This
# installer scaffolds that demo app at /opt/backstage (pinned
# create-app release, non-interactive), builds it the upstream host
# way (yarn install, yarn tsc, yarn build:backend), extracts the
# backend bundle over the tree exactly as the upstream backend
# Dockerfile runtime does, and runs it against a PostgreSQL 16
# database provisioned in this container. The scaffold ships guest
# sign-in (one shared guest identity for every visitor) and the
# allow-all permission policy imported in packages/backend/src/index.ts;
# the scaffolded config does not even need the example app's
# dangerouslyDisableDefaultAuthPolicy escape hatch for the demo to be
# wide open. Upstream states plainly that the standalone install "is
# not a production-ready installation" and that the guest provider "is
# not intended for use in containerized environments". Treat this LXC
# as a look-and-learn evaluation on a trusted network, never as your
# production portal: real deployments need the operator's own app
# repo, a real OAuth auth provider configured in code, a restrictive
# permission policy, configured catalog integrations, and a TLS
# entrypoint. Resource defaults follow upstream's documented floor
# for the standalone app (20 GB disk, 6 GB memory) with headroom for
# PostgreSQL, the Yarn cache and build output: 4 CPU, 8192 MiB RAM,
# 32 GB disk. The installer build itself was measured on the pinned
# scaffold at roughly 4.3 GB peak RSS for yarn install (tsc and
# build:backend are far lighter), so the heap flags below are caps,
# not reservations.
#
# PostgreSQL notes: Backstage auto-creates one database per plugin
# (backstage_plugin_<pluginId>) on first start, so the database role
# needs CREATEDB. That is why PG_DB_SCHEMA_PERMS=true below (the core
# helper grants CREATEDB, the same escalation the ghostfolio
# installer uses for its schema grants). Secrets (PostgreSQL password,
# BACKEND_SECRET) are generated once (openssl rand) into the mode-0600
# env file outside the app git tree and never regenerated over an
# existing env file, and never printed. The scaffolded
# app-config.yaml references a GITHUB_TOKEN integration secret; it is
# intentionally left unset, which Backstage's config loader resolves
# by dropping that key (no dummy token is seeded).
BACKSTAGE_CREATE_APP_VERSION="${BACKSTAGE_CREATE_APP_VERSION:-0.9.5}"
# Yarn release the create-app 0.9.5 template pins via packageManager.
# Bump together with BACKSTAGE_CREATE_APP_VERSION.
BACKSTAGE_YARN_VERSION="4.13.0"
BACKSTAGE_NODE_VERSION="24"
BACKSTAGE_APP_NAME="backstage"
BACKSTAGE_APP_DIR="/opt/backstage"
BACKSTAGE_BASE_URL="${BACKSTAGE_BASE_URL:-${var_backstage_base_url:-}}"
BACKSTAGE_HOST="${BACKSTAGE_HOST:-${var_backstage_host:-127.0.0.1}}"
BACKSTAGE_PORT="${BACKSTAGE_PORT:-${var_backstage_port:-7007}}"
# Stable env/eval-config files OUTSIDE the scaffolded app git tree at
# BACKSTAGE_APP_DIR, so operator commits of their own app repo can
# never sweep the generated secrets (or installer overrides) into
# git history. The env file holds the PostgreSQL password and the
# backend auth secret, so it is mode 0600.
BACKSTAGE_ENV_FILE="/opt/backstage.env"
BACKSTAGE_EVAL_CONFIG_FILE="/opt/backstage-eval.yaml"
BACKSTAGE_CREDS_FILE="/root/backstage-credentials.txt"
BACKSTAGE_DB_CREDS_FILE="/root/backstage-db-credentials.txt"

# Loopback (127.*, localhost), wildcard 0.0.0.0, or a dotted-quad
# IPv4 address with each octet in range. IPv6 literals are refused:
# the eval override below uses the string listen form (host:port)
# that upstream's app-config.production.yaml uses, and Backstage's
# listen parser splits that form on colons, so an IPv6 literal cannot
# be expressed there (an object-form override would also conflict
# with the production string at config merge time). Anything else
# (names, paths, whitespace) is refused before it can reach the eval
# config file.
backstage_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below
    # (which also range-checks loopback 127.x.x.x candidates).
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

# http(s) origin with an optional port, no path, whitespace or other
# decoration; a present port must be in range.
backstage_base_url_valid() {
  local url="$1" port=""
  if [[ ! "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
    return 1
  fi
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
    if ((port < 1 || port > 65535)); then
      return 1
    fi
  fi
  return 0
}

case "$BACKSTAGE_PORT" in
*[!0-9]* | '')
  msg_error "Invalid BACKSTAGE_PORT value: $BACKSTAGE_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((BACKSTAGE_PORT < 1 || BACKSTAGE_PORT > 65535)); then
  msg_error "BACKSTAGE_PORT out of range (1-65535): $BACKSTAGE_PORT"
  exit 1
fi
if ! backstage_bind_valid "$BACKSTAGE_HOST"; then
  msg_error "Invalid BACKSTAGE_HOST value: $BACKSTAGE_HOST (expected an IPv4 address such as 127.0.0.1 or 0.0.0.0, or localhost; IPv6 literals are not supported by the listen override)"
  exit 1
fi
# String listen form host:port, mirroring app-config.production.yaml:
# config merge keeps the production string over an object override,
# which crashes the backend with a listen type error at startup.
BACKSTAGE_LISTEN="$(printf '%s:%s' "$BACKSTAGE_HOST" "$BACKSTAGE_PORT")"
if [[ -z "$BACKSTAGE_BASE_URL" ]]; then
  BACKSTAGE_BASE_URL="$(printf 'http://127.0.0.1:%s' "$BACKSTAGE_PORT")"
fi
if ! backstage_base_url_valid "$BACKSTAGE_BASE_URL"; then
  msg_error "Invalid BACKSTAGE_BASE_URL value: $BACKSTAGE_BASE_URL (expected an http(s) origin such as https://backstage.example.com, no path)"
  exit 1
fi
if ! [[ "$BACKSTAGE_CREATE_APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid BACKSTAGE_CREATE_APP_VERSION value: $BACKSTAGE_CREATE_APP_VERSION (expected an exact pinned release such as 0.9.5; latest is not supported)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
backstage_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BACKSTAGE_ENV_FILE" 2>/dev/null | tail -n 1
}

# BACKSTAGE_PORT from the env file (operator-editable after install),
# falling back to the validated install-time port.
backstage_env_port() {
  local port=""
  if [[ -s "$BACKSTAGE_ENV_FILE" ]]; then
    port="$(backstage_env_value BACKSTAGE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$BACKSTAGE_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$BACKSTAGE_PORT"
  fi
  printf '%s\n' "$port"
}

# BACKSTAGE_HOST from the env file (operator-editable after install),
# falling back to the validated install-time bind.
backstage_env_host() {
  local host=""
  if [[ -s "$BACKSTAGE_ENV_FILE" ]]; then
    host="$(backstage_env_value BACKSTAGE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$BACKSTAGE_HOST"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
backstage_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded site probe: the production bundle answers GET / with a 2xx
# or 3xx response once the app plugin is serving the built frontend
# (during startup the root router can answer 404 until plugin
# initialization completes). Any other result keeps the loop going
# until the deadline.
backstage_wait_for_site() {
  local bind port host deadline code probe_url
  bind="$(backstage_env_host)"
  port="$(backstage_env_port)"
  host="$(backstage_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or the backend failed); keep probing.
      ;;
    esac
    sleep 3
  done
  return 1
}

# Node must satisfy the scaffold engines (^24.15.0 or 26.13+):
# major 24 at 24.15 or newer, or major 26 at 26.13 or newer. Anything
# else (including a stale NodeSource 24.x below 24.15) fails loudly
# here instead of dying obscurely inside create-app.
backstage_node_supported() {
  local version major minor patch
  version="$(node -v 2>/dev/null | sed 's/^v//')"
  major="${version%%.*}"
  minor="$(printf '%s' "$version" | cut -d. -f2)"
  patch="$(printf '%s' "$version" | cut -d. -f3)"
  case "$major" in
  24)
    if ((10#$minor > 15 || (10#$minor == 15 && 10#$patch >= 0))); then
      return 0
    fi
    ;;
  26)
    if ((10#$minor > 13 || (10#$minor == 13 && 10#$patch >= 0))); then
      return 0
    fi
    ;;
  *)
    # Any other major is outside the scaffold engines.
    ;;
  esac
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  libsqlite3-dev \
  openssl \
  pkg-config \
  python3
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Node.js 24 and Corepack (Yarn 4 provisioner)"
NODE_VERSION="$BACKSTAGE_NODE_VERSION" NODE_MODULE="corepack" setup_nodejs
if ! backstage_node_supported; then
  msg_error "Installed Node ($(node -v 2>/dev/null || printf 'none')) does not satisfy the Backstage scaffold engines (^24.15.0 or 26.13+); refusing to scaffold an app create-app would reject."
  exit 1
fi
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
corepack enable
$STD corepack prepare "yarn@${BACKSTAGE_YARN_VERSION}" --activate
if [[ "$(yarn -v 2>/dev/null || true)" != "$BACKSTAGE_YARN_VERSION" ]]; then
  msg_error "Yarn provisioning failed: expected Yarn ${BACKSTAGE_YARN_VERSION} from Corepack (the npm registry yarn package is Yarn Classic 1.x and cannot build this scaffold), found: $(yarn -v 2>/dev/null || printf 'none')."
  exit 1
fi
$STD yarn config set enableTelemetry false --home
msg_ok "Installed Node.js $(node -v) with Yarn $(yarn -v)"

msg_info "Scaffolding Backstage evaluation app with @backstage/create-app@${BACKSTAGE_CREATE_APP_VERSION}"
if [[ -e "${BACKSTAGE_APP_DIR}/package.json" ]]; then
  msg_error "${BACKSTAGE_APP_DIR} already contains a scaffolded app; refusing to overwrite the operator app source. Remove it or reinstall the container to start over."
  exit 1
fi
# BACKSTAGE_APP_NAME is create-app's documented non-interactive
# switch (it skips the name prompt); --skip-install lets the steps
# below run yarn install/tsc/build:backend explicitly, mirroring
# upstream's host-build sequence. Scoped git identity env vars make
# create-app's initial scaffold commit deterministic in a fresh LXC
# with no configured git identity.
if ! BACKSTAGE_APP_NAME="$BACKSTAGE_APP_NAME" \
  GIT_AUTHOR_NAME="Backstage Evaluation Scaffold" \
  GIT_AUTHOR_EMAIL="backstage-eval@localhost" \
  GIT_COMMITTER_NAME="Backstage Evaluation Scaffold" \
  GIT_COMMITTER_EMAIL="backstage-eval@localhost" \
  npx -y "@backstage/create-app@${BACKSTAGE_CREATE_APP_VERSION}" --path "$BACKSTAGE_APP_DIR" --skip-install; then
  msg_error "create-app scaffolding failed (@backstage/create-app@${BACKSTAGE_CREATE_APP_VERSION}); nothing was built. Check network access to the npm registry and retry the install."
  exit 1
fi
for required in \
  "${BACKSTAGE_APP_DIR}/package.json" \
  "${BACKSTAGE_APP_DIR}/app-config.yaml" \
  "${BACKSTAGE_APP_DIR}/app-config.production.yaml" \
  "${BACKSTAGE_APP_DIR}/packages/backend/package.json" \
  "${BACKSTAGE_APP_DIR}/packages/backend/Dockerfile"; do
  if [[ ! -f "$required" ]]; then
    msg_error "Scaffolded app is incomplete: ${required} is missing; refusing to build a partial app."
    exit 1
  fi
done
msg_ok "Scaffolded Backstage evaluation app at ${BACKSTAGE_APP_DIR} (yarn.lock seed fetched by create-app from upstream master; see the evaluation notes)"

msg_info "Seeding Backstage environment and PostgreSQL database"
if [[ -s "$BACKSTAGE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # server and PostgreSQL already agree on the database password and
  # backend secret stored there. setup_postgresql_db would likewise
  # create a second, mismatched credential instead of updating the
  # role, so it is skipped on this path too.
  msg_info "Existing ${BACKSTAGE_ENV_FILE} preserved; secrets not regenerated"
else
  backstage_db_password="$(openssl rand -hex 32)"
  backstage_backend_secret="$(openssl rand -hex 32)"
  # Pre-create the credentials files mode 0600 so the helper append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$BACKSTAGE_DB_CREDS_FILE"
    : >"$BACKSTAGE_CREDS_FILE"
  )
  PG_DB_NAME="backstage" PG_DB_USER="backstage" PG_DB_PASS="$backstage_db_password" PG_DB_SCHEMA_PERMS="true" PG_DB_CREDS_FILE="$BACKSTAGE_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$BACKSTAGE_DB_CREDS_FILE"
  (
    umask 077
    {
      printf '# Backstage EVALUATION scaffold service environment (generated at install time, mode 0600).\n'
      printf '# EVALUATION ONLY: guest sign-in plus allow-all permissions in the scaffolded\n'
      printf '# backend code. Never expose this service beyond a trusted network.\n'
      printf 'POSTGRES_HOST=127.0.0.1\n'
      printf 'POSTGRES_PORT=5432\n'
      printf 'POSTGRES_USER=backstage\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$backstage_db_password"
      printf 'BACKEND_SECRET=%s\n' "$backstage_backend_secret"
      printf 'BACKSTAGE_HOST=%s\n' "$BACKSTAGE_HOST"
      printf 'BACKSTAGE_PORT=%s\n' "$BACKSTAGE_PORT"
      printf 'BACKSTAGE_BASE_URL=%s\n' "$BACKSTAGE_BASE_URL"
    } >"$BACKSTAGE_ENV_FILE"
  )
  unset backstage_db_password backstage_backend_secret
  msg_ok "Generated Backstage PostgreSQL password and backend secret into the mode-0600 env file (never printed)"
fi
chmod 600 "$BACKSTAGE_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
# The PostgreSQL password itself also lives in the mode-0600 database
# credentials file written by setup_postgresql_db.
if [[ ! -s "$BACKSTAGE_CREDS_FILE" ]]; then
  (
    umask 077
    {
      printf '# Backstage operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$BACKSTAGE_ENV_FILE"
      printf '# The PostgreSQL password also lives in %s (mode 0600).\n' "$BACKSTAGE_DB_CREDS_FILE"
      printf 'POSTGRES_HOST=%s\n' "$(backstage_env_value POSTGRES_HOST)"
      printf 'POSTGRES_PORT=%s\n' "$(backstage_env_value POSTGRES_PORT)"
      printf 'POSTGRES_USER=%s\n' "$(backstage_env_value POSTGRES_USER)"
      printf 'POSTGRES_PASSWORD=%s\n' "$(backstage_env_value POSTGRES_PASSWORD)"
      printf 'BACKEND_SECRET=%s\n' "$(backstage_env_value BACKEND_SECRET)"
      printf 'BACKSTAGE_BASE_URL=%s\n' "$(backstage_env_value BACKSTAGE_BASE_URL)"
    } >"$BACKSTAGE_CREDS_FILE"
  )
  msg_ok "Wrote operator credentials to ${BACKSTAGE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$BACKSTAGE_CREDS_FILE"

msg_info "Writing Backstage evaluation config overrides"
cat <<EOF >"$BACKSTAGE_EVAL_CONFIG_FILE"
# EVALUATION ONLY -- installer-managed overrides for the scaffolded
# Backstage demo app in ${BACKSTAGE_APP_DIR}. This file is loaded
# LAST (after app-config.yaml and app-config.production.yaml), so it
# wins for the keys below. It contains no secrets: the backend auth
# secret is referenced from the environment.
#
# WARNING: the scaffolded app signs every visitor in as one shared
# guest identity and imports the allow-all permission policy in
# packages/backend/src/index.ts. That posture cannot be fixed from
# configuration alone; it needs operator code changes (a real auth
# provider in packages/app and packages/backend, plus a restrictive
# permission policy). Never expose this evaluation instance beyond a
# trusted network, and never point it at real organizational data.
app:
  baseUrl: ${BACKSTAGE_BASE_URL}
backend:
  baseUrl: ${BACKSTAGE_BASE_URL}
  listen: "${BACKSTAGE_LISTEN}"
  cors:
    origin: ${BACKSTAGE_BASE_URL}
  auth:
    keys:
      - secret: \${BACKEND_SECRET}
EOF
msg_ok "Wrote evaluation config overrides to ${BACKSTAGE_EVAL_CONFIG_FILE}"

msg_info "Building Backstage evaluation app (yarn install, yarn tsc, yarn build:backend; this takes several minutes)"
cd "$BACKSTAGE_APP_DIR" || exit 1
if ! $STD yarn install; then
  msg_error "yarn install failed; the service was not created. The scaffold at ${BACKSTAGE_APP_DIR} is preserved for inspection; fix the cause and re-run the build steps documented in the install notes."
  exit 1
fi
if ! $STD yarn tsc; then
  msg_error "yarn tsc failed; the service was not created. The scaffold at ${BACKSTAGE_APP_DIR} is preserved for inspection."
  exit 1
fi
if ! $STD yarn build:backend; then
  msg_error "yarn build:backend failed; the service was not created. The scaffold at ${BACKSTAGE_APP_DIR} is preserved for inspection."
  exit 1
fi
if [[ ! -f "${BACKSTAGE_APP_DIR}/packages/backend/dist/bundle.tar.gz" ]]; then
  msg_error "Build did not produce packages/backend/dist/bundle.tar.gz; refusing to enable a service with no backend bundle."
  exit 1
fi
# Mirror the upstream backend Dockerfile runtime step without Docker:
# extract the just-built bundle over the tree so the node entrypoint
# exists at packages/backend/dist/index.cjs.js. The full development
# dependency tree stays installed on purpose: this is the operator's
# app workspace for evaluation and further development, not a slim
# production image.
$STD tar -xzf "${BACKSTAGE_APP_DIR}/packages/backend/dist/bundle.tar.gz" -C "$BACKSTAGE_APP_DIR"
if [[ ! -f "${BACKSTAGE_APP_DIR}/packages/backend/dist/index.cjs.js" ]]; then
  msg_error "Extracted bundle has no packages/backend/dist/index.cjs.js entrypoint; refusing to enable a dead service."
  exit 1
fi
msg_ok "Built Backstage evaluation app"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/backstage.service
[Unit]
Description=Backstage developer portal (EVALUATION scaffold: guest auth, allow-all permissions, demo catalog -- not production)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${BACKSTAGE_ENV_FILE}
Environment=NODE_ENV=production
WorkingDirectory=${BACKSTAGE_APP_DIR}
ExecStart=/usr/bin/node packages/backend --config app-config.yaml --config app-config.production.yaml --config ${BACKSTAGE_EVAL_CONFIG_FILE}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q backstage
systemctl restart backstage
msg_ok "Created Service"

msg_info "Waiting for Backstage site probe"
if ! backstage_wait_for_site; then
  msg_error "Backstage did not pass the GET / probe within 180 seconds on $(backstage_env_host):$(backstage_env_port). Check: journalctl -u backstage"
  exit 1
fi
msg_ok "Backstage site probe passed"

case "$(backstage_env_value BACKSTAGE_BASE_URL)" in
http://127.0.0.1:*)
  msg_info "Warning: BACKSTAGE_BASE_URL is the loopback placeholder. The browser can only use this address from inside the container or through a tunnel. For LAN or public use, preset var_backstage_base_url before creating the container (or update BACKSTAGE_BASE_URL/BACKSTAGE_HOST/BACKSTAGE_PORT in ${BACKSTAGE_ENV_FILE} plus the matching values in ${BACKSTAGE_EVAL_CONFIG_FILE}), front it with a TLS reverse proxy, and restart: systemctl restart backstage."
  ;;
*)
  # A non-loopback base URL was seeded; nothing to warn about here.
  ;;
esac
case "$(backstage_env_host)" in
127.* | ::1 | localhost)
  msg_info "Note: Backstage binds loopback ($(backstage_env_host):$(backstage_env_port)) in evaluation mode. Front it with a TLS reverse proxy on your public hostname for LAN or public use, keep BACKSTAGE_BASE_URL matching how users reach it, and/or set BACKSTAGE_HOST/BACKSTAGE_PORT in ${BACKSTAGE_ENV_FILE} and restart the service."
  ;;
*)
  msg_info "Warning: Backstage binds $(backstage_env_host):$(backstage_env_port) in plain HTTP in EVALUATION mode (guest sign-in, allow-all permissions). Do not expose it raw to the internet; restrict it to a trusted network and/or front it with a TLS reverse proxy on your public hostname, and keep BACKSTAGE_BASE_URL matching how users reach it."
  ;;
esac
msg_info "EVALUATION ONLY: anyone who can reach this service is signed in as the shared guest user with all permissions allowed, over the scaffolded demo catalog (examples/entities.yaml and friends). Upstream is explicit that this standalone install is not production-ready and that configuring a real auth provider is operator code work in ${BACKSTAGE_APP_DIR} (packages/app sign-in page plus backend auth module), followed by a rebuild via /usr/bin/update."
msg_info "Note: the scaffolded demo scaffolder template and TechDocs generation expect Docker (techdocs generator runIn docker in app-config.yaml); those demo paths will fail inside this LXC until you reconfigure them, for example the TechDocs generator runIn local setting."
msg_info "Note: upgrades are manual in your app repo at ${BACKSTAGE_APP_DIR}: yarn backstage-cli versions:bump, template diffs and codemods per the upstream Keeping Backstage Updated guide, then /usr/bin/update rebuilds the current source and restarts. This installer pins @backstage/create-app@${BACKSTAGE_CREATE_APP_VERSION} (Backstage 1.58.0 package set, Yarn ${BACKSTAGE_YARN_VERSION}); create-app fetches its yarn.lock seed from upstream master by design, so dependency resolution follows the seed plus the pinned template versions."

motd_ssh
customize
cleanup_lxc
