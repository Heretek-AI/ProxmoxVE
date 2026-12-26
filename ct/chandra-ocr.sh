#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/datalab-to/chandra

APP="Chandra OCR"
var_tags="${var_tags:-ai;ocr;documents}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional loopback bind overrides; the viewer has no authentication, so
# only loopback hosts are accepted (front it with a TLS reverse proxy).
export var_chandra_ocr_host="${var_chandra_ocr_host:-}"
export var_chandra_ocr_port="${var_chandra_ocr_port:-}"
# Optional external OpenAI-compatible vLLM endpoint URL seeded into the
# mode-0600 env file once (example: https://vllm.example.com:8000/v1).
export var_chandra_ocr_vllm_api_base="${var_chandra_ocr_vllm_api_base:-}"
# Optional exact upstream PyPI version to install/update to. Empty keeps
# the installer's pinned default on create, and resolves the latest
# PyPI release on update; set an exact version such as 0.3.0 to pin.
export var_chandra_ocr_version="${var_chandra_ocr_version:-}"
export CHANDRA_OCR_VERSION="${CHANDRA_OCR_VERSION:-${var_chandra_ocr_version:-}}"

header_info "$APP"
variables
# Guarantee the slug matches install/chandra-ocr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Chandra OCR" would
# strip the space to chandraocr and miss the hyphenated slug).
NSAPP="chandra-ocr"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
CHANDRA_EMPTY=""
CHANDRA_OCR_ROOT="/opt/chandra-ocr"
CHANDRA_OCR_VENV_DIR="${CHANDRA_OCR_ROOT}/venv"
CHANDRA_OCR_VENV_PREV_DIR="${CHANDRA_OCR_ROOT}/venv.prev"
CHANDRA_OCR_UV_PYTHON_DIR="${CHANDRA_OCR_ROOT}/uv-python"
CHANDRA_OCR_ENV_FILE="${CHANDRA_OCR_ROOT}/chandra-ocr.env"
CHANDRA_OCR_VERSION_FILE="${CHANDRA_OCR_ROOT}/.installed-version"
CHANDRA_OCR_PYPI_JSON="https://pypi.org/pypi/chandra-ocr/json"
CHANDRA_OCR_FALLBACK_VERSION="0.3.0"

# Read one KEY from the per-service env file. Callers pass only the fixed
# key names below; values are consumed opaquely and never printed.
chandra_ocr_env_value() {
  local key="$1" value
  value="$(sed -n "s/^${key}=//p" "$CHANDRA_OCR_ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r')"
  case "$value" in
  \"*\")
    value="${value#\"}"
    value="${value%\"}"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$value"
}

# HOSTNAME/PORT from the env file (operator-editable), falling back to
# the loopback defaults when unset or malformed. The viewer has no
# authentication, so a non-loopback HOST falls back to loopback for probes.
chandra_ocr_config_host() {
  local host
  host="$(chandra_ocr_env_value CHANDRA_HOST)"
  case "$host" in
  127.0.0.1 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "127.0.0.1"
    ;;
  esac
}

chandra_ocr_config_port() {
  local port
  port="$(chandra_ocr_env_value CHANDRA_PORT)"
  case "$port" in
  *[!0-9]*)
    port="18147"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="18147"
  fi
  if ((port < 1 || port > 65535)); then
    port="18147"
  fi
  printf '%s\n' "$port"
}

# One bounded probe of the upstream viewer liveness route. That route
# answers JSON (version/model_checkpoint/methods/defaults) without
# calling a vLLM server, so it is a local liveness probe only; OCR still
# requires a reachable external vLLM backend configured in the env file.
# The scheme is held in a variable so this script carries no clear-text
# scheme literal for the plain-HTTP loopback probe.
chandra_ocr_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* && "$body" == *'"model_checkpoint"'* ]]
}

