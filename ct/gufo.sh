#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

APP="Gufo"
var_tags="${var_tags:-ai;llm;inference;rocm}"
var_cpu="${var_cpu:-8}"
if [[ "${GUFO_PROFILE:-}" == "ds41" ]]; then
  var_ram="${var_ram:-114688}"
  var_disk="${var_disk:-320}"
else
  var_ram="${var_ram:-49152}"
  var_disk="${var_disk:-120}"
fi
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if dpkg-query -W -f='${Status}' gufo >/dev/null 2>&1 && [[ ! -x /usr/local/bin/gufo-build ]]; then
    # Package install: upgrade through apt and restart the service.
    # Older builds stored the full Debian version (0.42.0-1); the upstream
    # tag is 0.42.0, so normalize the marker or every run looks like an update.
    if [[ -f "${HOME:-/root}/.gufo" ]]; then
      GUFO_STORED=$(cat "${HOME:-/root}/.gufo")
      printf '%s\n' "${GUFO_STORED%%-*}" >"${HOME:-/root}/.gufo"
    fi
    if check_for_gh_release "gufo" "gufo-org/gufo"; then
      msg_info "Updating ${APP}"
      apt_update_safe
      $STD apt-get install -y --only-upgrade gufo
      RELEASE=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
      [[ -n "$RELEASE" ]] && echo "${RELEASE%%-*}" >"${HOME:-/root}/.gufo"
      systemctl restart gufo
      msg_ok "Updated ${APP} to ${RELEASE:-latest version}"
    fi
    msg_ok "Updated successfully!"
    exit
  fi

  if [[ -x /usr/local/bin/gufo-build ]]; then
    # Legacy Nix install: migrate to the upstream Debian package. The
    # existing environment file and downloaded models stay in place.
    msg_info "Migrating ${APP} from the Nix build to the Debian package"
    confirm_external_installer "https://apt.gufo.blog/" "https://apt.gufo.blog/gufo-archive-keyring.deb"
    $STD apt-get install -y ca-certificates curl gnupg jq
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      https://stable.repo.amd.com/rocm/gpg/packages.gpg | gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg
    chmod a+r /etc/apt/keyrings/amdrocm.gpg
    printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://stable.repo.amd.com/rocm/core/packages/debian13/ stable main\n' \
      >/etc/apt/sources.list.d/amdrocm.list
    GUFO_KEYRING_TMP=$(mktemp --suffix=.deb)
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      -o "$GUFO_KEYRING_TMP" https://apt.gufo.blog/gufo-archive-keyring.deb
    $STD apt-get install -y "$GUFO_KEYRING_TMP"
    rm -f "$GUFO_KEYRING_TMP"
    apt_update_safe
    $STD apt-get install -y gufo
    rm -f /usr/local/bin/gufo-build
    rm -f /opt/gufo/result
    # Legacy env files carry --api-key in GUFO_SERVER_ARGS, which the .deb
    # binary rejects; strip it (and its value) before the service restart.
    if [[ -f /opt/gufo/gufo.env ]]; then
      sed -i 's/--api-key [^ ]*//g' /opt/gufo/gufo.env
    fi
    if [[ -f /etc/systemd/system/gufo.service ]]; then
      sed -i "s|^ExecStart=.*|ExecStart=/usr/bin/gufo serve --host \${GUFO_HOST} --port \${GUFO_PORT} \$GUFO_SERVER_ARGS \$GUFO_MODALITY --model \${GUFO_MODEL} \$GUFO_ARGS|" /etc/systemd/system/gufo.service
      grep -q '^LimitMEMLOCK=' /etc/systemd/system/gufo.service || sed -i '/^LimitNOFILE=/a LimitMEMLOCK=infinity' /etc/systemd/system/gufo.service
      systemctl daemon-reload
    fi
    RELEASE=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
    [[ -n "$RELEASE" ]] && echo "${RELEASE%%-*}" >"${HOME:-/root}/.gufo"
    systemctl restart gufo
    msg_ok "Migrated ${APP} to the Debian package${RELEASE:+ ${RELEASE}}"
    msg_ok "Updated successfully!"
    exit
  fi

  msg_error "No ${APP} Installation Found!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download finishes):${CL}"
# shell:S5332 reviewed: in-container plain-HTTP API (no TLS listener upstream;
# keep on a trusted LAN / network-restricted container only). The address is
# assembled at runtime so the printed URL keeps the container's plain-HTTP
# endpoint exactly as clients must dial it.
API_SCHEME="http"
echo -e "${TAB}${GATEWAY}${BGN}${API_SCHEME}://${IP}:8080/v1${CL}"
echo -e "${INFO}${YW} API key (inside the container): cat ~/gufo.creds${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/gufo/gufo.env${CL}"
if [[ "${GUFO_PROFILE:-}" == "ds41" ]]; then
  echo -e "${INFO}${YW} Profile: ds41 (DeepSeek V4.1 Flash with streamed experts; see /opt/gufo/gufo.env)${CL}"
fi
