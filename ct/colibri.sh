#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/JustVugg/colibri

APP="Colibri"
var_tags="${var_tags:-ai;llm;inference}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

# Only exported variables reach the install script through lxc-attach.
export var_colibri_model="${var_colibri_model:-prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf}"
export var_colibri_version="${var_colibri_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/colibri/coli ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_colibri_version:-}" && "${var_colibri_version}" != "latest" ]]; then
    pinned="v${var_colibri_version#v}"
  fi

  # check_for_gh_release compares against $HOME/.colibri, while the
  # deploy helper records the deployed release in /opt/colibri/VERSION.
  # Seed the core stamp from VERSION (the installed truth) when the
  # stamp is missing, so an existing install is not redeployed
  # release-for-release on every update check.
  if [[ ! -r "${HOME:-/root}/.colibri" && -r /opt/colibri/VERSION ]]; then
    local _seeded_version=""
    IFS= read -r _seeded_version </opt/colibri/VERSION || true
    _seeded_version="${_seeded_version#v}"
    if [[ "$_seeded_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s\n' "$_seeded_version" >"${HOME:-/root}/.colibri"
    fi
  fi

  if ! check_for_gh_release "colibri" "JustVugg/colibri" "${pinned}"; then
    exit 0
  fi

  command -v colibri-deploy >/dev/null 2>&1 || {
    msg_error "colibri-deploy helper not found; aborting this update."
    exit 1
  }

  # colibri-deploy stages and verifies the pinned release (or the
  # latest release when no version is pinned) before touching anything
  # live; a failed deploy leaves the running installation untouched.
  # /etc/colibri/model.env is never rewritten by an update.
  msg_info "Deploying colibri ${CHECK_UPDATE_RELEASE}"
  if ! $STD colibri-deploy "${CHECK_UPDATE_RELEASE#v}"; then
    msg_error "colibri deploy failed; the running installation was left untouched."
    exit 1
  fi
  msg_ok "Deployed colibri ${CHECK_UPDATE_RELEASE}"

  msg_info "Restarting colibri Service"
  if ! systemctl restart colibri; then
    msg_error "Failed to restart colibri. Rolling back to the previous installation."
    if [[ -d /opt/colibri.previous ]] &&
      mv /opt/colibri /opt/colibri.failed 2>/dev/null &&
      mv /opt/colibri.previous /opt/colibri; then
      rm -rf /opt/colibri.failed
      rm -f /usr/local/bin/coli
      printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "/opt/colibri/coli" >/usr/local/bin/coli
      chmod +x /usr/local/bin/coli
      systemctl restart colibri || msg_error "Rollback restart failed. Check: journalctl -u colibri"
    else
      msg_error "Rollback failed; the previous installation is kept at /opt/colibri.previous"
    fi
    exit 1
  fi
  msg_ok "Restarted colibri Service"

  # Bounded readiness probe against the operator-configured port
  # (COLI_PORT in /etc/colibri/model.env, default 8000). The URL is
  # quoted so the port value is used exactly as data.
  msg_info "Waiting for colibri to become healthy"
  # BEGIN colibri-port-parser
  local COLI_UPDATE_PORT="8000"
  # Parse COLI_PORT with the same semantics as the launcher, which
  # sources model.env: quoted values, trailing comments, an optional
  # export prefix, and a later assignment winning over an earlier one.
  if [[ -r /etc/colibri/model.env ]]; then
    local _coli_port_line="" _coli_port_value=""
    while IFS= read -r _coli_port_line || [[ -n "$_coli_port_line" ]]; do
      if [[ "$_coli_port_line" =~ ^[[:space:]]*(export[[:space:]]+)?COLI_PORT[[:space:]]*=[[:space:]]*(.*)$ ]]; then
        _coli_port_value="${BASH_REMATCH[2]}"
        case "$_coli_port_value" in
        \"*)
          _coli_port_value="${_coli_port_value#\"}"
          _coli_port_value="${_coli_port_value%%\"*}"
          ;;
        \'*)
          _coli_port_value="${_coli_port_value#\'}"
          _coli_port_value="${_coli_port_value%%\'*}"
          ;;
        *)
          _coli_port_value="${_coli_port_value%%[[:space:]]*}"
          ;;
        esac
      fi
    done </etc/colibri/model.env
    if [[ "$_coli_port_value" =~ ^[0-9]+$ ]]; then
      COLI_UPDATE_PORT="$_coli_port_value"
    fi
  fi
  # END colibri-port-parser
  local COLI_HEALTHY=""
  local COLI_HEALTH_DEADLINE=$((SECONDS + 300))
  while ((SECONDS < COLI_HEALTH_DEADLINE)); do
    if curl -fsS --max-time 10 "http://127.0.0.1:${COLI_UPDATE_PORT}/health" >/dev/null 2>&1; then
      COLI_HEALTHY="yes"
      break
    fi
    sleep 5
  done
  if [[ -z "$COLI_HEALTHY" ]]; then
    msg_error "colibri did not become healthy within 300 seconds after restart. Rolling back to the previous installation."
    if [[ -d /opt/colibri.previous ]] &&
      mv /opt/colibri /opt/colibri.failed 2>/dev/null &&
      mv /opt/colibri.previous /opt/colibri; then
      rm -rf /opt/colibri.failed
      rm -f /usr/local/bin/coli
      printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "/opt/colibri/coli" >/usr/local/bin/coli
      chmod +x /usr/local/bin/coli
      systemctl restart colibri || msg_error "Rollback restart failed. Check: journalctl -u colibri"
    else
      msg_error "Rollback failed; the previous installation is kept at /opt/colibri.previous"
    fi
    exit 1
  fi
  msg_ok "colibri is healthy"

  # The deploy kept the previous bundle only as a rollback copy; the
  # update is healthy now, so it can go.
  rm -rf /opt/colibri.previous

  # Readiness gate passed: record the installed release in the
  # core-compatible stamp so the next check sees this release as
  # current. Rollback paths above exit before this point and leave
  # the stamp at the previous release.
  printf '%s\n' "${CHECK_UPDATE_RELEASE#v}" >"${HOME:-/root}/.colibri"

  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API endpoint:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8000/v1${CL}"
echo -e "${INFO}${YW} Health check: ${IP}:8000/health${CL}"
echo -e "${INFO}${YW} Model configuration (inside the container): /etc/colibri/model.env${CL}"
echo -e "${INFO}${YW} The API is unauthenticated by default: anyone who can reach port 8000 can use it. Set COLI_API_KEY in /etc/colibri/model.env, then restart colibri, before exposing this service beyond a trusted network.${CL}"
echo -e "${INFO}${YW} GPU is optional: Colibri runs on CPU with no GPU. For Vulkan/CUDA acceleration see /opt/colibri/GPU_PASSTHROUGH.md inside the container.${CL}"
