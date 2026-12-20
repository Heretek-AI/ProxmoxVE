#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Schaka/janitorr

APP="Janitorr"
var_tags="${var_tags:-media;arr;cleanup}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/janitorr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="janitorr"
var_install="${NSAPP}-install"
color
catch_errors

JANITORR_VAR_DIR="/opt/janitorr/var/janitorr"
JANITORR_CONFIG_FILE="${JANITORR_VAR_DIR}/application.yml"
JANITORR_ENV_FILE="/opt/janitorr/janitorr.env"
JANITORR_JAR="/opt/janitorr/share/janitorr/janitorr.jar"
JANITORR_VERSION_FILE="/opt/janitorr/.version"
JANITORR_REPO="Schaka/janitorr"

# Major version of the java on PATH (empty when java is missing or
# unparsable). OpenJDK prints e.g. openjdk version "25.0.1".
janitorr_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Bounded process probe. Janitorr binds no listening socket (Spring
# Boot app without an embedded servlet container), so success is:
# editable config and env file exist, systemd service is active, and
# MainPID stays alive with janitorr.jar across two polls (or journal
# shows the Spring startup line).
janitorr_wait_for_running() {
  local deadline pid seen_pid=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$JANITORR_CONFIG_FILE" && -s "$JANITORR_ENV_FILE" ]] && systemctl is-active --quiet janitorr 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value janitorr 2>/dev/null || true)"
      case "$pid" in
      '' | *[!0-9]*)
        pid=""
        ;;
      *)
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "janitorr.jar" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u janitorr --no-pager -n 100 2>/dev/null | grep -q "Started JanitorrApplicationKt"; then
          return 0
        fi
      else
        seen_pid=""
      fi
    else
      seen_pid=""
    fi
    sleep 3
  done
  return 1
}

