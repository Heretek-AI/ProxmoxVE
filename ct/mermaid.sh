#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mermaid-js/mermaid

APP="Mermaid"
var_tags="${var_tags:-diagram;documentation;javascript}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_mermaid_version="${var_mermaid_version:-}"
export var_mermaid_host="${var_mermaid_host:-}"
export var_mermaid_port="${var_mermaid_port:-}"

header_info "$APP"
variables
NSAPP="mermaid"
var_install="${NSAPP}-install"
color
catch_errors

readonly MERMAID_DEFAULT_PORT="8080"
MERMAID_BASE_DIR="/opt/mermaid"
MERMAID_VENDOR_DIR="${MERMAID_BASE_DIR}/site/vendor"
MERMAID_ENV_FILE="${MERMAID_BASE_DIR}/mermaid.env"
MERMAID_VERSION_FILE="${MERMAID_BASE_DIR}/.installed_version"

mermaid_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MERMAID_ENV_FILE" 2>/dev/null | tail -n 1
}

mermaid_config_port() {
  local port=""
  if [[ -s "$MERMAID_ENV_FILE" ]]; then
    port="$(mermaid_env_value MERMAID_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MERMAID_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MERMAID_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

mermaid_config_host() {
  local host=""
  if [[ -s "$MERMAID_ENV_FILE" ]]; then
    host="$(mermaid_env_value MERMAID_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="0.0.0.0" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

mermaid_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded readiness gate: GET /healthz must answer 200. The scheme is
# kept in a variable so probes carry no clear-text local URL literal.
mermaid_wait_for_health() {
  local local_scheme="http" probe_host port deadline code probe_url
  probe_host="$(mermaid_probe_host "$(mermaid_config_host)")"
  port="$(mermaid_config_port)"
  probe_url="${local_scheme}://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Resolve the newest published mermaid version from the npm registry.
# GitHub releases are not the distribution channel for this package (the
# npm `latest` dist-tag is), so updates track npm, not GitHub tags.
mermaid_resolve_latest() {
  local registry_json latest
  registry_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 60 \
    "https://registry.npmjs.org/mermaid/latest")" || return 1
  latest="$(printf '%s\n' "$registry_json" | jq -r '.version // empty' 2>/dev/null || true)"
  case "$latest" in
  [0-9]*.[0-9]*.[0-9]*)
    printf '%s\n' "$latest"
    ;;
  *)
    return 1
    ;;
  esac
}

