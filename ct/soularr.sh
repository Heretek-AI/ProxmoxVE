#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mrusse/soularr

APP="Soularr"
var_tags="${var_tags:-media;music;arr}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional loopback bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind
# 127.0.0.1:18047. The tap launcher refuses non-loopback hosts because
# the unauthenticated WebUI can read and rewrite config.ini (which holds
# both API keys).
export var_soularr_host="${var_soularr_host:-}"
export var_soularr_port="${var_soularr_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/soularr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="soularr"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable service env outside the versioned tap keg (mirrors the
# formula brew-services env file). It holds only non-secret daemon
# settings (host, port, interval, WebUI toggle, var dir); Lidarr and
# Slskd API keys stay in config.ini under the var dir, never here.
SOULARR_ENV_FILE="/opt/soularr/soularr.env"

# Read one KEY from the per-service env file without executing it,
# decoding the systemd EnvironmentFile quoting/escaping rules so quoted
# values match what the service receives. Callers pass only the fixed
# non-secret key names below.
soularr_env_value() {
  local key="$1" raw value ch nxt out="" i=0 n=0
  raw="$(sed -n "s/^${key}=//p" "$SOULARR_ENV_FILE" 2>/dev/null | tail -n 1)"
  # systemd discards leading/trailing space/tab/CR outside quotes.
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  case "$raw" in
  "'"*"'")
    value="${raw:1:${#raw}-2}"
    ;;
  '"'*'"')
    value="${raw:1:${#raw}-2}"
    n=${#value}
    while ((i < n)); do
      ch="${value:i:1}"
      if [[ "$ch" == "\\" ]] && ((i + 1 < n)); then
        nxt="${value:i+1:1}"
        case "$nxt" in
        '"' | "\\" | '`' | '$')
          out+="$nxt"
          ;;
        *)
          out+="\\$nxt"
          ;;
        esac
        i=$((i + 2))
      else
        out+="$ch"
        i=$((i + 1))
      fi
    done
    value="$out"
    ;;
  *)
    # Unquoted: backslash escapes the next character; quotes after the
    # first non-whitespace character stay literal.
    value="$raw"
    n=${#value}
    while ((i < n)); do
      ch="${value:i:1}"
      if [[ "$ch" == "\\" ]] && ((i + 1 < n)); then
        out+="${value:i+1:1}"
        i=$((i + 2))
      else
        out+="$ch"
        i=$((i + 1))
      fi
    done
    value="$out"
    ;;
  esac
  printf '%s\n' "$value"
}

soularr_config_host() {
  local host=""
  if [[ -s "$SOULARR_ENV_FILE" ]]; then
    host="$(soularr_env_value SOULARR_HOST)"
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

soularr_config_port() {
  local port=""
  if [[ -s "$SOULARR_ENV_FILE" ]]; then
    port="$(soularr_env_value SOULARR_PORT)"
  fi
  if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then
    port="18047"
  elif ((10#$port > 65535)); then
    port="18047"
  fi
  printf '%s\n' "$port"
}

# Probe host for the validated loopback bind. The tap launcher only
# accepts loopback hosts; wildcard/LAN binds are rejected at install.
soularr_probe_host() {
  local host="$1"
  case "$host" in
  ::1 | "[::1]")
    printf '%s\n' "[::1]"
    ;;
  localhost | 127.*)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "127.0.0.1"
    ;;
  esac
}

# Bounded WebUI probe: upstream serves the unauthenticated WebUI at /
# with HTTP 200 once Flask/Waitress is listening.
soularr_wait_for_health() {
  local port host deadline code probe_url
  port="$(soularr_config_port)"
  host="$(soularr_probe_host "$(soularr_config_host)")"
  case "$host" in
  "[::1]")
    probe_url="http://[::1]:${port}/"
    ;;
  *)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap.
