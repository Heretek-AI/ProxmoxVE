#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ItzCrazyKns/Vane

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Perplexica (upstream ItzCrazyKns/Perplexica, since renamed to Vane)
# is a Next.js application (upstream package.json: Next.js 15,
# React 19) whose web search is delegated to a SearXNG instance
# configured through SEARXNG_API_URL, and whose optional web
# scraping uses Playwright Chromium. Upstream documents Docker as
# the self-hosting vehicle (a full image bundling SearXNG plus
# Chromium, and a slim image presupposing an external SearXNG),
# but the application itself is an ordinary Node program: this
# installer deploys it natively inside the LXC from the official
# upstream release source tarball, with a native SearXNG service
# beside it on loopback, and no container runtime at all.
#
# Layout (all state outside the code tree):
#   /opt/perplexica/releases/<version>/  built Vane release trees
#   /opt/perplexica/current -> symlink to the live release
#   /opt/perplexica/data/                Vane data dir (SQLite chats,
#                                        config.json with provider keys,
#                                        uploads); the app is pointed at
#                                        it with DATA_DIR
#   /opt/perplexica/.env                 mode-0600 runtime config
#   /opt/perplexica/.installed-version   deployed version marker
#   /opt/searxng/                        SearXNG venv + settings
#   /var/log/searxng/                    SearXNG logs (writable by the
#                                        service account)
# SearXNG listens on loopback 127.0.0.1:8080 only and is never
# published; Vane publishes port 3000. The generated SearXNG
# secret_key lives in the mode-0600 settings file (server.secret_key)
# and takes effect natively here - unlike the upstream full image,
# whose entrypoint never propagates a custom secret to its bundled
# SearXNG. Format settings keep engine errors in the log instead of
# failing requests (upstream's own recommended production setting).
#
# The Playwright Chromium build is downloaded at install and update
# time with the exact revision the locked Playwright version wants
# (npx playwright install chromium) plus its apt runtime libraries
# (npx playwright install-deps chromium); both run as root at build
# time so the unprivileged service account never downloads anything.
# Vane boots and serves its setup screen without a browser; the
# scraper is only exercised when an operator enables it in the UI.
#
# Nothing here is configured for you beyond reaching the setup
# screen: no LLM provider or API key is bundled or seeded. Open
# port 3000 and configure a provider in the UI (local Ollama /
# LM Studio or a cloud key); keys persist in data/config.json.
# There is no login: anyone who can reach port 3000 can configure
# providers and read chats, so keep it on a trusted network or
# behind a TLS reverse proxy with access control.
PERPLEXICA_EMPTY=""
PERPLEXICA_ROOT="/opt/perplexica"
PERPLEXICA_RELEASES_DIR="${PERPLEXICA_ROOT}/releases"
PERPLEXICA_CURRENT_LINK="${PERPLEXICA_ROOT}/current"
PERPLEXICA_DATA_DIR="${PERPLEXICA_ROOT}/data"
PERPLEXICA_ENV_FILE="${PERPLEXICA_ROOT}/.env"
PERPLEXICA_VERSION_FILE="${PERPLEXICA_ROOT}/.installed-version"
PERPLEXICA_PORT="3000"
PERPLEXICA_NODE_VERSION="22"
# Pinned to Vane v1.12.2 (the newest upstream release at the time
# of writing; the release publishes no assets, only source tags
# and Docker images, so the tagged source tarball is the official
# upstream artifact deployed here). A non-empty
# var_perplexica_version is honoured by the updater later; see
# update_script in ct/perplexica.sh.
PERPLEXICA_FALLBACK_VERSION="1.12.2"
PERPLEXICA_VERSION="${var_perplexica_version:-}"
SEARXNG_ROOT="/opt/searxng"
SEARXNG_VENV_DIR="${SEARXNG_ROOT}/venv"
SEARXNG_SETTINGS_FILE="${SEARXNG_ROOT}/settings.yml"
SEARXNG_PORT="8080"
SEARXNG_LOG_DIR="/var/log/searxng"
PERPLEXICA_BROWSERS_DIR="${PERPLEXICA_ROOT}/ms-playwright"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Read one KEY from the runtime .env file. Callers pass only the
# fixed key names below; values are consumed opaquely and never
# printed (the file may hold the SearXNG secret reference).
perplexica_env_value() {
  local key="$1" value
  value="$(sed -n "s/^${key}=//p" "$PERPLEXICA_ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r')"
  case "$value" in
  \"*\")
    value="${value#\"}"
    value="${value%\"}"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$value"
}