janitorr_rollback_and_probe() {
  local backup_jar="$1"
  if [[ -s "$backup_jar" ]]; then
    mv -f "$backup_jar" "$JANITORR_JAR"
    systemctl restart janitorr || true
    if janitorr_wait_for_running; then
      msg_error "Rolled back to the previous ${APP} version (running again); the update itself failed"
    else
      msg_error "Rollback version also failed the process probe; check journalctl -u janitorr"
    fi
  else
    msg_error "Rollback backup jar missing; check journalctl -u janitorr"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -s "$JANITORR_JAR" || ! -x /usr/local/bin/janitorr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$JANITORR_ENV_FILE" ]]; then
    msg_error "Janitorr env file ${JANITORR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$JANITORR_CONFIG_FILE" ]]; then
    msg_error "Janitorr config ${JANITORR_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local java_major=""
  java_major="$(janitorr_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < 25)); then
    msg_error "${APP} requires Java 25 or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  local api_url="https://api.github.com/repos/${JANITORR_REPO}/releases/latest"
  local release_json="" tag="" target_ver="" tarball_url="" current_ver=""
  if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$api_url")"; then
    msg_error "Failed to query latest ${APP} release from GitHub"
    exit 1
  fi
  tag="$(printf '%s' "$release_json" | jq -r '.tag_name // empty')"
  target_ver="${tag#v}"
  tarball_url="https://github.com/${JANITORR_REPO}/archive/refs/tags/${tag}.tar.gz"
  if [[ -z "$tag" || -z "$target_ver" ]]; then
    msg_error "Could not resolve latest tag from ${JANITORR_REPO}"
    exit 1
  fi
  current_ver="$(cat "$JANITORR_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at v${current_ver}"
    exit 0
  fi

  local tmp_dir="" tarball="" src_dir="" built_jar="" backup_jar="${JANITORR_JAR}.bak"
  tmp_dir="$(mktemp -d /tmp/janitorr-update.XXXXXX)"
  tarball="${tmp_dir}/janitorr.tar.gz"

  msg_info "Downloading and building ${APP} v${target_ver}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$tarball" "$tarball_url"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to download ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  tar -xzf "$tarball" -C "$tmp_dir"
  src_dir="$(find "$tmp_dir" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  if [[ -z "$src_dir" || ! -f "$src_dir/gradlew" ]]; then
    rm -rf "$tmp_dir"
    msg_error "Unexpected source archive layout for ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  chmod +x "$src_dir/gradlew"
  if ! (
    cd "$src_dir"
    GRADLE_USER_HOME="${tmp_dir}/.gradle" GRADLE_OPTS="-Dorg.gradle.daemon=false" ./gradlew bootJar --no-daemon >/dev/null
  ); then
    rm -rf "$tmp_dir"
    msg_error "Gradle bootJar build failed for ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  built_jar="$(find "${src_dir}/build/libs" -maxdepth 1 -name '*.jar' | head -n 1)"
  if [[ -z "$built_jar" || ! -s "$built_jar" ]]; then
    rm -rf "$tmp_dir"
    msg_error "Gradle bootJar produced no jar for ${APP} v${target_ver}; current version unchanged"
    exit 1
  fi
  msg_ok "Built ${APP} v${target_ver}"

  msg_info "Backing up existing ${APP} jar"
  if ! cp -a "$JANITORR_JAR" "$backup_jar"; then
    rm -rf "$tmp_dir"
    msg_error "Failed to back up ${APP} jar; running installation untouched"
    exit 1
  fi
  msg_info "Stopping Service"
  if ! systemctl stop janitorr; then
    rm -f "$backup_jar"
    rm -rf "$tmp_dir"
    msg_error "Failed to stop ${APP} service; running installation untouched"
    exit 1
  fi
  msg_ok "Stopped Service"
  if ! mv -f "$built_jar" "$JANITORR_JAR" || ! chmod 0644 "$JANITORR_JAR"; then
    msg_error "Failed to install ${APP} v${target_ver}; rolling back"
    janitorr_rollback_and_probe "$backup_jar"
    exit 1
  fi
  rm -rf "$tmp_dir"

  msg_info "Starting Service"
  if ! systemctl start janitorr; then
    msg_error "Failed to start ${APP} v${target_ver}; rolling back"
    janitorr_rollback_and_probe "$backup_jar"
    exit 1
  fi
  msg_ok "Started Service"

  if janitorr_wait_for_running; then
    printf '%s\n' "$target_ver" >"$JANITORR_VERSION_FILE"
    rm -f "$backup_jar"
    msg_ok "Updated ${APP} to v${target_ver} successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe on v${target_ver}; rolling back"
  janitorr_rollback_and_probe "$backup_jar"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} There is no web interface and no listening port: Janitorr is a background media-cleanup scheduler, so do not expect a local endpoint to open.${CL}"
echo -e "${INFO}${YW} Configuration: ${JANITORR_CONFIG_FILE} (mode 0600, seeded once under the stable state tree and preserved across updates). All clients are disabled and dry-run is true in the seeded sample; enable Sonarr/Radarr/Jellyfin/Emby/Jellyseerr/stats clients, replace the placeholder URLs and API keys, and restart with: systemctl restart janitorr.${CL}"
echo -e "${INFO}${YW} Service environment: ${JANITORR_ENV_FILE} (mode 0600, holds JANITORR_VAR and optional JAVA_TOOL_OPTIONS). No daemon secret is generated; API keys live only in the config file. Keep both files root-only.${CL}"
echo -e "${INFO}${YW} Filesystem access: for Leaving Soon symlinks, seeding validation and disk thresholds Janitorr needs the same media/leaving-soon paths as your *arrs and Jellyfin; edit file-system.* in ${JANITORR_CONFIG_FILE} and mount the same media layout into this container. Java 25 (Temurin) is provisioned by the installer.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update build the latest Schaka/janitorr release from source before stopping the service, back up the existing jar, re-probe the daemon, and roll back automatically on failure.${CL}"