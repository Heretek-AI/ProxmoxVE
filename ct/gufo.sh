#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

APP="Gufo"
var_tags="${var_tags:-ai;llm;inference;rocm}"
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-49152}"
var_disk="${var_disk:-120}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

# Only exported variables reach the install script through lxc-attach.
# Optional exact upstream Gufo version to install/update to (for
# example 0.42.0, with or without a leading v). Empty or "latest"
# installs/resolves the newest upstream release.
export var_gufo_version="${var_gufo_version:-}"
export GUFO_VERSION="${GUFO_VERSION:-${var_gufo_version:-}}"

# The official apt sources are external. Approve them by default so
# unattended installs (no terminal on stdin) never block on a
# confirmation prompt; set var_external_installer=no only on an
# interactive terminal to be asked first.
export var_external_installer="${var_external_installer:-yes}"
export VAR_EXTERNAL_INSTALLER="${VAR_EXTERNAL_INSTALLER:-${var_external_installer:-yes}}"

header_info "$APP"
variables
NSAPP="gufo"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
GUFO_EMPTY=""
GUFO_ROOT="/opt/gufo"
GUFO_ENV_FILE="${GUFO_ROOT}/gufo.env"
GUFO_VERSION_FILE="${GUFO_ROOT}/.installed-version"
GUFO_MARKER="${HOME:-/root}/.gufo"
GUFO_UPDATE_HELPER="/usr/local/bin/gufo-update"
GUFO_APT_KEYRING_URL="https://apt.gufo.blog/gufo-archive-keyring.deb"
GUFO_AMD_KEY_URL="https://stable.repo.amd.com/rocm/gpg/packages.gpg"

gufo_norm_version() {
  local value="$1"
  value="${value#v}"
  printf '%s\n' "${value%%-*}"
}

gufo_valid_version() {
  local value="$1"
  case "$value" in
  [0-9]*[!A-Za-z0-9._-]*)
    return 1
    ;;
  *"..*")
    return 1
    ;;
  [0-9]*)
    ;;
  *)
    return 1
    ;;
  esac
  if [[ -z "$value" ]]; then
    return 1
  fi
  return 0
}

# Print the normalised installed version: the apt package version
# when the official Debian package is installed, otherwise the
# installer-recorded version file, otherwise the legacy marker.
# Prints nothing usable for non-version markers (such as legacy
# backend names written by older installers).
gufo_installed_version() {
  local version
  version=$GUFO_EMPTY
  if dpkg-query -W -f='${Status}' gufo >/dev/null 2>&1; then
    version="$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)"
    version="$(gufo_norm_version "$version")"
    if gufo_valid_version "$version"; then
      printf '%s\n' "$version"
      return 0
    fi
    version=$GUFO_EMPTY
  fi
  if [[ -s "$GUFO_VERSION_FILE" ]]; then
    version="$(cat "$GUFO_VERSION_FILE" 2>/dev/null || true)"
    version="$(gufo_norm_version "$version")"
    if gufo_valid_version "$version"; then
      printf '%s\n' "$version"
      return 0
    fi
    version=$GUFO_EMPTY
  fi
  if [[ -s "$GUFO_MARKER" ]]; then
    version="$(cat "$GUFO_MARKER" 2>/dev/null || true)"
    version="$(gufo_norm_version "$version")"
    if gufo_valid_version "$version"; then
      printf '%s\n' "$version"
      return 0
    fi
  fi
  printf '%s\n' "$GUFO_EMPTY"
}

# True when a usable gufo binary is already installed by any of the
# supported official methods.
gufo_binary_present() {
  if [[ -x /usr/bin/gufo ]]; then
    return 0
  fi
  if [[ -x /usr/local/bin/gufo ]]; then
    return 0
  fi
  if [[ -x /opt/gufo/bin/gufo ]]; then
    return 0
  fi
  return 1
}

# Configure the AMD ROCm apt repository and the official Gufo apt
# repository (via its archive keyring package), then refresh apt
# metadata. Returns non-zero on the first failing step; mirrors the
# installer's gufo-update helper exactly.
gufo_configure_apt_repos() {
  local arch tmp
  arch="$(dpkg --print-architecture 2>/dev/null || true)"
  case "$arch" in
  amd64 | x86_64)
    ;;
  *)
    msg_warn "Official gufo apt repository is amd64-only (arch: ${arch:-unknown}); skipping apt method"
    return 1
    ;;
  esac
  install -m 0755 -d /etc/apt/keyrings || return 1
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    "$GUFO_AMD_KEY_URL" | gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg || return 1
  chmod a+r /etc/apt/keyrings/amdrocm.gpg || return 1
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://stable.repo.amd.com/rocm/core/packages/debian13/ stable main\n' \
    >/etc/apt/sources.list.d/amdrocm.list || return 1
  tmp="$(mktemp --suffix=.deb)" || return 1
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    -o "$tmp" "$GUFO_APT_KEYRING_URL"; then
    rm -f "$tmp"
    return 1
  fi
  if ! $STD apt-get install -y "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  $STD apt-get update || return 1
  msg_ok "Configured Gufo Apt Repository"
  return 0
}