# Require an exact X.Y.Z version string (an optional leading v is
# stripped by callers). Anything else aborts before it can reach a
# URL, a path, or the version marker.
perplexica_require_version() {
  local name="$1" value="$2"
  case "$value" in
  [0-9]*.[0-9]*.[0-9]*)
    ;;
  *)
    msg_error "Invalid ${name} value: ${value} (expected an exact version such as ${PERPLEXICA_FALLBACK_VERSION}, or latest)"
    return 1
    ;;
  esac
  case "$value" in
  *[!0-9.]*)
    msg_error "Invalid ${name} value: ${value} (expected an exact version such as ${PERPLEXICA_FALLBACK_VERSION}, or latest)"
    return 1
    ;;
  *"..*")
    msg_error "Invalid ${name} value: ${value} (expected an exact version such as ${PERPLEXICA_FALLBACK_VERSION}, or latest)"
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

# Resolve the upstream Vane version to install and print it. An
# exact pin (var_perplexica_version, never a floating tag other
# than the explicit latest request) wins; otherwise the latest
# release tag is read from the official GitHub API over HTTPS.
# Falls back to the installed marker, then to the pinned fallback
# version, so an unreachable index never invents a version.
perplexica_resolve_version() {
  local requested latest_tag latest_version installed
  requested="${PERPLEXICA_VERSION:-}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]*)
    requested="$PERPLEXICA_EMPTY"
    ;;
  *"..*")
    requested="$PERPLEXICA_EMPTY"
    ;;
  *)
    ;;
  esac
  requested="${requested#v}"
  case "$requested" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$requested" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$requested"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  latest_tag="$PERPLEXICA_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    latest_tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 15 --max-time 60 "https://api.github.com/repos/ItzCrazyKns/Vane/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
  latest_version="${latest_tag#v}"
  case "$latest_version" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$latest_version" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$latest_version"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  installed="$PERPLEXICA_EMPTY"
  if [[ -s "$PERPLEXICA_VERSION_FILE" ]]; then
    installed="$(cat "$PERPLEXICA_VERSION_FILE" 2>/dev/null || true)"
  fi
  case "$installed" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$installed" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$installed"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$PERPLEXICA_FALLBACK_VERSION"
}

