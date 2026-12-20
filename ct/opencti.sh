#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCTI-Platform/opencti

APP="OpenCTI"
var_tags="${var_tags:-threat-intelligence;security;stix2}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="opencti"
var_install="${NSAPP}-install"
color
catch_errors

OPENCTI_DEFAULT_PORT="18143"
OPENCTI_DEFAULT_VERSION="7.261215.0"
OPENCTI_ROOT="/opt/opencti"
OPENCTI_ENV_FILE="${OPENCTI_ROOT}/opencti.env"
OPENCTI_GITHUB_REPO="OpenCTI-Platform/opencti"

opencti_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

opencti_base_url_valid() {
  local url="$1"
  [[ "$url" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || return 1
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    local p="${BASH_REMATCH[1]}"
    (( ${#p} <= 5 && 10#$p >= 1 && 10#$p <= 65535 )) || return 1
  fi
  return 0
}

opencti_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

opencti_env_value() {
  local key="$1"
  local line
  [[ -r "$OPENCTI_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    printf '%s\n' "$val"
    return 0
  done < "$OPENCTI_ENV_FILE"
  return 1
}

opencti_env_port() {
  local val
  val="$(opencti_env_value "APP__PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$OPENCTI_DEFAULT_PORT"
  fi
}

opencti_health_once() {
  local port="$1"
  local key body code
  key="$(opencti_env_value "APP__HEALTH_ACCESS_KEY" || true)"
  local url="http://127.0.0.1:${port}/health"
  [[ -n "$key" ]] && url="http://127.0.0.1:${port}/health?health_access_key=${key}"
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qiE '"status"\s*:\s*"success"|ok' <<< "${body%$'\n'*}"
}

opencti_wait_for_health() {
  local port deadline
  port="$(opencti_env_port)"
  OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS="${OPENCTI_HEALTH_TIMEOUT_SECS:-240}"
  [[ "$OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS" =~ ^[0-9]{1,9}$ ]] && (( 10#$OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS > 0 )) || OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS=240
  deadline=$((SECONDS + 10#$OPENCTI_EFFECTIVE_HEALTH_TIMEOUT_SECS))
  while (( SECONDS < deadline )); do
    if opencti_health_once "$port"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

opencti_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! opencti_version_valid "$requested"; then
      msg_error "Invalid OPENCTI_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${OPENCTI_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && opencti_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$OPENCTI_DEFAULT_VERSION"
  fi
}

opencti_stage_release() {
  local version="$1"
  local app_next="${OPENCTI_ROOT}/app.next"
  local venv_next="${OPENCTI_ROOT}/.venv.next"
  local tmp_tar
  tmp_tar="$(mktemp /tmp/opencti.XXXXXX.tar.gz)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
    "https://github.com/${OPENCTI_GITHUB_REPO}/releases/download/${version}/opencti-release-${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
      "https://github.com/${OPENCTI_GITHUB_REPO}/releases/download/v${version}/opencti-release-v${version}.tar.gz" -o "$tmp_tar"; then
      rm -f "$tmp_tar"
      return 1
    fi
  fi

  rm -rf "$app_next" "$venv_next"
  mkdir -p "$app_next"
  if ! tar -xzf "$tmp_tar" -C "$app_next" --strip-components=1; then
    rm -rf "$tmp_tar" "$app_next"
    return 1
  fi
  rm -f "$tmp_tar"

  # See installer: upstream binding needs libpython3.11; do not rebuild
  # against 3.13. Install uv-managed CPython 3.11 for the bridge instead.
  if ! uv python install 3.11 >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  local opencti_py311_bin opencti_py311_home
  opencti_py311_bin="$(uv python find 3.11 2>/dev/null || true)"
  [[ -n "$opencti_py311_bin" && -x "$opencti_py311_bin" ]] || { rm -rf "$app_next" "$venv_next"; return 1; }
  opencti_py311_home="$(dirname "$(dirname "${opencti_py311_bin}")")"
  if ! printf '%s\n' "${opencti_py311_home}" >"${app_next}/../python311-home.txt.tmp" ||
    ! install -d -m 0755 "${OPENCTI_ROOT}/python311-shim" ||
    ! ln -sf "${opencti_py311_bin}" "${OPENCTI_ROOT}/python311-shim/python3" ||
    ! printf '#!/bin/sh\nexec "%s" "$@"\n' "${opencti_py311_home}/bin/python3.11-config" >"${OPENCTI_ROOT}/python311-shim/python3-config.tmp" ||
    ! chmod 0755 "${OPENCTI_ROOT}/python311-shim/python3-config.tmp"; then
    rm -rf "$app_next" "$venv_next" "${app_next}/../bin.opencti.next" "${app_next}/../python311-home.txt.tmp" "${OPENCTI_ROOT}/python311-shim/python3-config.tmp"
    return 1
  fi
  # Publish atomically only after both temp writes completed; keep the
  # previous files as .previous for rollback.
  [[ -f "${OPENCTI_ROOT}/python311-home.txt" ]] && cp -a "${OPENCTI_ROOT}/python311-home.txt" "${OPENCTI_ROOT}/python311-home.txt.previous"
  [[ -f "${OPENCTI_ROOT}/python311-shim/python3-config" ]] && cp -a "${OPENCTI_ROOT}/python311-shim/python3-config" "${OPENCTI_ROOT}/python311-shim/python3-config.previous"
  mv -f "${app_next}/../python311-home.txt.tmp" "${OPENCTI_ROOT}/python311-home.txt"
  mv -f "${OPENCTI_ROOT}/python311-shim/python3-config.tmp" "${OPENCTI_ROOT}/python311-shim/python3-config"
  # Stage the regenerated launcher (same content as the installer) so the
  # Python 3.11 bridge wiring reaches the restarted service on update.
  if ! cat >"${app_next}/../bin.opencti.next" <<EOF
#!/usr/bin/env bash
set -euo pipefail
OPENCTI_ROOT="${OPENCTI_ROOT}"
OPENCTI_ENV_FILE="${OPENCTI_ENV_FILE}"
EOF
  then
    rm -rf "$app_next" "$venv_next" "${app_next}/../bin.opencti.next"
    return 1
  fi
  if ! cat >>"${app_next}/../bin.opencti.next" <<'EOF'
if [[ -r "$OPENCTI_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$OPENCTI_ENV_FILE"
  set +a
fi
export PATH="${OPENCTI_ROOT}/python311-shim:${OPENCTI_ROOT}/.venv/bin:${PATH}"
if [[ -r "${OPENCTI_ROOT}/python311-home.txt" ]]; then
  opencti_py311_home="$(cat "${OPENCTI_ROOT}/python311-home.txt")"
  if [[ -d "${opencti_py311_home}/lib" ]]; then
    export LD_LIBRARY_PATH="${opencti_py311_home}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
  fi
fi
cd "${OPENCTI_ROOT}/app/opencti-platform/opencti-graphql"
exec node build/back.mjs "$@"
EOF
  then
    rm -rf "$app_next" "$venv_next" "${app_next}/../bin.opencti.next"
    return 1
  fi
  if ! chmod 0755 "${app_next}/../bin.opencti.next"; then
    rm -rf "$app_next" "$venv_next" "${app_next}/../bin.opencti.next"
    return 1
  fi

  local py313
  py313="$(command -v python3.13 || echo /usr/bin/python3.13)"
  if ! uv venv --python "$py313" "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  # Bridge venv (3.11) staged alongside; swapped in with the release.
  local bridge_next="${OPENCTI_ROOT}/.venv311.next"
  rm -rf "$bridge_next"
  if ! uv venv --python "${opencti_py311_bin}" "$bridge_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next" "$bridge_next"
    return 1
  fi
  if [[ -f "${app_next}/opencti-platform/opencti-graphql/src/python/requirements.txt" ]] &&
    ! uv pip install --no-build --python "${bridge_next}/bin/python" \
      -r "${app_next}/opencti-platform/opencti-graphql/src/python/requirements.txt" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next" "$bridge_next"
    return 1
  fi
  if [[ -f "${app_next}/opencti-platform/opencti-graphql/src/python/requirements.txt" ]] &&
    ! uv pip install --no-build --python "${venv_next}/bin/python" \
      -r "${app_next}/opencti-platform/opencti-graphql/src/python/requirements.txt" \
      "opentelemetry-exporter-prometheus==0.56b0" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

opencti_rollback_and_probe() {
  local app_dir="${OPENCTI_ROOT}/app"
  local app_prev="${OPENCTI_ROOT}/app.previous"
  local venv_dir="${OPENCTI_ROOT}/.venv"
  local venv_prev="${OPENCTI_ROOT}/.venv.previous"
  local bridge_dir="${OPENCTI_ROOT}/.venv311"
  local bridge_prev="${OPENCTI_ROOT}/.venv311.previous"

  systemctl stop opencti opencti-worker 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed" "${bridge_dir}.failed"
  # Move a live directory aside only when its backup exists; a swap that
  # failed part-way may have left one live tree untouched at its path.
  if [[ -d "$app_prev" && -e "$app_dir" ]]; then
    mv "$app_dir" "${app_dir}.failed" || msg_error "Could not move ${app_dir} aside"
  fi
  if [[ -d "$venv_prev" && -e "$venv_dir" ]]; then
    mv "$venv_dir" "${venv_dir}.failed" || msg_error "Could not move ${venv_dir} aside"
  fi
  if [[ -d "$bridge_prev" && -e "$bridge_dir" ]]; then
    mv "$bridge_dir" "${bridge_dir}.failed" || msg_error "Could not move ${bridge_dir} aside"
  fi
  # Restore a backup only when its live path is gone (mv into an existing
  # directory would nest the backup inside the live tree); always restart
  # services below rather than stranding them stopped.
  if [[ -d "$app_prev" && ! -e "$app_dir" ]]; then
    mv "$app_prev" "$app_dir" || true
  fi
  if [[ -d "$venv_prev" && ! -e "$venv_dir" ]]; then
    mv "$venv_prev" "$venv_dir" || true
  fi
  if [[ -d "$bridge_prev" && ! -e "$bridge_dir" ]]; then
    mv "$bridge_prev" "$bridge_dir" || true
  fi
  if [[ -f "${OPENCTI_ROOT}/bin.opencti.previous" ]]; then
    mv -f "${OPENCTI_ROOT}/bin.opencti.previous" "${OPENCTI_ROOT}/bin/opencti"
    ln -sf "${OPENCTI_ROOT}/bin/opencti" /usr/local/bin/opencti
  fi
  if [[ -f "${OPENCTI_ROOT}/python311-home.txt.previous" ]]; then
    mv -f "${OPENCTI_ROOT}/python311-home.txt.previous" "${OPENCTI_ROOT}/python311-home.txt"
  fi
  if [[ -f "${OPENCTI_ROOT}/python311-shim/python3-config.previous" ]]; then
    mv -f "${OPENCTI_ROOT}/python311-shim/python3-config.previous" "${OPENCTI_ROOT}/python311-shim/python3-config"
  fi

  if ! systemctl restart opencti; then
    msg_error "Rollback failed to restart opencti"
    return 1
  fi
  systemctl restart opencti-worker 2>/dev/null || true
  if ! opencti_wait_for_health; then
    msg_error "Rolled back OpenCTI, but /health probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /health"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/opencti ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi
  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.13" setup_uv
  fi

  local version=""
  version="$(opencti_resolve_version "${OPENCTI_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${OPENCTI_ROOT}/version.txt" ]]; then
    current_version="$(cat "${OPENCTI_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${OPENCTI_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! opencti_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${OPENCTI_ROOT}/app"
  local app_next="${OPENCTI_ROOT}/app.next"
  local app_prev="${OPENCTI_ROOT}/app.previous"
  local venv_dir="${OPENCTI_ROOT}/.venv"
  local venv_next="${OPENCTI_ROOT}/.venv.next"
  local venv_prev="${OPENCTI_ROOT}/.venv.previous"
  local bridge_dir="${OPENCTI_ROOT}/.venv311"
  local bridge_next="${OPENCTI_ROOT}/.venv311.next"
  local bridge_prev="${OPENCTI_ROOT}/.venv311.previous"

  msg_info "Stopping ${APP} services"
  systemctl stop opencti-worker opencti 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev" "$bridge_prev" "${OPENCTI_ROOT}/bin.opencti.previous"
  if ! { [[ ! -e "$app_dir" ]] || mv "$app_dir" "$app_prev"; } ||
    ! { [[ ! -e "$venv_dir" ]] || mv "$venv_dir" "$venv_prev"; } ||
    ! { [[ ! -e "$bridge_dir" ]] || mv "$bridge_dir" "$bridge_prev"; } ||
    ! mv "$app_next" "$app_dir" ||
    ! mv "$venv_next" "$venv_dir" ||
    ! mv "$bridge_next" "$bridge_dir"; then
    msg_error "Failed to swap staged release into place, rolling back"
    opencti_rollback_and_probe || true
    exit 1
  fi
  if [[ -f "${OPENCTI_ROOT}/bin.opencti.next" ]]; then
    if ! { { [[ ! -f "${OPENCTI_ROOT}/bin/opencti" ]] || { cp -a "${OPENCTI_ROOT}/bin/opencti" "${OPENCTI_ROOT}/bin.opencti.previous.tmp" && mv -f "${OPENCTI_ROOT}/bin.opencti.previous.tmp" "${OPENCTI_ROOT}/bin.opencti.previous"; }; } &&
      mv -f "${OPENCTI_ROOT}/bin.opencti.next" "${OPENCTI_ROOT}/bin/opencti" &&
      ln -sf "${OPENCTI_ROOT}/bin/opencti" /usr/local/bin/opencti; }; then
      rm -f "${OPENCTI_ROOT}/bin.opencti.previous.tmp"
      msg_error "Failed to install the regenerated launcher, rolling back"
      opencti_rollback_and_probe || true
      exit 1
    fi
  fi

  msg_info "Restarting ${APP} services"
  if ! systemctl restart opencti; then
    msg_error "Service restart failed after swap, rolling back"
    opencti_rollback_and_probe || true
    exit 1
  fi
  systemctl restart opencti-worker 2>/dev/null || true

  msg_info "Verifying ${APP} /health"
  if ! opencti_wait_for_health; then
    msg_error "/health probe failed after swap, rolling back"
    opencti_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${OPENCTI_ROOT}/version.txt"
  if [[ -f "$OPENCTI_ENV_FILE" ]] && ! grep -q '^APP__PYTHON_EXECUTION_VENV=' "$OPENCTI_ENV_FILE" 2>/dev/null; then
    printf 'APP__PYTHON_EXECUTION_VENV=%s\n' "${bridge_dir}/lib/python3.11/site-packages" >>"$OPENCTI_ENV_FILE"
    chmod 600 "$OPENCTI_ENV_FILE"
  fi
  rm -rf "$app_prev" "$venv_prev" "$bridge_prev" "${OPENCTI_ROOT}/bin.opencti.previous" "${OPENCTI_ROOT}/python311-home.txt.previous" "${OPENCTI_ROOT}/python311-shim/python3-config.previous"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  OPENCTI_PORT="${OPENCTI_PORT:-$OPENCTI_DEFAULT_PORT}"
  OPENCTI_BASE_URL="${OPENCTI_BASE_URL:-http://127.0.0.1:${OPENCTI_PORT}}"

  opencti_port_valid "OPENCTI_PORT" "$OPENCTI_PORT" || exit 1
  if ! opencti_base_url_valid "$OPENCTI_BASE_URL"; then
    msg_error "Invalid OPENCTI_BASE_URL '${OPENCTI_BASE_URL}'"
    exit 1
  fi

  export var_opencti_port="$OPENCTI_PORT"
  export var_opencti_base_url="$OPENCTI_BASE_URL"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it via an authenticated TLS reverse proxy pointing at (plain HTTP):${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}${IP}:${OPENCTI_PORT}${CL}"
fi
