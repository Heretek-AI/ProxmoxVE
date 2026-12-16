#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mermaid-js/mermaid-live-editor

APP="Mermaid Live Editor"
var_tags="${var_tags:-diagram;editor;static-pwa}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_mermaid_live_editor_host / var_mermaid_live_editor_port
# before creating the container to change the bind the launcher
# renders; empty keeps the tap formula defaults (loopback
# 127.0.0.1:18029, plain HTTP).
export var_mermaid_live_editor_host="${var_mermaid_live_editor_host:-}"
export var_mermaid_live_editor_port="${var_mermaid_live_editor_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mermaid-live-editor-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Mermaid Live Editor" would not survive lowercasing with the
# hyphens intact).
NSAPP="mermaid-live-editor"
var_install="${NSAPP}-install"
color
catch_errors

# MERMAID_LIVE_EDITOR_HOST/MERMAID_LIVE_EDITOR_PORT from the
# per-service env file (operator-editable), falling back to the tap
# formula loopback bind 127.0.0.1:18029 when unset or malformed.
MERMAID_LIVE_EDITOR_ENV_FILE="/opt/mermaid-live-editor/mermaid-live-editor.env"

mermaid_live_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MERMAID_LIVE_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

mermaid_live_editor_config_host() {
  local host=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    host="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

mermaid_live_editor_config_port() {
  local port=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    port="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18029"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18029"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mermaid_live_editor_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded site probe: nginx answers GET / with a 2xx or 3xx status
# once it is serving the static site (the formula caveat check).
# Any other result keeps the loop going until the deadline.
mermaid_live_editor_wait_for_site() {
  local probe_host port deadline code probe_url
  probe_host="$(mermaid_live_editor_probe_host "$(mermaid_live_editor_config_host)")"
  port="$(mermaid_live_editor_config_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or nginx failed); keep probing.
      ;;
    esac
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/mermaid-live-editor/current && ! -x /opt/mermaid-live-editor/current/bin/mermaid-live-editor ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (mermaid-live-editor-latest / mermaid-live-editor-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mermaid-live-editor-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure. Known shared limitation (also on the merged
  # phanpy, bluesky-pds and lemmy installers): tap-pkg latest-resolution
  # expects a packages-shaped manifest, while the standalone publish job
  # ships a releases-shaped one, so a latest update may fail closed here
  # before activation with the current version unchanged. The pinned
  # install path does not resolve latest and is unaffected.
  local current_before=""
  current_before=$(readlink /opt/mermaid-live-editor/current 2>/dev/null || true)
  if ! tap_pkg_update mermaid-live-editor latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/mermaid-live-editor/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback mermaid-live-editor || msg_error "Rollback failed"
      ln -sf /opt/mermaid-live-editor/current/bin/mermaid-live-editor /usr/local/bin/mermaid-live-editor 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/mermaid-live-editor/current/bin/mermaid-live-editor /usr/local/bin/mermaid-live-editor
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart mermaid-live-editor; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback mermaid-live-editor; then
      ln -sf /opt/mermaid-live-editor/current/bin/mermaid-live-editor /usr/local/bin/mermaid-live-editor
      systemctl restart mermaid-live-editor || true
    else
      msg_error "Rollback failed; check journalctl -u mermaid-live-editor"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe GET / before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if mermaid_live_editor_wait_for_site; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the GET / probe on the updated package; rolling back"
  if tap_pkg_rollback mermaid-live-editor; then
    ln -sf /opt/mermaid-live-editor/current/bin/mermaid-live-editor /usr/local/bin/mermaid-live-editor
    systemctl restart mermaid-live-editor || true
    if mermaid_live_editor_wait_for_site; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the site probe; check journalctl -u mermaid-live-editor"
    fi
  else
    msg_error "Rollback failed; check journalctl -u mermaid-live-editor"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Mermaid Live Editor static site (plain HTTP on the container address; nginx here has no TLS listener configured):${CL}"
# Scheme-less on purpose: the launcher serves plain HTTP on port
# 18029 in this install behind your own TLS reverse proxy, and a
# bare host keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18029${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18029 by default (the tap formula service bind). For LAN or public use, set MERMAID_LIVE_EDITOR_HOST/MERMAID_LIVE_EDITOR_PORT in /opt/mermaid-live-editor/mermaid-live-editor.env (mode 0600), put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart mermaid-live-editor. Do not expose the plain-HTTP bind raw to the internet; the service worker and install prompts only appear over HTTPS.${CL}"
echo -e "${INFO}${YW} There is no database, account system, or server-side state: editing and preview render entirely in the browser, and share links encode the diagram in the URL itself. Nothing is stored on this host beyond the static site and the nginx runtime tree under /opt/mermaid-live-editor/var/mermaid-live-editor/run/nginx.${CL}"
echo -e "${INFO}${YW} Build-time configuration is baked into the package and cannot be changed at runtime without rebuilding it: the Actions PNG/SVG export links call the renderer at mermaid.ink, the Kroki export calls kroki.io (both contacted only when a user picks those actions), Mermaid Chart promo links are enabled, and analytics stays disabled.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback mermaid-live-editor && systemctl restart mermaid-live-editor${CL}"
