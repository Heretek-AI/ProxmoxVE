#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Schaka/janitorr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Janitorr settings. All values can be preset for unattended installs.
#   JANITORR_VERSION   Release version to install (default: latest from
#                      Schaka/janitorr, or an exact version such as 2.2.2)
# Janitorr is a Kotlin/Spring Boot media-library cleanup daemon built with
# Java 25 (upstream jvmToolchain(25)) via Gradle bootJar. This installer
# provisions Temurin JDK 25 via setup_java, downloads the release source
# archive from Schaka/janitorr, builds janitorr.jar natively, creates
# /usr/local/bin/janitorr, and verifies Java >= 25 before enabling the
# service. Janitorr opens no listening socket (no embedded servlet
# container), so the probe below is process-based, never a fake HTTP
# curl. The installer seeds /opt/janitorr/var/janitorr/application.yml
# (mode 0600) from the sample template (every client and cleanup schedule
# disabled and dry-run true, writable paths rewritten under the state
# tree); existing configs are preserved and no daemon secrets are
# generated because all *arr/Jellyfin API keys are operator-supplied.
JANITORR_VERSION="${JANITORR_VERSION:-latest}"
JANITORR_REPO="Schaka/janitorr"
JANITORR_ROOT="/opt/janitorr"
JANITORR_JAR="/opt/janitorr/share/janitorr/janitorr.jar"
JANITORR_VERSION_FILE="/opt/janitorr/.version"
JANITORR_VAR_DIR="/opt/janitorr/var/janitorr"
JANITORR_CONFIG_FILE="${JANITORR_VAR_DIR}/application.yml"
JANITORR_ENV_FILE="/opt/janitorr/janitorr.env"
JANITORR_SAMPLE_FILE="/opt/janitorr/share/janitorr/application-template.yml"

if [[ "$JANITORR_VERSION" != "latest" && (! "$JANITORR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$JANITORR_VERSION" == *".."*) ]]; then
  msg_error "Invalid JANITORR_VERSION value: $JANITORR_VERSION (expected 'latest' or an exact version such as 2.2.2)"
  exit 1
fi

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1".
janitorr_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Escape a value for a sed replacement using | as the delimiter.
janitorr_sed_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//&/\\&}"
  value="${value//|/\\|}"
  printf '%s' "$value"
}

# Rewrite the sample's writable paths into the stable state tree.
janitorr_patch_config() {
  local log_replacement leaving_replacement
  log_replacement="$(janitorr_sed_escape "${JANITORR_VAR_DIR}/log/janitorr.log")"
  leaving_replacement="$(janitorr_sed_escape "${JANITORR_VAR_DIR}/leaving-soon")"
  sed -i \
    -e "s|/logs/janitorr\\.log|${log_replacement}|g" \
    -e "s|/data/media/leaving-soon|${leaving_replacement}|g" \
    "$JANITORR_CONFIG_FILE"
}

# Seed the editable config once under the stable state tree (mode 0600).
janitorr_seed_config() {
  mkdir -p "$JANITORR_VAR_DIR" "$JANITORR_VAR_DIR/log" "$JANITORR_VAR_DIR/leaving-soon"
  chmod 700 "$JANITORR_VAR_DIR"
  if [[ -s "$JANITORR_CONFIG_FILE" ]]; then
    chmod 600 "$JANITORR_CONFIG_FILE"
    msg_info "Existing ${JANITORR_CONFIG_FILE} preserved; client settings and API keys untouched"
    return 0
  fi
  if [[ ! -s "$JANITORR_SAMPLE_FILE" ]]; then
    msg_error "Packaged sample config ${JANITORR_SAMPLE_FILE} is missing; refusing to guess the Janitorr configuration."
    exit 1
  fi
  (
    umask 077
    cp "$JANITORR_SAMPLE_FILE" "$JANITORR_CONFIG_FILE"
  )
  janitorr_patch_config
  chmod 600 "$JANITORR_CONFIG_FILE"
  msg_ok "Seeded ${JANITORR_CONFIG_FILE} from the sample config (mode 0600, clients and cleanup schedules disabled, dry-run true)"
}