soularr_rollback_and_probe() {
  if tap_pkg_rollback soularr; then
    ln -sf /opt/soularr/current/bin/soularr /usr/local/bin/soularr
    systemctl restart soularr || true
    if soularr_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the WebUI probe; check journalctl -u soularr"
    fi
  else
    msg_error "Rollback failed; check journalctl -u soularr"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/soularr/current && ! -x /opt/soularr/current/bin/soularr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$SOULARR_ENV_FILE" ]]; then
    msg_error "Soularr env file ${SOULARR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.12 builds (the formula pins
  # python@3.12); the launcher refuses any other minor and resolves
  # python3.12 from PATH in a standalone package. Fail before touching
  # the tap package when the runtime no longer matches.
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (soularr-latest / soularr-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/soularr-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.2.3":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # the tap formula/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.2.3"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/soularr/current 2>/dev/null || true)
  if ! tap_pkg_update soularr "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/soularr/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      soularr_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/soularr/current/bin/soularr /usr/local/bin/soularr
  msg_ok "Updated ${APP} package"

  # A same-version update leaves current and .previous unchanged. If the
  # restart or WebUI probe then fails, rolling back would activate an
  # older .previous version that this attempt did not replace. Roll back
  # only when this attempt actually changed the active version.
  local current_updated=""
  current_updated=$(readlink /opt/soularr/current 2>/dev/null || true)
  local version_changed=0
  if [[ "$current_updated" != "$current_before" ]]; then
    version_changed=1
  fi

  msg_info "Restarting Service"
  if ! systemctl restart soularr; then
    if ((version_changed)); then
      msg_error "Failed to restart ${APP} on the updated package; rolling back"
      soularr_rollback_and_probe
    else
      msg_error "Failed to restart ${APP}; the update did not change the active version, so no rollback was performed"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a CPython minor mismatch or a broken launcher).
  # Probe the WebUI before reporting success; on failure roll back only
  # when this attempt changed the active version, restart the previous
  # version, and probe that too.
  if soularr_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  if ((version_changed)); then
    msg_error "${APP} did not pass the WebUI probe on the updated package; rolling back"
    soularr_rollback_and_probe
  else
    msg_error "${APP} did not pass the WebUI probe; the update did not change the active version, so no rollback was performed"
  fi
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192).
# The endpoint uses the loopback host/port configured for the install
# (SOULARR_HOST/SOULARR_PORT or the var_soularr_* launcher overrides,
# defaults 127.0.0.1:18047), never the container address, because the
# WebUI binds loopback only.
readonly CL_RESET="${CL}"
soularr_footer_host="${SOULARR_HOST:-${var_soularr_host:-127.0.0.1}}"
if [[ "$soularr_footer_host" == "::1" ]]; then
  soularr_footer_host="[::1]"
fi
soularr_footer_port="${SOULARR_PORT:-${var_soularr_port:-18047}}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Soularr WebUI (plain HTTP on loopback only; the packaged service has no TLS listener configured):%s\n%s%s%shttp://%s:%s%s\n%s%s Service env: /opt/soularr/soularr.env (mode 0600); editable config with your Lidarr/Slskd API keys: /opt/soularr/var/soularr/config.ini (mode 0600, seeded once from the packaged sample, never overwritten on updates).%s\n%s%s The WebUI has no authentication and can read/rewrite config.ini and delete failed-import folders: the installer binds loopback only by default and the tap launcher rejects non-loopback hosts. Remote access requires an SSH tunnel forward or an authenticated TLS reverse proxy in front of the loopback bind; never expose it raw.%s\n%s%s Lidarr and Slskd are NOT bundled. Edit config.ini to replace both placeholder API keys and set the [Lidarr] and [Slskd] host_url/download_dir entries; all three must share the same Slskd download directory, then restart: systemctl restart soularr.%s\n%s%s The standalone soularr .tar.zst package is not published yet (Python runtime relocation deferral noted in the tap formula); install and update fail closed until the homebrew-tap soularr-latest release exists.%s\n%s%s Updates pin exact version 1.2.3 (the per-package release manifest is releases-shaped, so tap_pkg_update latest fails closed) and roll back to the previously recorded version only when the update changed the active version and a previous version exists. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback soularr && systemctl restart soularr%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${soularr_footer_host}" "${soularr_footer_port}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