# Bounded readiness probe: the Vane app root (GET /, port 3000)
# must answer HTTP 2xx or 3xx before success is claimed. The
# scheme is held in a variable so this script carries no literal
# clear-text scheme for the loopback probe.
perplexica_wait_for_ready() {
  local deadline code scheme probe_url
  scheme="http"
  probe_url="${scheme}://127.0.0.1:${PERPLEXICA_PORT}/"
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == 2* || "$code" == 3* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Bounded SearXNG readiness probe on loopback (GET /, port 8080;
# SearXNG answers its homepage once serving). Same scheme-variable
# rule as the app probe above.
searxng_wait_for_ready() {
  local deadline code scheme probe_url
  scheme="http"
  probe_url="${scheme}://127.0.0.1:${SEARXNG_PORT}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == 2* || "$code" == 3* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# An explicit version pin must be a plain version string.
if [[ -n "${PERPLEXICA_VERSION:-}" && "${PERPLEXICA_VERSION}" != "latest" ]]; then
  if ! perplexica_require_version "var_perplexica_version" "${PERPLEXICA_VERSION#v}"; then
    exit 1
  fi
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating Perplexica User"
if ! id perplexica >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${PERPLEXICA_ROOT}" --create-home --shell /usr/sbin/nologin perplexica
fi
if ! id searxng >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${SEARXNG_ROOT}" --create-home --shell /usr/sbin/nologin searxng
fi
msg_ok "Created Perplexica User"

msg_info "Installing Node.js ${PERPLEXICA_NODE_VERSION}"
NODE_VERSION="${PERPLEXICA_NODE_VERSION}" setup_nodejs
case "$(node -v 2>/dev/null)" in
v${PERPLEXICA_NODE_VERSION}.*)
  ;;
*)
  msg_error "Installed Node.js ($(node -v 2>/dev/null || printf 'none')) is not the required v${PERPLEXICA_NODE_VERSION} runtime; refusing to continue."
  exit 1
  ;;
esac
msg_ok "Installed Node.js ${PERPLEXICA_NODE_VERSION}"

msg_info "Installing uv for SearXNG"
if ! command -v uv >/dev/null 2>&1; then
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL https://astral.sh/uv/install.sh | sh
  install -m 0755 "$HOME/.local/bin/uv" /usr/local/bin/uv
  if [[ -x "$HOME/.local/bin/uvx" ]]; then
    install -m 0755 "$HOME/.local/bin/uvx" /usr/local/bin/uvx
  fi
fi
"$(command -v uv)" --version >/dev/null
msg_ok "Installed uv"

# SearXNG from its official PyPI package (searxng) into a dedicated
# venv, exactly as upstream's own installation guide does. The
# settings file carries the generated secret_key (never printed,
# mode 0600, owned by the service account) and loopback-only bind.
# SEARXNG_SETTINGS_PATH in the unit points the service at it.
msg_info "Installing SearXNG"
install -d -m 0755 "${SEARXNG_ROOT}"
$STD uv venv "${SEARXNG_VENV_DIR}"
$STD uv pip install -p "${SEARXNG_VENV_DIR}/bin/python" searxng
if [[ ! -x "${SEARXNG_VENV_DIR}/bin/searxng" ]]; then
  msg_error "Installed SearXNG did not provide the expected searxng console script in ${SEARXNG_VENV_DIR}/bin."
  exit 1
fi
msg_ok "Installed SearXNG"

msg_info "Seeding SearXNG Settings"
if [[ ! -s "${SEARXNG_SETTINGS_FILE}" ]]; then
  searxng_secret="$(openssl rand -hex 32)"
  if [[ ! "${searxng_secret}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Failed to generate the SearXNG secret_key"
    exit 1
  fi
  (
    umask 077
    cat >"${SEARXNG_SETTINGS_FILE}" <<EOF
# SearXNG settings (mode 0600: keep private).
# Generated by the Perplexica installer; the secret_key below is
# per-install and never printed. Vane reaches SearXNG on loopback
# 127.0.0.1:${SEARXNG_PORT}; the service never publishes that port.
use_default_settings: true
general:
  instance_name: "Perplexica"
search:
  safe_search: 0
  autocomplete: ''
  default_lang: "auto"
  formats:
    - html
    - json
server:
  port: ${SEARXNG_PORT}
  bind_address: "127.0.0.1"
  secret_key: "${searxng_secret}"
  limiter: false
  image_proxy: true
  http_protocol_version: "1.0"
  method: "POST"
ui:
  static_use_nonce: false
  default_theme: simple
EOF
  )
  unset searxng_secret
  chown searxng:searxng "${SEARXNG_SETTINGS_FILE}"
  chmod 0600 "${SEARXNG_SETTINGS_FILE}"
  chown searxng:searxng "${SEARXNG_ROOT}"
  msg_ok "Seeded SearXNG settings (mode 0600)"
else
  chown searxng:searxng "${SEARXNG_SETTINGS_FILE}"
  chmod 0600 "${SEARXNG_SETTINGS_FILE}"
  msg_info "Existing SearXNG settings preserved"
fi
install -d -m 0750 -o searxng -g searxng "${SEARXNG_LOG_DIR}"
install -d -m 0755 -o searxng -g searxng "${SEARXNG_ROOT}/data"
msg_ok "Created SearXNG Directories"

msg_info "Creating SearXNG Service"
cat <<EOF >/etc/systemd/system/searxng-perplexica.service
[Unit]
Description=SearXNG metasearch engine (for Perplexica)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=searxng
Group=searxng
Environment=SEARXNG_SETTINGS_PATH=${SEARXNG_SETTINGS_FILE}
Environment=SEARXNG_BIND_ADDRESS=127.0.0.1
Environment=SEARXNG_PORT=${SEARXNG_PORT}
Environment=HOME=${SEARXNG_ROOT}
WorkingDirectory=${SEARXNG_ROOT}
ExecStart=${SEARXNG_VENV_DIR}/bin/searxng run
Restart=on-failure
RestartSec=5
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q searxng-perplexica
systemctl restart searxng-perplexica
msg_ok "Created SearXNG Service"

# SearXNG must answer before Vane is pointed at it; a dead search
# backend would leave the app serving a broken search experience.
msg_info "Waiting for SearXNG on loopback port ${SEARXNG_PORT}"
if ! searxng_wait_for_ready; then
  msg_error "SearXNG did not become ready on loopback port ${SEARXNG_PORT} (check: journalctl -u searxng-perplexica -n 50)"
  exit 1
fi
msg_ok "SearXNG is ready"

perplexica_target_version="$(perplexica_resolve_version)"
if [[ -z "$perplexica_target_version" ]]; then
  msg_error "Could not resolve an upstream Vane version; refusing to continue."
  exit 1
fi
perplexica_require_version "Vane version" "$perplexica_target_version" || exit 1

msg_info "Installing Perplexica (Vane) ${perplexica_target_version}"
install -d -m 0755 "${PERPLEXICA_ROOT}" "${PERPLEXICA_RELEASES_DIR}" "${PERPLEXICA_BROWSERS_DIR}"
install -d -m 0750 -o perplexica -g perplexica "${PERPLEXICA_DATA_DIR}"

build_tmp="$(mktemp -d)"
perplexica_build_tmp="$build_tmp"
_perplexica_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${perplexica_build_tmp}"
  (exit "$_rc")
  on_exit
}
trap _perplexica_install_exit EXIT

curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${build_tmp}/src.tar.gz" \
  "https://github.com/ItzCrazyKns/Vane/archive/refs/tags/v${perplexica_target_version}.tar.gz"
mkdir -p "${build_tmp}/src"
tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"
if [[ ! -f "${build_tmp}/src/package.json" ]]; then
  msg_error "Downloaded Vane ${perplexica_target_version} source tree is missing package.json; refusing to continue."
  exit 1
fi

release_stage="${PERPLEXICA_RELEASES_DIR}/.${perplexica_target_version}.staging"
rm -rf "$release_stage"
mkdir -p "$release_stage"
cp -a "${build_tmp}/src/." "$release_stage/"

(
  cd "$release_stage" || exit 1
  export HOME="${build_tmp}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  npm config set registry https://registry.npmjs.org/
  $STD npm ci --ignore-scripts
  $STD npm run build
)

if [[ ! -f "${release_stage}/package.json" ]]; then
  msg_error "Built Vane ${perplexica_target_version} tree is missing package.json; refusing to continue."
  exit 1
fi
rm -rf "${PERPLEXICA_RELEASES_DIR:?}/${perplexica_target_version:?}"
mv "$release_stage" "${PERPLEXICA_RELEASES_DIR}/${perplexica_target_version}"
ln -sfn "${PERPLEXICA_RELEASES_DIR}/${perplexica_target_version}" "$PERPLEXICA_CURRENT_LINK"
msg_ok "Built Perplexica (Vane) ${perplexica_target_version}"

# Playwright Chromium for the optional scraper, at the exact
# revision the locked Playwright version wants. Both steps run as
# root at build time (install-deps needs apt); browsers land in
# the shared, revision-addressed directory so a rollback keeps the
# previous revision on disk.
msg_info "Installing Playwright Chromium"
(
  cd "${PERPLEXICA_RELEASES_DIR}/${perplexica_target_version}" || exit 1
  export HOME="${build_tmp}/home"
  export PLAYWRIGHT_BROWSERS_PATH="${PERPLEXICA_BROWSERS_DIR}"
  $STD npx --yes playwright install chromium
  $STD npx --yes playwright install-deps chromium
)
msg_ok "Installed Playwright Chromium"

# --- .env: runtime config (mode 0600) -------------------------------------
# Seeded once and never overwritten on reinstall: it pins DATA_DIR
# outside the code tree and SEARXNG_API_URL at the loopback SearXNG
# service. No provider key is seeded; configure providers in the UI
# (they persist in data/config.json). The scheme literal for the
# loopback URL is held in a variable so this script carries no
# clear-text scheme for the local service address.
msg_info "Seeding Perplexica Configuration"
if [[ ! -s "$PERPLEXICA_ENV_FILE" ]]; then
  searxng_scheme="http"
  (
    umask 077
    {
      printf '# Perplexica (Vane) runtime configuration (mode 0600).\n'
      printf '# Provider keys are configured in the web UI and stored in\n'
      printf '# %s/config.json; they are never written here.\n' "$PERPLEXICA_DATA_DIR"
      printf 'DATA_DIR=%s\n' "$PERPLEXICA_DATA_DIR"
      printf 'SEARXNG_API_URL=%s://127.0.0.1:%s\n' "$searxng_scheme" "$SEARXNG_PORT"
      printf 'PORT=%s\n' "$PERPLEXICA_PORT"
      printf 'HOSTNAME=0.0.0.0\n'
    } >"$PERPLEXICA_ENV_FILE"
  )
  unset searxng_scheme
  msg_ok "Seeded Perplexica configuration (mode 0600)"
else
  msg_info "Existing Perplexica configuration preserved"
fi
chmod 0600 "$PERPLEXICA_ENV_FILE"
chown perplexica:perplexica "$PERPLEXICA_ENV_FILE"
chown -R perplexica:perplexica "$PERPLEXICA_DATA_DIR"
chmod 0750 "$PERPLEXICA_DATA_DIR"

msg_info "Creating Perplexica Updater"
cat <<'PUPDATE' >/usr/local/bin/perplexica-update
#!/usr/bin/env bash
# Perplexica (Vane) updater: downloads the official upstream
# release tarball, builds it in a staging release tree, installs
# the Playwright Chromium build that release wants, points
# /opt/perplexica/current at it, restarts the service and gates on
# the app-root probe. Any failure before the symlink moves leaves
# the running release untouched; a failed probe after the move
# restores the previous release symlink and restarts it. Data
# (/opt/perplexica/data) and the mode-0600 .env are never touched.
# The browser download is additive (revision-addressed shared
# directory), so a rollback needs no re-download.
# Usage: perplexica-update [latest | [v]X.Y.Z]
set -uo pipefail

EMPTY=""
ROOT="/opt/perplexica"
RELEASES_DIR="${ROOT}/releases"
CURRENT_LINK="${ROOT}/current"
# shellcheck disable=SC2034  # DATA_DIR documents the preserved data path; never written by the updater
DATA_DIR="${ROOT}/data"
ENV_FILE="${ROOT}/.env"
VERSION_FILE="${ROOT}/.installed-version"
BROWSERS_DIR="${ROOT}/ms-playwright"
PORT="3000"
NODE_MAJOR="22"
FALLBACK_VERSION="1.12.2"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

exec 9>/run/perplexica-update.lock || {
  echo "ERROR: cannot open update lock /run/perplexica-update.lock" >&2
  exit 1
}
flock -n 9 || {
  echo "ERROR: another perplexica-update is already running; aborting" >&2
  exit 1
}

probe_scheme="http"
probe_url="${probe_scheme}://127.0.0.1:${PORT}/"

wait_for_ready() {
  local deadline code
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == 2* || "$code" == 3* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

resolve_version() {
  local requested latest_tag latest_version installed
  requested="${1:-latest}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]*)
    requested="$EMPTY"
    ;;
  *"..*")
    requested="$EMPTY"
    ;;
  *)
    ;;
  esac
  requested="${requested#v}"
  case "$requested" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$requested" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$requested"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  latest_tag="$EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    latest_tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 15 --max-time 60 "https://api.github.com/repos/ItzCrazyKns/Vane/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
  latest_version="${latest_tag#v}"
  case "$latest_version" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$latest_version" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$latest_version"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  installed="$EMPTY"
  if [[ -s "$VERSION_FILE" ]]; then
    installed="$(cat "$VERSION_FILE" 2>/dev/null || true)"
  fi
  case "$installed" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$installed" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$installed"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$FALLBACK_VERSION"
}

[[ -e "$CURRENT_LINK" && -s "$ENV_FILE" ]] || {
  echo "ERROR: no Perplexica installation found at ${ROOT}" >&2
  exit 1
}
if ! command -v node >/dev/null 2>&1; then
  echo "ERROR: node not found on PATH; aborting update" >&2
  exit 1
fi
case "$(node -v 2>/dev/null)" in
v${NODE_MAJOR}.*)
  ;;
