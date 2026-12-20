#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/grimmory-tools/grimmory

APP="Grimmory"
var_tags="${var_tags:-books;library;ebooks}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps loopback 127.0.0.1:18102 (plain HTTP).
export var_grimmory_host="${var_grimmory_host:-}"
export var_grimmory_port="${var_grimmory_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/grimmory-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="grimmory"
var_install="${NSAPP}-install"
color
catch_errors

GRIMMORY_DEFAULT_HOST="127.0.0.1"
GRIMMORY_DEFAULT_PORT="18102"
GRIMMORY_HEALTH_PATH="/api/v1/healthcheck"
GRIMMORY_ENV_FILE="/opt/grimmory/grimmory.env"
GRIMMORY_JAR="/opt/grimmory/share/grimmory/grimmory.jar"
GRIMMORY_VERSION_FILE="/opt/grimmory/.version"
GRIMMORY_REPO="grimmory-tools/grimmory"

# Major version of the java on PATH (empty when java is missing or
# unparsable). Temurin prints e.g. openjdk version "25.0.1".
grimmory_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed non-secret keys below.
grimmory_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GRIMMORY_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS/SERVER_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
grimmory_env_host() {
  local host=""
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    host="$(grimmory_env_value SERVER_ADDRESS)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GRIMMORY_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

grimmory_env_port() {
  local port=""
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    port="$(grimmory_env_value SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GRIMMORY_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GRIMMORY_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
grimmory_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream health route. In upstream
# v3.6.0 (HealthcheckController) GET /api/v1/healthcheck answers
# HTTP 200 with a JSON body carrying message "Pong" and nested
# data.status "UP"; the route is unauthenticated (SecurityConfig
# permitAll) and runs without querying the database.
grimmory_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"Pong"'* && "$body" == *'"UP"'* ]]
}

grimmory_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(grimmory_probe_host "$(grimmory_env_host)")"
  port="$(grimmory_env_port)"
  probe_url="http://${probe_host}:${port}${GRIMMORY_HEALTH_PATH}"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if grimmory_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Restore the backed-up jar, restart the previous version, and probe it.
# Used when an update fails after swapping grimmory.jar.
grimmory_rollback_and_probe() {
  local backup_jar="$1"
  if [[ -s "$backup_jar" ]]; then
    mv -f "$backup_jar" "$GRIMMORY_JAR"
    systemctl restart grimmory || true
    if grimmory_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the ${GRIMMORY_HEALTH_PATH} probe; check journalctl -u grimmory"
    fi
  else
    msg_error "Rollback backup jar missing; check journalctl -u grimmory"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -s "$GRIMMORY_JAR" || ! -x /usr/local/bin/grimmory ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$GRIMMORY_ENV_FILE" ]]; then
    msg_error "Grimmory env file ${GRIMMORY_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The jar is built with Java 25 (upstream minimum). Fail before touching
  # the installed jar when the runtime no longer matches.
  local java_major=""
  java_major="$(grimmory_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < 25)); then
    msg_error "${APP} requires Java 25 or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  local api_url="https://api.github.com/repos/${GRIMMORY_REPO}/releases/latest"
  local release_json="" tag="" target_ver="" jar_url="" jar_sha256="" current_ver=""
  if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$api_url")"; then
    msg_error "Failed to query latest ${APP} release from GitHub"
    exit 1
  fi
  tag="$(printf '%s' "$release_json" | jq -r '.tag_name // empty')"
  target_ver="${tag#v}"
  jar_url="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name == "grimmory.jar") | .browser_download_url' | head -n 1)"
  jar_sha256="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name == "grimmory.jar") | .digest // empty' | head -n 1)"
  if [[ -z "$target_ver" || -z "$jar_url" ]]; then
    msg_error "Could not resolve grimmory.jar download URL from latest release"
    exit 1
  fi
  current_ver="$(cat "$GRIMMORY_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at v${current_ver}"
    exit 0
  fi

  local tmp_dir="" staged_jar="" backup_jar="${GRIMMORY_JAR}.bak"
  tmp_dir="$(mktemp -d /tmp/grimmory-update.XXXXXX)"
  staged_jar="${tmp_dir}/grimmory.jar"

  msg_info "Downloading ${APP} v${target_ver}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$staged_jar" "$jar_url"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to download ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  if [[ "$jar_sha256" == sha256:* ]]; then
    local expected_hex="${jar_sha256#sha256:}"
    if ! printf '%s  %s\n' "$expected_hex" "$staged_jar" | sha256sum -c --status; then
      rm -rf "$tmp_dir"
      msg_error "SHA-256 verification failed for ${APP} v${target_ver}; current version unchanged"
      exit 1
    fi
  fi
  if ! unzip -p "$staged_jar" META-INF/MANIFEST.MF 2>/dev/null | grep -q "BookloreApplication"; then
    rm -rf "$tmp_dir"
    msg_error "Downloaded grimmory.jar failed Spring Boot manifest verification; current version unchanged"
    exit 1
  fi
  msg_ok "Downloaded and verified ${APP} v${target_ver}"

  msg_info "Backing up existing ${APP} jar"
  if ! cp -a "$GRIMMORY_JAR" "$backup_jar"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to back up ${APP} jar; running installation untouched"
    exit 1
  fi
  msg_info "Stopping Service"
  if ! systemctl stop grimmory; then
    rm -f "$backup_jar"
    rm -rf "$tmp_dir"
    msg_error "Failed to stop ${APP} service; running installation untouched"
    exit 1
  fi
  msg_ok "Stopped Service"
  if ! mv -f "$staged_jar" "$GRIMMORY_JAR" || ! chmod 0644 "$GRIMMORY_JAR"; then
    msg_error "Failed to install ${APP} v${target_ver}; rolling back"
    grimmory_rollback_and_probe "$backup_jar"
    exit 1
  fi
  rm -rf "$tmp_dir"

  msg_info "Starting Service"
  if ! systemctl start grimmory; then
    msg_error "Failed to start ${APP} v${target_ver}; rolling back"
    grimmory_rollback_and_probe "$backup_jar"
    exit 1
  fi
  msg_ok "Started Service"

  # Probe the health route before recording the new version marker; on
  # failure roll back, restart the previous version, and probe that too.
  if grimmory_wait_for_health; then
    printf '%s\n' "$target_ver" >"$GRIMMORY_VERSION_FILE"
    rm -f "$backup_jar"
    msg_ok "Updated ${APP} to v${target_ver} successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the ${GRIMMORY_HEALTH_PATH} probe on v${target_ver}; rolling back"
  grimmory_rollback_and_probe "$backup_jar"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Grimmory dashboard (plain HTTP on the container address; the packaged Spring Boot server has no TLS listener configured):%s\n%s%s%s%s:18102%s\n%s%s Service configuration and database secrets: /opt/grimmory/grimmory.env (mode 0600); operator copy with the generated database password: /root/grimmory-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s First visit: open /setup in the browser to create the initial admin account. No default credentials are seeded.%s\n%s%s MariaDB runs in this container (database and user grimmory); Flyway migrations embedded in grimmory.jar run automatically on first start and updates. Back up the database together with /opt/grimmory/var (data, bookdrop, books).%s\n%s%s The service binds loopback 127.0.0.1:18102 by default (SERVER_ADDRESS/SERVER_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update fetch the latest release from grimmory-tools/grimmory on GitHub, back up the existing jar, and roll back automatically if the health probe fails.%s\n%s%s Optional tools: ffmpeg (ffprobe) is installed for audiobook chapter extraction; Kobo epub-to-kepub conversion additionally needs kepubify on PATH (not bundled by this installer).%s\n%s%s Licence: AGPL-3.0-only (upstream grimmory-tools/grimmory).%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"