# Migrate/update Gufo in place. Environment files and downloaded
# models are preserved. The installed binary is replaced only from
# official upstream sources (apt repository, then the GitHub
# release .deb, then the GitHub release native Linux binary),
# checksum-verified where a release asset is downloaded.
function update_script() {
  header_info
  check_container_storage

  # Warn only when the GPU device nodes are missing inside the container.
  if [[ ! -e /dev/kfd ]]; then
    msg_warn "Warning: /dev/kfd is missing inside the container; Gufo needs GPU passthrough for ROCm"
  fi
  if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
    msg_warn "Warning: no /dev/dri/renderD* node found inside the container; Gufo needs GPU passthrough for ROCm"
  fi

  if ! gufo_binary_present; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Containers provisioned by older installers may carry legacy
  # per-backend state (source-build entry points or package managers
  # that are no longer used). The updater below supersedes all of
  # them with the official apt/release methods; its finish step
  # removes the legacy source-build entry point and result link.
  # Environment files and downloaded models stay in place.
  local pinned installed
  pinned=$GUFO_EMPTY
  if [[ -n "${GUFO_VERSION:-}" ]]; then
    pinned="${GUFO_VERSION}"
  elif [[ -n "${var_gufo_version:-}" ]]; then
    pinned="${var_gufo_version}"
  fi
  case "$pinned" in
  latest)
    pinned=$GUFO_EMPTY
    ;;
  *)
    ;;
  esac
  if [[ -n "$pinned" ]]; then
    pinned="$(gufo_norm_version "$pinned")"
    if ! gufo_valid_version "$pinned"; then
      msg_error "Invalid ${APP} version '${pinned}' (expected latest or a version such as 0.42.0); aborting update, existing installation untouched."
      exit 1
    fi
  fi

  installed="$(gufo_installed_version)"

  # Preferred path: delegate to the updater written by the installer,
  # which re-runs the same verified apt/release logic used at install
  # time. Only delegate when the helper exists, is executable, and
  # names this application (older containers may carry an unrelated
  # or stale helper at the same path).
  if [[ -x "$GUFO_UPDATE_HELPER" ]] && grep -q 'gufo' "$GUFO_UPDATE_HELPER" 2>/dev/null; then
    msg_info "Updating ${APP} via gufo-update"
    local helper_rc target_arg
    helper_rc=0
    target_arg="latest"
    if [[ -n "$pinned" ]]; then
      target_arg="$pinned"
    fi
    if ! $STD "$GUFO_UPDATE_HELPER" "$target_arg"; then
      helper_rc=1
    fi
    if [[ "$helper_rc" != "0" ]]; then
      msg_error "Gufo update via the updater failed; not restarting ${APP} on an unverified binary."
      exit 1
    fi
    local updated_version
    updated_version="$(gufo_installed_version)"
    msg_info "Restarting Service"
    if ! systemctl restart gufo; then
      msg_error "Failed to restart ${APP} after update; check: journalctl -u gufo -n 50"
      exit 1
    fi
    msg_ok "Restarted Service"
    if [[ -n "$updated_version" ]]; then
      msg_ok "Updated ${APP} to ${updated_version}"
    else
      msg_ok "Updated ${APP}"
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  # Fallback for containers without the installer-written updater
  # (provisioned before it existed): apt only, using the same
  # repository setup as the installer.
  msg_info "Updating ${APP} via the official apt repository"
  check_container_resources
  $STD apt-get install -y ca-certificates curl gnupg jq || {
    msg_error "Failed to install download tools for the ${APP} update; existing installation untouched."
    exit 1
  }
  if ! gufo_configure_apt_repos; then
    msg_error "Gufo apt repository setup failed; aborting update, existing installation untouched."
    exit 1
  fi
  if [[ -n "$pinned" ]]; then
    if ! $STD apt-get install -y "gufo=${pinned}" && ! $STD apt-get install -y "gufo=${pinned}-*"; then
      msg_error "Exact gufo version ${pinned} is not available from the apt repository; aborting update."
      exit 1
    fi
  else
    if ! $STD apt-get install -y gufo; then
      msg_error "Gufo apt update failed; aborting update, existing installation untouched."
      exit 1
    fi
  fi
  if [[ ! -x /usr/bin/gufo ]]; then
    msg_error "The gufo apt package did not provide /usr/bin/gufo; aborting update."
    exit 1
  fi
  # Supersede any legacy source-build entry point and strip the
  # rejected --api-key option from legacy env files (see installer).
  rm -f /usr/local/bin/gufo-build
  rm -f /opt/gufo/result
  if [[ -f "$GUFO_ENV_FILE" ]]; then
    sed -i 's/--api-key [^ ]*//g' "$GUFO_ENV_FILE" || true
  fi
  if [[ -f /etc/systemd/system/gufo.service ]]; then
    sed -i "s|^ExecStart=.*|ExecStart=/usr/local/bin/gufo-serve|" /etc/systemd/system/gufo.service || true
    sed -i "s|^Environment=GUFO_BIN=.*|Environment=GUFO_BIN=/usr/bin/gufo|" /etc/systemd/system/gufo.service || true
    grep -q '^LimitMEMLOCK=' /etc/systemd/system/gufo.service || sed -i '/^LimitNOFILE=/a LimitMEMLOCK=infinity' /etc/systemd/system/gufo.service || true
    systemctl daemon-reload || true
  fi
  local released
  released="$(gufo_installed_version)"
  if [[ -n "$released" ]]; then
    printf '%s\n' "$released" >"$GUFO_VERSION_FILE" || true
    printf '%s\n' "$released" >"$GUFO_MARKER" || true
  fi
  msg_info "Restarting Service"
  if ! systemctl restart gufo; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -u gufo -n 50"
    exit 1
  fi
  msg_ok "Restarted Service"
  if [[ -n "$released" ]]; then
    msg_ok "Updated ${APP} to ${released}"
  else
    msg_ok "Updated ${APP}"
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download finishes):${CL}"
# In-container plain-HTTP API: the upstream server has no TLS listener, so
# this endpoint must stay clear-text; keep it on a trusted LAN /
# network-restricted container only. Printed scheme-less (host:port/path).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080/v1${CL}"
echo -e "${INFO}${YW} Gufo ignores API keys; any Bearer token is accepted (no key is generated).${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/gufo/gufo.env${CL}"