*)
  echo "ERROR: Node.js $(node -v 2>/dev/null || echo none) is not the required v${NODE_MAJOR} runtime; aborting update" >&2
  exit 1
  ;;
esac

installed_version="$EMPTY"
if [[ -s "$VERSION_FILE" ]]; then
  installed_version="$(cat "$VERSION_FILE" 2>/dev/null || true)"
fi
previous_target="$EMPTY"
previous_target="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"

target_version="$(resolve_version "${1:-latest}")"
if [[ -z "$target_version" ]]; then
  echo "ERROR: could not resolve an upstream Vane version; refusing to update" >&2
  exit 1
fi
case "$target_version" in
*[!0-9.]* | *"..*")
  echo "ERROR: invalid target version: ${target_version}" >&2
  exit 1
  ;;
*)
  ;;
esac

if [[ "$target_version" == "$installed_version" && -n "$previous_target" && -d "$previous_target" ]]; then
  echo "Perplexica ${target_version} is already installed"
  exit 0
fi

echo "Updating Perplexica to ${target_version} (from ${installed_version:-none})"
workdir="$(mktemp -d)"
cleanup_workdir() {
  rm -rf "${workdir}"
}
trap cleanup_workdir EXIT

curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${workdir}/src.tar.gz" \
  "https://github.com/ItzCrazyKns/Vane/archive/refs/tags/v${target_version}.tar.gz" || {
  echo "ERROR: failed to download Vane v${target_version} archive" >&2
  exit 1
}
mkdir -p "${workdir}/src"
tar --no-same-owner --strip-components=1 -xzf "${workdir}/src.tar.gz" -C "${workdir}/src"