# Bounded process probe: Janitorr binds no socket, so success is:
# config and env files exist, the systemd service is active, and the
# same MainPID stays alive with janitorr.jar across two polls (or the
# journal shows the Spring startup line).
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

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Java 25 (Temurin JDK)"
JAVA_VERSION="25" setup_java
janitorr_major="$(janitorr_java_major)"
if [[ -z "$janitorr_major" ]] || ((janitorr_major < 25)); then
  msg_error "Janitorr requires Java 25 or newer on PATH (found: ${janitorr_major:-none}); refusing to enable a service the jar would reject."
  exit 1
fi
msg_ok "Installed Java 25 (java -version major ${janitorr_major})"
unset janitorr_major

msg_info "Downloading and building Janitorr from GitHub source"
if [[ "$JANITORR_VERSION" == "latest" ]]; then
  janitorr_api_url="https://api.github.com/repos/${JANITORR_REPO}/releases/latest"
  janitorr_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$janitorr_api_url" | jq -r '.tag_name // empty')"
  if [[ -z "$janitorr_tag" ]]; then
    msg_error "Failed to resolve latest Janitorr release tag from ${janitorr_api_url}"
    exit 1
  fi
else
  janitorr_tag="v${JANITORR_VERSION#v}"
fi
janitorr_resolved_ver="${janitorr_tag#v}"
janitorr_tmp_dir="$(mktemp -d /tmp/janitorr-build.XXXXXX)"
janitorr_tarball="${janitorr_tmp_dir}/janitorr.tar.gz"
janitorr_tar_url="https://github.com/${JANITORR_REPO}/archive/refs/tags/${janitorr_tag}.tar.gz"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$janitorr_tarball" "$janitorr_tar_url"; then
  rm -rf "$janitorr_tmp_dir"
  msg_error "Failed to download Janitorr source tarball from ${janitorr_tar_url}"
  exit 1
fi
tar -xzf "$janitorr_tarball" -C "$janitorr_tmp_dir"
janitorr_src_dir="$(find "$janitorr_tmp_dir" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "$janitorr_src_dir" || ! -f "${janitorr_src_dir}/gradlew" ]]; then
  rm -rf "$janitorr_tmp_dir"
  msg_error "Extracted Janitorr source archive is missing gradlew"
  exit 1
fi
chmod +x "${janitorr_src_dir}/gradlew"
if ! (
  cd "$janitorr_src_dir"
  GRADLE_USER_HOME="${janitorr_tmp_dir}/.gradle" GRADLE_OPTS="-Dorg.gradle.daemon=false" ./gradlew bootJar --no-daemon >/dev/null
); then
  rm -rf "$janitorr_tmp_dir"
  msg_error "Janitorr Gradle bootJar build failed"
  exit 1
fi
janitorr_built_jar="$(find "${janitorr_src_dir}/build/libs" -maxdepth 1 -name '*.jar' | head -n 1)"
if [[ -z "$janitorr_built_jar" || ! -s "$janitorr_built_jar" ]]; then
  rm -rf "$janitorr_tmp_dir"
  msg_error "Gradle bootJar produced no jar in build/libs"
  exit 1
fi
mkdir -p "$(dirname "$JANITORR_JAR")" "$JANITORR_VAR_DIR"
mv -f "$janitorr_built_jar" "$JANITORR_JAR"
chmod 0644 "$JANITORR_JAR"

# Derive the safe sample template from upstream application-template.yml
# with every client and cleanup schedule disabled and dry-run left true.
sed -E 's/^([[:space:]]+)enabled:[[:space:]]*true([[:space:]]*(#.*)?)$/\1enabled: false\2/' \
  "${janitorr_src_dir}/src/main/resources/application-template.yml" >"$JANITORR_SAMPLE_FILE"
chmod 0644 "$JANITORR_SAMPLE_FILE"
printf '%s\n' "$janitorr_resolved_ver" >"$JANITORR_VERSION_FILE"
rm -rf "$janitorr_tmp_dir"
unset janitorr_api_url janitorr_tag janitorr_tmp_dir janitorr_tarball janitorr_tar_url janitorr_src_dir janitorr_built_jar
msg_ok "Built and installed Janitorr v${janitorr_resolved_ver}"
unset janitorr_resolved_ver

