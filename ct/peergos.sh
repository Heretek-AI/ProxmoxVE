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

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1". The
# standalone package bundles no JRE (the launcher resolves java
# from PATH, overridable via PEERGOS_JAVA), so the host runtime is
# part of the install contract on both first install and update.
peergos_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Listen port from the systemd unit (operator-editable after
# install), falling back to the tap registry port 18023 when unset
# or malformed.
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
# that 404s at the root (the tap formula's verified finding), so
# the service binds -listen-host localhost and the probe matches.
peergos_wait_for_ui() {
  local port deadline code
  port="$(peergos_service_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://localhost:${port}/" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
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

  if [[ ! -L /opt/peergos/current && ! -x /opt/peergos/current/bin/peergos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone package is the Peergos jar plus its launcher; it
  # bundles no JRE and the launcher resolves java from PATH. The jar
  # is built with Java 25 (upstream minimum). Fail before touching
  # the tap package when the runtime no longer matches.
  local java_major=""
  java_major="$(peergos_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < 25)); then
    msg_error "${APP} requires Java 25 or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (peergos-latest / peergos-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the peergos
  # standalone artifact is published this fails closed and leaves
  # the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/peergos-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps the current symlink after download +
  # checksum pass, so a failure before the swap leaves the running
  # version untouched. Roll back only when this attempt actually
  # changed the current symlink; an unconditional rollback would
  # silently downgrade to the previous version on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/peergos/current 2>/dev/null || true)
  if ! tap_pkg_update peergos latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/peergos/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback peergos || msg_error "Rollback failed"
      ln -sf /opt/peergos/current/bin/peergos /usr/local/bin/peergos 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/peergos/current/bin/peergos /usr/local/bin/peergos
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart peergos; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback peergos; then
      ln -sf /opt/peergos/current/bin/peergos /usr/local/bin/peergos
      systemctl restart peergos || true
    else
      msg_error "Rollback failed; check journalctl -u peergos"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Java runtime edge the version check does
  # not catch). Probe the web UI root before reporting success; on
  # failure roll back, restart the previous version, and probe that
  # too.
  if peergos_wait_for_ui; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web UI probe on the updated package; rolling back"
  if tap_pkg_rollback peergos; then
    ln -sf /opt/peergos/current/bin/peergos /usr/local/bin/peergos
    systemctl restart peergos || true
    if peergos_wait_for_ui; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web UI probe; check journalctl -u peergos"
    fi
  else
    msg_error "Rollback failed; check journalctl -u peergos"
  fi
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
echo -e "${INFO}${YW} The service binds the loopback name localhost:18023 by default (the tap formula service bind). For internet use, keep the loopback bind, put a TLS reverse proxy in front of http://localhost:18023/, add -public-domain <domain> -public-server true to ExecStart in /etc/systemd/system/peergos.service, then systemctl daemon-reload && systemctl restart peergos. Do not expose plain HTTP raw.${CL}"
echo -e "${INFO}${YW} Data and generated config (identity keys included): /opt/peergos/var/peergos (PEERGOS_PATH, mode 0700). The daemon generates it on first start -- nothing is seeded -- so back the whole directory up together. Java 25 (Temurin) is provisioned by the installer; the tap package bundles no JRE.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback peergos && systemctl restart peergos${CL}"