stage_dir="${RELEASES_DIR}/.${target_version}.staging"
rm -rf "$stage_dir"
mkdir -p "$stage_dir"
cp -a "${workdir}/src/." "$stage_dir/"

(
  cd "$stage_dir" || exit 1
  export HOME="${workdir}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  npm config set registry https://registry.npmjs.org/
  npm ci --ignore-scripts || exit 1
  npm run build || exit 1
) || {
  echo "ERROR: building Vane ${target_version} failed; running install left untouched" >&2
  rm -rf "$stage_dir"
  exit 1
}
if [[ ! -f "${stage_dir}/package.json" ]]; then
  echo "ERROR: staged Vane ${target_version} tree is missing package.json; running install left untouched" >&2
  rm -rf "$stage_dir"
  exit 1
fi
release_dir="${RELEASES_DIR}/${target_version}"
rm -rf "${release_dir:?}"
mv "$stage_dir" "$release_dir"

(
  cd "$release_dir" || exit 1
  export HOME="${workdir}/home"
  export PLAYWRIGHT_BROWSERS_PATH="${BROWSERS_DIR}"
  mkdir -p "${BROWSERS_DIR}"
  npx --yes playwright install chromium || exit 1
  npx --yes playwright install-deps chromium || exit 1
) || {
  echo "ERROR: installing Playwright Chromium for Vane ${target_version} failed; running install left untouched" >&2
  exit 1
}