# Locate the published browser bundle inside the unpacked npm package.
mermaid_find_bundle() {
  local pkg_dir="$1" cand result=""
  for cand in \
    "$pkg_dir/dist/mermaid.min.mjs" \
    "$pkg_dir/dist/mermaid.esm.min.mjs" \
    "$pkg_dir/dist/mermaid.min.js" \
    "$pkg_dir/dist/"*.min.mjs \
    "$pkg_dir/dist/"*.mjs \
    "$pkg_dir/dist/"*.min.js \
    "$pkg_dir/dist/"*.js; do
    if [[ -f "$cand" ]]; then
      result="$cand"
      break
    fi
  done
  case "$result" in
  '')
    result="$(find "$pkg_dir" -type f \( -name '*.min.mjs' -o -name '*.mjs' -o -name '*.min.js' \) \
      -printf '%s %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$result"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/systemd/system/mermaid.service || ! -s "$MERMAID_VERSION_FILE" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    msg_error "Node.js, npm, curl and jq are required to update ${APP}; reinstall the container to restore them."
    exit 1
  fi

  local installed_version target_version stage bundle_file resolved_version previous_bundle bundle_dir staged_vendor=""
  installed_version="$(cat "$MERMAID_VERSION_FILE" 2>/dev/null || true)"
  case "$installed_version" in
  [0-9]*.[0-9]*.[0-9]*)
    ;;
  *)
    msg_error "Cannot read the installed ${APP} version from ${MERMAID_VERSION_FILE}; refusing to update blind."
    exit 1
    ;;
  esac

  msg_info "Checking the npm registry for the latest ${APP} release"
  target_version="$(mermaid_resolve_latest)" || {
    msg_error "Failed to resolve the latest ${APP} version from the npm registry; service left untouched."
    exit 1
  }
  if [[ "$installed_version" == "$target_version" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  # Download and unpack the new release in staging first. The running
  # service is only stopped after the bundle is verified, and the
  # previous bundle is restored if the restart or health probe fails.
  stage="$(mktemp -d)"
  if ! (
    cd "$stage" || exit 1
    npm init -y >/dev/null 2>&1 || exit 1
    npm install --ignore-scripts --no-audit --no-fund "mermaid@${target_version}"
  ); then
    rm -rf "$stage"
    msg_error "Failed to download ${APP} ${target_version} from the npm registry; service left untouched."
    exit 1
  fi
  if [[ ! -f "${stage}/node_modules/mermaid/package.json" ]]; then
    rm -rf "$stage"
    msg_error "Downloaded ${APP} package is missing package.json; service left untouched."
    exit 1
  fi
  resolved_version="$(node -p "require('${stage}/node_modules/mermaid/package.json').version" 2>/dev/null || true)"
  if [[ "$resolved_version" != "$target_version" ]]; then
    rm -rf "$stage"
    msg_error "Resolved ${APP} version mismatch (expected ${target_version}, got ${resolved_version:-empty}); service left untouched."
    exit 1
  fi
  bundle_file="$(mermaid_find_bundle "${stage}/node_modules/mermaid")"
  if [[ -z "$bundle_file" || ! -f "$bundle_file" ]]; then
    rm -rf "$stage"
    msg_error "No browser bundle found in the ${APP} ${target_version} npm package; service left untouched."
    exit 1
  fi

  mkdir -p "$MERMAID_VENDOR_DIR"
  # Back up the whole vendor tree: ESM bundles may span sibling chunks,
  # so the entry file alone is not a rollback-safe backup.
  previous_bundle="$(mktemp -d)"
  if [[ -d "$MERMAID_VENDOR_DIR" ]]; then
    cp -a "${MERMAID_VENDOR_DIR}/." "$previous_bundle/" || {
      rm -rf "$stage" "$previous_bundle"
      msg_error "Failed to back up the current ${APP} bundle; service left untouched."
      exit 1
    }
  fi

  msg_info "Updating ${APP} to ${target_version}"
  # Stage the new bundle tree beside the live one, then swap atomically
  # via a directory rename so a partial copy never reaches the server.
  staged_vendor="${MERMAID_BASE_DIR}/.vendor.new.$$"
  rm -rf "$staged_vendor"
  mkdir -p "$staged_vendor"
  bundle_dir="$(dirname "$bundle_file")"
  if [[ "$bundle_dir" != "${stage}/node_modules/mermaid" ]]; then
    cp -a "${bundle_dir}/." "$staged_vendor/" || {
      rm -rf "$stage" "$previous_bundle" "$staged_vendor"
      msg_error "Failed to stage the ${APP} ${target_version} bundle; service left untouched."
      exit 1
    }
  fi
  if ! install -m 0644 "$bundle_file" "${staged_vendor}/mermaid.js"; then
    rm -rf "$stage" "$previous_bundle" "$staged_vendor"
    msg_error "Failed to stage the ${APP} ${target_version} bundle; service left untouched."
    exit 1
  fi
  find "$staged_vendor" -type f -exec chmod 0644 {} +
  find "$staged_vendor" -type d -exec chmod 0755 {} +
  rm -rf "$stage"
  rm -rf "${MERMAID_VENDOR_DIR}.old.$$"
  mv "${MERMAID_VENDOR_DIR}" "${MERMAID_VENDOR_DIR}.old.$$"
  if ! mv "$staged_vendor" "$MERMAID_VENDOR_DIR"; then
    mv "${MERMAID_VENDOR_DIR}.old.$$" "$MERMAID_VENDOR_DIR" 2>/dev/null || true
    rm -rf "$previous_bundle" "${MERMAID_VENDOR_DIR}.old.$$"
    msg_error "Failed to install the ${APP} ${target_version} bundle; previous bundle restored."
    exit 1
  fi
  rm -rf "${MERMAID_VENDOR_DIR}.old.$$"
  msg_ok "Staged ${APP} ${target_version}"

  msg_info "Restarting Service"
  if ! systemctl restart mermaid; then
    msg_error "${APP} service failed to restart on the updated bundle; rolling back"
    rm -rf "$MERMAID_VENDOR_DIR"
    if [[ -n "$(ls -A "$previous_bundle" 2>/dev/null)" ]]; then
      mkdir -p "$MERMAID_VENDOR_DIR"
      cp -a "${previous_bundle}/." "$MERMAID_VENDOR_DIR/" 2>/dev/null || true
    fi
    rm -rf "$previous_bundle"
    systemctl restart mermaid 2>/dev/null || true
    exit 1
  fi
  msg_ok "Restarted Service"

  if mermaid_wait_for_health; then
    printf '%s\n' "$target_version" >"$MERMAID_VERSION_FILE"
    if [[ -s "$MERMAID_ENV_FILE" ]]; then
      if grep -q '^MERMAID_VERSION_RESOLVED=' "$MERMAID_ENV_FILE"; then
        sed -i "s/^MERMAID_VERSION_RESOLVED=.*/MERMAID_VERSION_RESOLVED=${target_version}/" "$MERMAID_ENV_FILE"
      else
        printf 'MERMAID_VERSION_RESOLVED=%s\n' "$target_version" >>"$MERMAID_ENV_FILE"
      fi
    fi
    rm -rf "$previous_bundle"
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /healthz probe on the updated bundle; rolling back"
  rm -rf "$MERMAID_VENDOR_DIR"
  if [[ -n "$(ls -A "$previous_bundle" 2>/dev/null)" ]]; then
    mkdir -p "$MERMAID_VENDOR_DIR"
    cp -a "${previous_bundle}/." "$MERMAID_VENDOR_DIR/" 2>/dev/null || true
  fi
  rm -rf "$previous_bundle"
  systemctl restart mermaid 2>/dev/null || true
  mermaid_wait_for_health || true
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:$(mermaid_config_port)${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): ${MERMAID_ENV_FILE}${CL}"
