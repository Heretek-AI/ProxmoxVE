#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SillyTavern/SillyTavern

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SillyTavern (SillyTavern/SillyTavern) built natively from GitHub release
# source on Node.js 24, patched to keep writable backups/extensions under
# $SILLYTAVERN_VAR, seeded once with loopback basic auth and mode-0600 secrets.
SILLYTAVERN_VERSION="${SILLYTAVERN_VERSION:-latest}"
SILLYTAVERN_HOST="${SILLYTAVERN_HOST:-${var_sillytavern_host:-127.0.0.1}}"
SILLYTAVERN_PORT="${SILLYTAVERN_PORT:-${var_sillytavern_port:-18134}}"

readonly SILLYTAVERN_ROOT="/opt/sillytavern"
readonly SILLYTAVERN_RELEASES_DIR="${SILLYTAVERN_ROOT}/releases"
readonly SILLYTAVERN_CURRENT_LINK="${SILLYTAVERN_ROOT}/current"
readonly SILLYTAVERN_VAR_DIR="${SILLYTAVERN_ROOT}/var"
readonly SILLYTAVERN_DATA_DIR="${SILLYTAVERN_VAR_DIR}/data"
readonly SILLYTAVERN_CONFIG_FILE="${SILLYTAVERN_ROOT}/config/config.yaml"
readonly SILLYTAVERN_ENV_FILE="${SILLYTAVERN_ROOT}/sillytavern.env"
readonly SILLYTAVERN_CREDS_FILE="/root/sillytavern-credentials.txt"
readonly SILLYTAVERN_VERSION_FILE="${SILLYTAVERN_ROOT}/.installed_version"
readonly SILLYTAVERN_LAUNCHER="/usr/local/bin/sillytavern"
readonly SILLYTAVERN_DEFAULT_HOST="127.0.0.1"
readonly SILLYTAVERN_DEFAULT_PORT="18134"

sillytavern_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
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

sillytavern_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! sillytavern_port_valid SILLYTAVERN_PORT "$SILLYTAVERN_PORT"; then
  exit 1
fi
if ! sillytavern_host_valid "$SILLYTAVERN_HOST"; then
  msg_error "Invalid SILLYTAVERN_HOST value: $SILLYTAVERN_HOST"
  exit 1
fi
if [[ "$SILLYTAVERN_VERSION" != "latest" && (! "$SILLYTAVERN_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$SILLYTAVERN_VERSION" == *".."*) ]]; then
  msg_error "Invalid SILLYTAVERN_VERSION value: $SILLYTAVERN_VERSION"
  exit 1
fi

sillytavern_config_bind() {
  local bind=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    bind="$(sed -n 's/^[[:space:]]*ipv4:[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$bind" in
  \"*\" | \'*\') bind="${bind:1:${#bind}-2}" ;;
  *) ;;
  esac
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*) bind="$SILLYTAVERN_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$bind"
}

sillytavern_config_port() {
  local port=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^port:[[:space:]]*\([0-9]*\).*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$SILLYTAVERN_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$SILLYTAVERN_PORT"
  fi
  printf '%s\n' "$port"
}

sillytavern_config_username() {
  local user=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    user="$(sed -n 's/^  username:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  printf '%s\n' "${user:-admin}"
}

sillytavern_config_password() {
  local pass=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    pass="$(sed -n 's/^  password:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  printf '%s\n' "$pass"
}

sillytavern_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

sillytavern_health_once() {
  local probe_url="$1" user pass result code body
  user="$(sillytavern_config_username)"
  pass="$(sillytavern_config_password)"
  if [[ -z "$pass" ]]; then
    return 1
  fi
  case "${user}${pass}" in
  *\"* | *\\* | *$'\n'*)
    return 1
    ;;
  *)
    ;;
  esac
  result="$(printf 'user = "%s:%s"\n' "$user" "$pass" | curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -K - -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${result##*$'\n'}"
  body="${result%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"pkgVersion"'* ]]
}

sillytavern_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(sillytavern_probe_host "$(sillytavern_config_bind)")"
  port="$(sillytavern_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/version"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/version"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if sillytavern_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