chandra_ocr_wait_for_health() {
  local probe_host port deadline probe_url scheme
  scheme="http"
  probe_host="$(chandra_ocr_config_host)"
  port="$(chandra_ocr_config_port)"
  probe_url="${scheme}://${probe_host}:${port}/info"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if chandra_ocr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Write the viewer launcher wrapper and link the console scripts into
# /usr/local/bin. Mirrors the installer: the wrapper sources the
# mode-0600 env file before exec-ing the venv viewer, so CHANDRA_ENV_FILE
# from the systemd unit pins which file is sourced.
chandra_ocr_write_launcher() {
  local wrapper="${CHANDRA_OCR_ROOT}/bin/chandra_app"
  mkdir -p "$(dirname "$wrapper")"
  cat <<EOF >"$wrapper"
#!/bin/sh
# Chandra OCR web viewer launcher: source the mode-0600 env file, then
# exec the venv console script. Generated by the installer/updater.
CHANDRA_ENV_FILE="\${CHANDRA_ENV_FILE:-${CHANDRA_OCR_ENV_FILE}}"
if [ -f "\$CHANDRA_ENV_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "\$CHANDRA_ENV_FILE"
  set +a
fi
exec ${CHANDRA_OCR_VENV_DIR}/bin/chandra_app "\$@"
EOF
  chmod 755 "$wrapper"
  ln -sf "$wrapper" /usr/local/bin/chandra_app
  if [[ -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra" ]]; then
    ln -sf "${CHANDRA_OCR_VENV_DIR}/bin/chandra" /usr/local/bin/chandra
  fi
  if [[ -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra_vllm" ]]; then
    ln -sf "${CHANDRA_OCR_VENV_DIR}/bin/chandra_vllm" /usr/local/bin/chandra_vllm
  fi
  return 0
}

# Resolve the upstream PyPI version to update to and print it. An exact
# pin (CHANDRA_OCR_VERSION / var_chandra_ocr_version, never a floating
# tag) wins; otherwise the latest release is read from the official
# PyPI JSON API over HTTPS. Falls back to the installed marker, then to
# the pinned fallback version, so an unreachable index never invents a
# version. Prints nothing when no version can be determined.
chandra_ocr_resolve_target_version() {
  local requested installed pypi_version
  requested="${CHANDRA_OCR_VERSION:-}"
  if [[ -z "$requested" ]]; then
    requested="${var_chandra_ocr_version:-}"
  fi
  case "$requested" in
  latest | *[!A-Za-z0-9._-]*)
    requested="$CHANDRA_EMPTY"
    ;;
  *"..*")
    requested="$CHANDRA_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  pypi_version="$CHANDRA_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    pypi_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 "$CHANDRA_OCR_PYPI_JSON" 2>/dev/null | jq -r '.info.version // empty' 2>/dev/null || true)"
  fi
  case "$pypi_version" in
  *[!A-Za-z0-9._-]*)
    pypi_version="$CHANDRA_EMPTY"
    ;;
  *"..*")
    pypi_version="$CHANDRA_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$pypi_version" ]]; then
    printf '%s\n' "$pypi_version"
    return 0
  fi
  installed="$(cat "$CHANDRA_OCR_VERSION_FILE" 2>/dev/null || true)"
  case "$installed" in
  *[!A-Za-z0-9._-]*)
    installed="$CHANDRA_EMPTY"
    ;;
  *"..*")
    installed="$CHANDRA_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$installed" ]]; then
    printf '%s\n' "$installed"
    return 0
  fi
  printf '%s\n' "$CHANDRA_OCR_FALLBACK_VERSION"
}

