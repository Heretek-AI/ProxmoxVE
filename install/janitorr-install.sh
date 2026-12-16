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
#   JANITORR_VERSION   Tap package version (default: 2.2.2, the version
#                      pinned by homebrew-tap pkg/packages.json; the
#                      per-package release uses a releases-shaped manifest
#                      that tap-pkg's "latest" resolver cannot read, so keep
#                      this pin in step with the tap package)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the only arch
#                      the standalone pipeline publishes for this package)
#   TAP_RELEASE_BASE   Tap release base override (default: the per-package
#                      janitorr-latest rolling release)
# Janitorr is a Kotlin/Spring Boot media-library cleanup daemon built with
# Java 25 (upstream jvmToolchain(25)). The standalone package is script-only:
# a fat jar under share/janitorr plus the bin/janitorr launcher, with no JRE
# bundled, so this installer provisions Temurin JDK 25 via setup_java and
# verifies Java >= 25 before enabling the service. Janitorr opens no listening
# socket (no embedded servlet container), so tap port 18139 is reserved in
# homebrew-tap's registry only and the probe below is process-based, never a
# fake HTTP curl. The launcher seeds /opt/janitorr/var/janitorr/application.yml
# (mode 0600) on first start from the packaged sample (upstream's template
# with every client and cleanup schedule disabled and dry-run true, writable paths rewritten under
# the state tree); the installer preserves an existing config and never
# generates daemon secrets because all *arr/Jellyfin API keys are operator-
# supplied in that config. No database is used.
JANITORR_VERSION="${JANITORR_VERSION:-2.2.2}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state tree outside the versioned tap keg (mirrors the formula
# var/janitorr layout while surviving 'current' swaps). The config file is
# seeded from the packaged sample only if absent and holds client URLs/API
# keys; mode 0600 in a mode-0700 directory. The env file pins JANITORR_VAR
# there for systemd and carries optional JVM tuning; mode 0600.
JANITORR_VAR_DIR="/opt/janitorr/var/janitorr"
JANITORR_CONFIG_FILE="${JANITORR_VAR_DIR}/application.yml"
JANITORR_ENV_FILE="/opt/janitorr/janitorr.env"
JANITORR_SAMPLE_FILE="/opt/janitorr/current/share/janitorr/application-template.yml"

if [[ "$JANITORR_VERSION" != "latest" && (! "$JANITORR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$JANITORR_VERSION" == *".."*) ]]; then
  msg_error "Invalid JANITORR_VERSION value: $JANITORR_VERSION (expected an exact version such as 2.2.2)"
  exit 1
fi

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1". The
# standalone package bundles no JRE, so the runtime is part of the install
# and update contract.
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

# Rewrite the packaged sample's writable paths into the stable state tree.
# Only the two path literals are replaced; every other upstream comment,
# client block and placeholder key survives verbatim.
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
# Existing operator edits are never overwritten; a missing packaged sample
# fails closed instead of inventing an application.yml.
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
  msg_ok "Seeded ${JANITORR_CONFIG_FILE} from the packaged sample (mode 0600, clients and cleanup schedules disabled, dry-run true)"
}

# Bounded process probe: Janitorr binds no socket (tap port 18139 is
# reserved only), so success is: config and env files exist, the systemd
# service is active, and the same MainPID stays alive with a janitorr.jar
# command line across two polls (or the journal shows the Spring startup
# line). A daemon that exits at startup changes PID or state and fails.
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
        # All-digit PID passes through; the range check below applies.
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
  openssl \
  zstd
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

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (janitorr-latest / janitorr-<version>, never the repository-wide latest),
# so point tap-pkg at the rolling tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the janitorr
# standalone artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/janitorr-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Janitorr from the homebrew-tap standalone release"
# The version is pinned deliberately: tap_pkg_install's "latest" resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,"releases":{...}}), so a
# "latest" install finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install janitorr "$JANITORR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of janitorr failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=janitorr); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/janitorr/current/bin/janitorr ]]; then
  msg_error "Tap package activated but /opt/janitorr/current/bin/janitorr is missing or not executable."
  exit 1
fi
if [[ ! -s "$JANITORR_SAMPLE_FILE" ]]; then
  msg_error "Tap package activated but the packaged sample ${JANITORR_SAMPLE_FILE} is missing; refusing to guess the config layout."
  exit 1
fi
ln -sf /opt/janitorr/current/bin/janitorr /usr/local/bin/janitorr
janitorr_version_probe="$(janitorr --version 2>/dev/null || true)"
msg_ok "Installed Janitorr from the tap${janitorr_version_probe:+ (${janitorr_version_probe})}"
unset janitorr_version_probe

# The launcher embeds its Java runtime path. In the standalone package that
# is relocated to the PATH-resolved java default; an absolute path that does
# not exist here means the package was not relocated for standalone hosts.
# Fail closed instead of writing a unit that cannot start.
janitorr_launcher_java="$(sed -n 's/^JANITORR_JAVA="\(.*\)"$/\1/p' "$(readlink -f /opt/janitorr/current/bin/janitorr)" | head -n 1)"
case "$janitorr_launcher_java" in
/*)
  if [[ ! -x "$janitorr_launcher_java" ]]; then
    msg_error "Janitorr launcher points at nonexistent Java runtime ${janitorr_launcher_java}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
'${JANITORR_JAVA:-java}' | java)
  if ! command -v java >/dev/null 2>&1; then
    msg_error "Janitorr launcher Java runtime 'java' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "${janitorr_launcher_java:-java}" >/dev/null 2>&1; then
    msg_error "Janitorr launcher Java runtime '${janitorr_launcher_java}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset janitorr_launcher_java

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
# Optional JVM tuning for small containers (upstream's Docker recipe uses a
# tight heap; raise or remove if the scheduler needs more memory).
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
  msg_error "Janitorr did not pass the process probe within 120 seconds (service active with application.yml ${JANITORR_CONFIG_FILE} and env file present). The daemon binds no socket (reserved port 18139 only), so no HTTP probe exists; check: journalctl -u janitorr"
  exit 1
fi
msg_ok "Janitorr process probe passed"

msg_info "Note: Janitorr is a background cleanup scheduler with no web UI and no listening port (tap port 18139 is reserved in the registry only); all Radarr/Sonarr/Jellyseerr/Jellyfin/Emby/stats services are external and not bundled, and no database is used."
msg_info "Note: the seeded ${JANITORR_CONFIG_FILE} (mode 0600) has every client and cleanup schedule disabled and dry-run true so the service starts safely. Enable only the clients and cleanup schedules you run, replace their placeholder URLs and API keys, set file-system.leaving-soon-dir/media-server-leaving-soon-dir to the same media paths your *arrs and Jellyfin use, keep dry-run on until you trust the rules, then: systemctl restart janitorr"
msg_info "Note: ${JANITORR_ENV_FILE} (mode 0600) pins JANITORR_VAR and optional JAVA_TOOL_OPTIONS; the installer generates no daemon secret. No generated credentials are printed. Back up ${JANITORR_VAR_DIR} (config) and ${JANITORR_ENV_FILE} if you customise them."

motd_ssh
customize
cleanup_lxc