sillytavern_render_config() {
  local template="$1" out="$2" bind="$3" port="$4" password="$5"
  local bind_value="$bind" tmp
  case "$bind_value" in
  localhost)
    bind_value="$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    ;;
  esac
  umask 077
  tmp="$(mktemp "${out}.tmp.XXXXXX")"
  if ! cp -- "$template" "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! sed -i \
    -e "s|__SILLYTAVERN_BIND__|${bind_value}|g" \
    -e "s|__SILLYTAVERN_PORT__|${port}|g" \
    -e "s|__SILLYTAVERN_PASSWORD__|${password}|g" \
    "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if grep -q '__SILLYTAVERN_' "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 600 "$tmp"
  if ! mv -n -- "$tmp" "$out"; then
    rm -f -- "$tmp"
    return 1
  fi
  if [[ -e "$tmp" || -L "$tmp" ]]; then
    rm -f -- "$tmp"
    return 1
  fi
  return 0
}

sillytavern_seed_config() {
  local config_dir sample password
  config_dir="$(dirname -- "$SILLYTAVERN_CONFIG_FILE")"
  mkdir -p -- "$config_dir"
  chmod 700 "$config_dir"
  if [[ -e "$SILLYTAVERN_CONFIG_FILE" || -L "$SILLYTAVERN_CONFIG_FILE" ]]; then
    msg_info "Existing ${SILLYTAVERN_CONFIG_FILE} preserved; basic-auth password not regenerated"
    chmod 600 "$SILLYTAVERN_CONFIG_FILE" 2>/dev/null || true
    return 0
  fi
  sample="${SILLYTAVERN_CURRENT_LINK}/share/sillytavern/config.yaml"
  if [[ ! -f "$sample" ]]; then
    msg_error "SillyTavern seed template missing at ${sample}"
    return 1
  fi
  password="$(openssl rand -hex 32)"
  if [[ ${#password} -ne 64 ]]; then
    msg_error "Failed to generate SillyTavern basic-auth password"
    return 1
  fi
  if ! sillytavern_render_config "$sample" "$SILLYTAVERN_CONFIG_FILE" "$SILLYTAVERN_HOST" "$SILLYTAVERN_PORT" "$password"; then
    unset password
    msg_error "Failed to render ${SILLYTAVERN_CONFIG_FILE}"
    return 1
  fi
  unset password
  msg_ok "Seeded ${SILLYTAVERN_CONFIG_FILE} (mode 0600, generated basic-auth password for admin, never printed)"
}

sillytavern_seed_env_file() {
  if [[ -e "$SILLYTAVERN_ENV_FILE" || -L "$SILLYTAVERN_ENV_FILE" ]]; then
    msg_info "Existing ${SILLYTAVERN_ENV_FILE} preserved"
  else
    (
      umask 077
      {
        printf '# SillyTavern launcher environment (systemd EnvironmentFile, mode 0600).\n'
        printf 'SILLYTAVERN_VAR=%s\n' "$SILLYTAVERN_VAR_DIR"
        printf 'SILLYTAVERN_CONFIG=%s\n' "$SILLYTAVERN_CONFIG_FILE"
        printf 'SILLYTAVERN_DATA=%s\n' "$SILLYTAVERN_DATA_DIR"
        printf 'NODE_ENV=production\n'
      } >"$SILLYTAVERN_ENV_FILE"
    )
    msg_ok "Wrote ${SILLYTAVERN_ENV_FILE} (mode 0600)"
  fi
  chmod 600 "$SILLYTAVERN_ENV_FILE"
}

sillytavern_write_credentials() {
  local user pass
  if [[ ! -e "$SILLYTAVERN_CREDS_FILE" && ! -L "$SILLYTAVERN_CREDS_FILE" ]]; then
    user="$(sillytavern_config_username)"
    pass="$(sillytavern_config_password)"
    if [[ -n "$pass" ]]; then
      (
        umask 077
        {
          printf '# SillyTavern operator credentials (generated at install time, mode 0600).\n'
          printf 'username=%s\n' "$user"
          printf 'password=%s\n' "$pass"
        } >"$SILLYTAVERN_CREDS_FILE"
      )
      msg_ok "Wrote operator credentials to ${SILLYTAVERN_CREDS_FILE} (mode 0600, never printed)"
    fi
    unset pass
  fi
  chmod 600 "$SILLYTAVERN_CREDS_FILE" 2>/dev/null || true
}

sillytavern_resolve_tag() {
  if [[ "$SILLYTAVERN_VERSION" != "latest" ]]; then
    printf '%s\n' "${SILLYTAVERN_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/SillyTavern/SillyTavern/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

sillytavern_patch_and_prepare() {
  local app_dir="$1" src_dir="$2" share_dir="$3"
  node - "$app_dir" "$src_dir" "$share_dir" <<'NODEPATCH'
const fs = require("fs");
const path = require("path");
const appDir = process.argv[2];
const srcDir = process.argv[3];
const shareDir = process.argv[4];

const constPath = path.join(appDir, "src/constants.js");
let constTxt = fs.readFileSync(constPath, "utf8");
if (!constTxt.includes("sillyTavernStateRoot")) {
  constTxt = constTxt.replace(
    "export const PUBLIC_DIRECTORIES = {",
    "import path from 'node:path';\nconst sillyTavernStateRoot = process.env.SILLYTAVERN_VAR;\nexport const PUBLIC_DIRECTORIES = {"
  );
  constTxt = constTxt.replace(
    "backups: 'backups/',",
    "backups: sillyTavernStateRoot ? path.join(sillyTavernStateRoot, 'backups') : 'backups/',"
  );
  constTxt = constTxt.replace(
    "globalExtensions: 'public/scripts/extensions/third-party',",
    "globalExtensions: sillyTavernStateRoot ? path.join(sillyTavernStateRoot, 'extensions/third-party') : 'public/scripts/extensions/third-party',"
  );
  fs.writeFileSync(constPath, constTxt, "utf8");
}

const usersPath = path.join(appDir, "src/users.js");
let usersTxt = fs.readFileSync(usersPath, "utf8");
usersTxt = usersTxt.replace(
  "const backupDirectory = path.join(process.cwd(), PUBLIC_DIRECTORIES.backups, '_migration', currentDate);",
  "const backupDirectory = path.resolve(PUBLIC_DIRECTORIES.backups, '_migration', currentDate);"
);
fs.writeFileSync(usersPath, usersTxt, "utf8");

let seed = fs.readFileSync(path.join(srcDir, "default/config.yaml"), "utf8");
seed = seed
  .replace(/^listen: false$/m, "listen: true")
  .replace(/^  ipv4: 0\.0\.0\.0$/m, "  ipv4: __SILLYTAVERN_BIND__")
  .replace(/^port: 8000$/m, "port: __SILLYTAVERN_PORT__")
  .replace(/^  enabled: true\n(?=  # Browser to use)/m, "  enabled: false\n")
  .replace(/^basicAuthMode: false$/m, "basicAuthMode: true")
  .replace(/^  username: "user"$/m, '  username: "admin"')
  .replace(/^  password: "password"$/m, '  password: "__SILLYTAVERN_PASSWORD__"');
fs.mkdirSync(shareDir, { recursive: true });
fs.writeFileSync(path.join(shareDir, "config.yaml"), seed, "utf8");
NODEPATCH
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "SillyTavern requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving SillyTavern upstream release"
RELEASE_TAG="$(sillytavern_resolve_tag)" || {
  msg_error "Failed to resolve latest SillyTavern release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved SillyTavern (${RELEASE_TAG})"

msg_info "Building SillyTavern (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/SillyTavern/SillyTavern/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download SillyTavern archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export NODE_ENV=production
  cd "${BUILD_TMP}/src"
  $STD npm ci --no-audit --no-fund --loglevel=error --no-progress --omit=dev --ignore-scripts \
    --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD node ./docker/build-lib.js
)

RELEASE_DIR="${SILLYTAVERN_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/sillytavern-app" "${RELEASE_DIR}.staging/share/sillytavern"
for entry in src public default plugins server.js plugins.js webpack.config.js package.json package-lock.json LICENSE README.md index.d.ts jsconfig.json node_modules dist; do
  if [[ -e "${BUILD_TMP}/src/${entry}" ]]; then
    cp -a "${BUILD_TMP}/src/${entry}" "${RELEASE_DIR}.staging/sillytavern-app/"
  fi
done
sillytavern_patch_and_prepare "${RELEASE_DIR}.staging/sillytavern-app" "${BUILD_TMP}/src" "${RELEASE_DIR}.staging/share/sillytavern"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$SILLYTAVERN_CURRENT_LINK"
msg_ok "Built SillyTavern (${RELEASE_TAG})"

msg_info "Installing native SillyTavern launcher"
_launcher_tmp="$(mktemp "${SILLYTAVERN_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

SILLYTAVERN_ROOT="/opt/sillytavern"
SILLYTAVERN_CURRENT="${SILLYTAVERN_ROOT}/current"
SILLYTAVERN_APP="${SILLYTAVERN_CURRENT}/sillytavern-app"
SILLYTAVERN_NODE="${SILLYTAVERN_NODE:-node}"
SILLYTAVERN_NODE_MAJOR="24"

case "${1:-}" in
-h | --help)
  printf 'Usage: sillytavern [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${SILLYTAVERN_ROOT}/.installed_version" ]]; then
    printf 'sillytavern %s\n' "$(cat "${SILLYTAVERN_ROOT}/.installed_version")"
  else
    printf 'sillytavern unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'sillytavern: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

node_ver="$("$SILLYTAVERN_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${SILLYTAVERN_NODE_MAJOR}".* ]]; then
  printf 'sillytavern: error: requires Node %s.x; found %s\n' "$SILLYTAVERN_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

export SILLYTAVERN_VAR="${SILLYTAVERN_VAR:-${SILLYTAVERN_ROOT}/var}"
export SILLYTAVERN_CONFIG="${SILLYTAVERN_CONFIG:-${SILLYTAVERN_ROOT}/config/config.yaml}"
export SILLYTAVERN_DATA="${SILLYTAVERN_DATA:-${SILLYTAVERN_VAR}/data}"
export NODE_ENV="${NODE_ENV:-production}"

mkdir -p "$SILLYTAVERN_VAR" "$SILLYTAVERN_DATA" "${SILLYTAVERN_VAR}/backups" "${SILLYTAVERN_VAR}/extensions/third-party"
cd "$SILLYTAVERN_APP"
exec "$SILLYTAVERN_NODE" server.js --configPath "$SILLYTAVERN_CONFIG" --dataRoot "$SILLYTAVERN_DATA"
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$SILLYTAVERN_LAUNCHER"
msg_ok "Installed native SillyTavern launcher"

msg_info "Preparing SillyTavern state directories and configuration"
mkdir -p "$SILLYTAVERN_VAR_DIR" "$SILLYTAVERN_DATA_DIR" "${SILLYTAVERN_VAR_DIR}/backups" "${SILLYTAVERN_VAR_DIR}/extensions/third-party"
chmod 700 "$SILLYTAVERN_VAR_DIR" "$SILLYTAVERN_DATA_DIR"
sillytavern_seed_config
sillytavern_seed_env_file
sillytavern_write_credentials

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/sillytavern.service
[Unit]
Description=SillyTavern LLM Frontend Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${SILLYTAVERN_ENV_FILE}
ExecStart=${SILLYTAVERN_LAUNCHER}
WorkingDirectory=${SILLYTAVERN_VAR_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${SILLYTAVERN_VAR_DIR} ${SILLYTAVERN_ROOT}/config
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q sillytavern
systemctl restart sillytavern
msg_ok "Created Service"

msg_info "Waiting for SillyTavern authenticated health probe"
if ! sillytavern_wait_for_health; then
  msg_error "SillyTavern did not pass GET /version on $(sillytavern_probe_host "$(sillytavern_config_bind)"):$(sillytavern_config_port)"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$SILLYTAVERN_VERSION_FILE"
msg_ok "SillyTavern health probe passed"

motd_ssh
customize
cleanup_lxc