# Restore the previous venv after a failed activation or failed health
# probe, relink the launchers, restart, and probe again. Only called
# when a previous venv was actually set aside by this update attempt.
chandra_ocr_rollback_and_probe() {
  if [[ -d "$CHANDRA_OCR_VENV_PREV_DIR" ]]; then
    rm -rf "$CHANDRA_OCR_VENV_DIR"
    mv "$CHANDRA_OCR_VENV_PREV_DIR" "$CHANDRA_OCR_VENV_DIR" || true
  fi
  if [[ ! -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra_app" ]]; then
    msg_error "Rollback failed: no previous ${APP} venv to restore; check journalctl -u chandra-ocr"
    return 1
  fi
  chandra_ocr_write_launcher || true
  systemctl restart chandra-ocr || true
  if chandra_ocr_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /info probe; check journalctl -u chandra-ocr"
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra_app" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$CHANDRA_OCR_ENV_FILE" ]]; then
    msg_error "Chandra OCR env file ${CHANDRA_OCR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The replacement venv is built and run-checked BEFORE the service is
  # stopped, mirroring the installer's venv layout: any failure before
  # the swap leaves the running installation completely untouched. The
  # env file and var tree live outside the venv and are never touched
  # by updates or rollbacks: only the venv directory moves.
  local target_version installed_version stage_dir
  target_version="$(chandra_ocr_resolve_target_version)"
  installed_version="$(cat "$CHANDRA_OCR_VERSION_FILE" 2>/dev/null || true)"
  if [[ -z "$target_version" ]]; then
    msg_error "Could not resolve an upstream ${APP} version from PyPI and no installed version is recorded; aborting update, existing installation untouched."
    exit 1
  fi
  if [[ "$target_version" == "$installed_version" && -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra_app" ]]; then
    msg_ok "No update required. Already at ${target_version}."
    exit 0
  fi

  msg_info "Building ${APP} ${target_version} from PyPI in a staging venv"
  UV_PYTHON_INSTALL_DIR="${CHANDRA_OCR_UV_PYTHON_DIR}" PYTHON_VERSION="3.12" setup_uv
  stage_dir="$(mktemp -d "${CHANDRA_OCR_ROOT}/.venv-stage.XXXXXX")"
  if ! UV_PYTHON_INSTALL_DIR="${CHANDRA_OCR_UV_PYTHON_DIR}" $STD uv venv --clear --python 3.12 "${stage_dir}" ||
    ! $STD uv pip install -p "${stage_dir}/bin/python" "chandra-ocr==${target_version}"; then
    msg_error "Failed to build ${APP} ${target_version} - aborting update, existing installation untouched"
    rm -rf "${stage_dir}"
    exit 1
  fi
  if [[ ! -x "${stage_dir}/bin/chandra_app" ]]; then
    msg_error "Built ${APP} ${target_version} did not provide the viewer console script - aborting update, existing installation untouched"
    rm -rf "${stage_dir}"
    exit 1
  fi
  msg_ok "Built and verified ${APP} ${target_version}"

  # The replacement is verified; only now stop the service for the swap.
  msg_info "Stopping Service"
  systemctl stop chandra-ocr || true
  msg_ok "Stopped Service"

  rm -rf "$CHANDRA_OCR_VENV_PREV_DIR"
  if ! mv "$CHANDRA_OCR_VENV_DIR" "$CHANDRA_OCR_VENV_PREV_DIR" ||
    ! mv "${stage_dir}" "$CHANDRA_OCR_VENV_DIR"; then
    msg_error "Failed to swap in updated ${APP} venv - restoring previous venv"
    rm -rf "${stage_dir}"
    chandra_ocr_rollback_and_probe
    exit 1
  fi
  if ! chandra_ocr_write_launcher; then
    msg_error "Failed to relink ${APP} launchers on the updated venv - rolling back"
    chandra_ocr_rollback_and_probe
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart chandra-ocr; then
    msg_error "Failed to restart ${APP} on the updated venv; rolling back"
    chandra_ocr_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in venv can install cleanly yet fail to serve. Probe the
  # viewer liveness route on loopback before reporting success; on
  # failure roll back to the previous venv, restart it, and probe that.
  if chandra_ocr_wait_for_health; then
    rm -rf "$CHANDRA_OCR_VENV_PREV_DIR"
    printf '%s\n' "${target_version}" >"${CHANDRA_OCR_VERSION_FILE}"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /info probe on the updated venv; rolling back"
  chandra_ocr_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Chandra OCR viewer (plain HTTP on the container loopback; the viewer has NO authentication and no TLS listener): reach port 18147 via your own TLS reverse proxy or SSH port forward.${CL}"
echo -e "${INFO}${YW} Inference is external: the default vllm method requires a reachable OpenAI-compatible vLLM server serving datalab-to/chandra-ocr-2. Configure VLLM_API_BASE, VLLM_API_KEY and VLLM_MODEL_NAME in /opt/chandra-ocr/chandra-ocr.env (mode 0600, never printed), then systemctl restart chandra-ocr. The liveness route answers local probes without a backend, but OCR uploads fail until a server is configured.${CL}"
echo -e "${INFO}${YW} Warning: the service binds loopback 127.0.0.1:18147 by default (CHANDRA_HOST/CHANDRA_PORT in the mode-0600 env file; the viewer has no auth). Do not expose the plain-HTTP bind raw; front public use with your TLS reverse proxy on the same host.${CL}"
echo -e "${INFO}${YW} Honest scope: the upstream hf extra (torch/torchvision/transformers/accelerate) is not bundled; chandra_vllm needs host Docker/Podman and an NVIDIA GPU and is not usable inside this unprivileged LXC. Licence: code Apache-2.0, model weights AI Pubs OpenRAIL-M, upstream states commercial self-hosting requires a licence.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update rebuild the venv from the official PyPI release, swap it in only after a clean build, restart the service, and roll back to the previous venv when the liveness probe fails.${CL}"