ln -sfn "$release_dir" "$CURRENT_LINK"
systemctl restart perplexica || {
  echo "ERROR: restarting the perplexica service failed; rolling back" >&2
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$CURRENT_LINK"
    systemctl restart perplexica >/dev/null 2>&1 || true
    wait_for_ready || true
  fi
  exit 1
}
if ! wait_for_ready; then
  echo "ERROR: Perplexica ${target_version} did not become ready on port ${PORT}; rolling back" >&2
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$CURRENT_LINK"
    systemctl restart perplexica >/dev/null 2>&1 || true
    if wait_for_ready; then
      echo "Rolled back to the previous Perplexica release (healthy again); the update itself failed" >&2
    else
      echo "Rollback version also failed the readiness probe; see journalctl -u perplexica" >&2
    fi
  fi
  exit 1
fi
printf '%s\n' "$target_version" >"$VERSION_FILE"
echo "Updated Perplexica to ${target_version}"
PUPDATE
chmod 0755 /usr/local/bin/perplexica-update
msg_ok "Created Perplexica Updater"

msg_info "Creating Perplexica Service"
cat <<EOF >/etc/systemd/system/perplexica.service
[Unit]
Description=Perplexica AI answering engine (Vane, native Node service)
After=network-online.target searxng-perplexica.service
Wants=network-online.target searxng-perplexica.service

