#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://peergos.org/ | Server: https://github.com/Peergos/Peergos

APP="Peergos"
var_tags="${var_tags:-storage;social;encrypted}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/peergos-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="peergos"
var_install="${NSAPP}-install"
color
catch_errors

PEERGOS_JAR="/opt/peergos/share/peergos/Peergos.jar"
PEERGOS_VERSION_FILE="/opt/peergos/.version"
PEERGOS_REPO="Peergos/web-ui"

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1".
peergos_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Listen port from the systemd unit (operator-editable after
# install), falling back to 18023 when unset or malformed.
peergos_service_port() {
  local port=""
  if [[ -s /etc/systemd/system/peergos.service ]]; then
    port="$(sed -n 's/.*-port \([0-9][0-9]*\).*/\1/p' /etc/systemd/system/peergos.service | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18023"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18023"
  fi
  printf '%s\n' "$port"
}

# Bounded web UI probe: the daemon answers GET / with HTTP 200 once
# it is serving. The probe MUST use the name localhost, never the
# IP literal 127.0.0.1: upstream's web handler treats an IP-literal
# host as a domain name and serves the UI from a sandbox subpath
# that 404s at the root, so the service binds -listen-host localhost
# and the probe matches.
peergos_wait_for_ui() {
  local port deadline code
  port="$(peergos_service_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://localhost:${port}/" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

peergos_rollback_and_probe() {
  local backup_jar="$1"
  if [[ -s "$backup_jar" ]]; then
    mv -f "$backup_jar" "$PEERGOS_JAR"
    systemctl restart peergos || true
    if peergos_wait_for_ui; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web UI probe; check journalctl -u peergos"
    fi
  else
    msg_error "Rollback backup jar missing; check journalctl -u peergos"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -s "$PEERGOS_JAR" && ! -x /usr/local/bin/peergos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # The jar is built with Java 25 (upstream minimum). Fail before
  # touching the installed jar when the runtime no longer matches.
  local java_major=""
  java_major="$(peergos_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < 25)); then
    msg_error "${APP} requires Java 25 or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  local api_url="https://api.github.com/repos/${PEERGOS_REPO}/releases/latest"
  local release_json="" tag="" target_ver="" jar_url="" jar_sha256="" current_ver=""
  if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$api_url")"; then
    msg_error "Failed to query latest ${APP} release from GitHub"
    exit 1
  fi
  tag="$(printf '%s' "$release_json" | jq -r '.tag_name // empty')"
  target_ver="${tag#v}"
  jar_url="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name == "Peergos.jar") | .browser_download_url' | head -n 1)"
  jar_sha256="$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name == "Peergos.jar") | .digest // empty' | head -n 1)"
  if [[ -z "$target_ver" || -z "$jar_url" ]]; then
    msg_error "Could not resolve Peergos.jar download URL from latest release"
    exit 1
  fi
  current_ver="$(cat "$PEERGOS_VERSION_FILE" 2>/dev/null || true)"
  if [[ "$current_ver" == "$target_ver" ]]; then
    msg_ok "No update required. ${APP} is already at v${current_ver}"
    exit 0
  fi

  local tmp_dir="" staged_jar="" backup_jar="${PEERGOS_JAR}.bak"
  tmp_dir="$(mktemp -d /tmp/peergos-update.XXXXXX)"
  staged_jar="${tmp_dir}/Peergos.jar"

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
  if ! unzip -p "$staged_jar" META-INF/MANIFEST.MF >/dev/null 2>&1; then
    rm -rf "$tmp_dir"
    msg_error "Downloaded Peergos.jar is not a valid archive; current version unchanged"
    exit 1
  fi
  msg_ok "Downloaded and verified ${APP} v${target_ver}"

  msg_info "Stopping Service"
  systemctl stop peergos || true
  msg_ok "Stopped Service"

  cp -a "$PEERGOS_JAR" "$backup_jar"
  mv -f "$staged_jar" "$PEERGOS_JAR"
  chmod 0644 "$PEERGOS_JAR"
  rm -rf "$tmp_dir"

  msg_info "Starting Service"
  if ! systemctl start peergos; then
    msg_error "Failed to start ${APP} v${target_ver}; rolling back"
    peergos_rollback_and_probe "$backup_jar"
    exit 1
  fi
  msg_ok "Started Service"

  if peergos_wait_for_ui; then
    printf '%s\n' "$target_ver" >"$PEERGOS_VERSION_FILE"
    rm -f "$backup_jar"
    msg_ok "Updated ${APP} to v${target_ver} successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web UI probe on v${target_ver}; rolling back"
  peergos_rollback_and_probe "$backup_jar"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web interface (plain HTTP, loopback only -- reach it inside the container or through your reverse proxy; use the name localhost, an IP literal breaks the UI root):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://localhost:18023/${CL}"
echo -e "${INFO}${YW} First sign-up: each service start prints a single-use signup URL with a fresh token to the journal (journalctl -u peergos); mint more with PEERGOS_PATH=/opt/peergos/var/peergos peergos quota token create. New users get the upstream default 1 GiB quota.${CL}"
echo -e "${INFO}${YW} The service binds the loopback name localhost:18023 by default. For internet use, keep the loopback bind, put a TLS reverse proxy in front of http://localhost:18023/, add -public-domain <domain> -public-server true to ExecStart in /etc/systemd/system/peergos.service, then systemctl daemon-reload && systemctl restart peergos. Do not expose plain HTTP raw.${CL}"
echo -e "${INFO}${YW} Data and generated config (identity keys included): /opt/peergos/var/peergos (PEERGOS_PATH, mode 0700). The daemon generates it on first start -- nothing is seeded -- so back the whole directory up together. Java 25 (Temurin) is provisioned by the installer.${CL}"