msg_info "Creating Janitorr launcher"
cat <<'LAUNCHER_EOF' >/usr/local/bin/janitorr
#!/usr/bin/env bash
set -euo pipefail
JANITORR_JAVA="${JANITORR_JAVA:-java}"
JANITORR_JAR="/opt/janitorr/share/janitorr/janitorr.jar"
JANITORR_VERSION_FILE="/opt/janitorr/.version"
JANITORR_VAR="${JANITORR_VAR:-/opt/janitorr/var/janitorr}"
JANITORR_CONFIG="${JANITORR_CONFIG:-$JANITORR_VAR/application.yml}"

case "${1:-}" in
  -h|--help)
    printf 'Usage: janitorr [--help|--version]\n'
    exit 0
    ;;
  --version)
    ver="$(cat "$JANITORR_VERSION_FILE" 2>/dev/null || echo unknown)"
    printf 'janitorr %s\n' "$ver"
    exit 0
    ;;
  *)
    ;;
esac

mkdir -p "$JANITORR_VAR/log" "$JANITORR_VAR/leaving-soon"
exec "$JANITORR_JAVA" -jar "$JANITORR_JAR" "--spring.config.additional-location=optional:file:${JANITORR_CONFIG}" "$@"
LAUNCHER_EOF
chmod 0755 /usr/local/bin/janitorr
janitorr_version_probe="$(janitorr --version 2>/dev/null || true)"
msg_ok "Created launcher${janitorr_version_probe:+ (${janitorr_version_probe})}"
unset janitorr_version_probe

msg_info "Seeding Janitorr configuration"
janitorr_seed_config

msg_info "Creating Janitorr service environment"
if [[ -s "$JANITORR_ENV_FILE" ]]; then
  chmod 600 "$JANITORR_ENV_FILE"
  msg_info "Existing ${JANITORR_ENV_FILE} preserved"
else
  (
    umask 077
    cat <<EOF >"$JANITORR_ENV_FILE"
# Janitorr service environment (systemd EnvironmentFile, mode 0600).
# No generated secrets: client URLs and API keys live in
# ${JANITORR_CONFIG_FILE} (mode 0600). Keep this file root-only too.
JANITORR_VAR=${JANITORR_VAR_DIR}
# Optional JVM tuning for small containers.
JAVA_TOOL_OPTIONS=-Xms16m -Xmx256m
EOF
  )
  chmod 600 "$JANITORR_ENV_FILE"
  msg_ok "Created ${JANITORR_ENV_FILE} (mode 0600)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/janitorr.service
[Unit]
Description=Janitorr media library cleanup daemon (no listening socket)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${JANITORR_ENV_FILE}
ExecStart=/usr/local/bin/janitorr
WorkingDirectory=${JANITORR_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q janitorr
systemctl restart janitorr
msg_ok "Created Service"

msg_info "Waiting for Janitorr process probe"
if ! janitorr_wait_for_running; then
  msg_error "Janitorr did not pass the process probe within 120 seconds (service active with application.yml ${JANITORR_CONFIG_FILE} and env file present). The daemon binds no socket, so no HTTP probe exists; check: journalctl -u janitorr"
  exit 1
fi
msg_ok "Janitorr process probe passed"

msg_info "Note: Janitorr is a background cleanup scheduler with no web UI and no listening port; all Radarr/Sonarr/Jellyseerr/Jellyfin/Emby/stats services are external and not bundled, and no database is used."
msg_info "Note: the seeded ${JANITORR_CONFIG_FILE} (mode 0600) has every client and cleanup schedule disabled and dry-run true so the service starts safely. Enable only the clients and cleanup schedules you run, replace their placeholder URLs and API keys, set file-system.leaving-soon-dir/media-server-leaving-soon-dir to the same media paths your *arrs and Jellyfin use, keep dry-run on until you trust the rules, then: systemctl restart janitorr"
msg_info "Note: ${JANITORR_ENV_FILE} (mode 0600) pins JANITORR_VAR and optional JAVA_TOOL_OPTIONS; the installer generates no daemon secret. No generated credentials are printed. Back up ${JANITORR_VAR_DIR} (config) and ${JANITORR_ENV_FILE} if you customise them."

motd_ssh
customize
cleanup_lxc