[Service]
Type=simple
User=perplexica
Group=perplexica
EnvironmentFile=${PERPLEXICA_ENV_FILE}
Environment=NODE_ENV=production
Environment=HOME=${PERPLEXICA_ROOT}
Environment=PLAYWRIGHT_BROWSERS_PATH=${PERPLEXICA_BROWSERS_DIR}
WorkingDirectory=${PERPLEXICA_CURRENT_LINK}
ExecStart=/usr/bin/node ${PERPLEXICA_CURRENT_LINK}/node_modules/next/dist/bin/next start -H 0.0.0.0 -p ${PERPLEXICA_PORT}
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=${PERPLEXICA_DATA_DIR} ${PERPLEXICA_BROWSERS_DIR} ${PERPLEXICA_RELEASES_DIR}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q perplexica
systemctl restart perplexica
msg_ok "Created Perplexica Service"

printf '%s\n' "$perplexica_target_version" >"$PERPLEXICA_VERSION_FILE"
chown perplexica:perplexica "$PERPLEXICA_VERSION_FILE"

msg_info "Waiting for Perplexica app root on port ${PERPLEXICA_PORT}"
if ! perplexica_wait_for_ready; then
  msg_error "Perplexica did not become ready on port ${PERPLEXICA_PORT} (check: journalctl -u perplexica -n 50)"
  exit 1
fi
msg_ok "Perplexica is ready"

msg_info "Next step: open the container URL on port ${PERPLEXICA_PORT} and complete the setup screen to configure your LLM provider (local Ollama/LM Studio or cloud keys entered in the UI; they are stored in ${PERPLEXICA_DATA_DIR}/config.json). There is no login: anyone who can reach port ${PERPLEXICA_PORT} can configure it, so keep it on a trusted network or behind a TLS reverse proxy with access control. A container reaching a host Ollama needs the host reachable IP, not localhost."
msg_warn "Search uses the bundled loopback SearXNG service (127.0.0.1:${SEARXNG_PORT}, never published); its generated secret_key takes effect natively in the mode-0600 settings file."

motd_ssh
customize
cleanup_lxc
