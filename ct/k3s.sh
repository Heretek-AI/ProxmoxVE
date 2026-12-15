#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://k3s.io

APP="K3s"
var_tags="${var_tags:-kubernetes;k3s;cluster;devops}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# K3s runs an embedded containerd, kubelet and flannel on the host kernel:
# it needs kernel modules (br_netfilter, overlay, vxlan), cgroup delegation
# and iptables/nft access that an unprivileged LXC cannot reliably provide.
# The upstream script request (#8951) itself reports K3s working only on a
# full VM / with privilege, so this installer is honestly privileged rather
# than pretending an unprivileged config is proven. A privileged container
# is host-root-equivalent if it is compromised - see the site notes.
var_unprivileged="${var_unprivileged:-0}"
var_arm64="${var_arm64:-yes}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# VAR_K3S_VERSION defaults empty on purpose: the install script supplies
# the pinned release default, and an empty value inside the container
# means "latest" to update_script - a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export VAR_K3S_VERSION="${VAR_K3S_VERSION:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# (already "k3s"/"k3s-install" for APP="K3s"); set the slug explicitly
# after variables() so a future APP rename cannot silently point updates
# at a nonexistent installer (cf. ct/harbor.sh).
NSAPP="k3s"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/k3s || ! -f /etc/rancher/k3s/config.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # k3s-update resolves the newest K3s release (or the pinned
  # VAR_K3S_VERSION when the operator sets one), downloads and
  # SHA-256-verifies the release binary BEFORE stopping K3s, smoke-tests
  # the staged binary, then swaps it in and restarts. Configuration, the
  # node token and cluster data (/var/lib/rancher/k3s) are never touched;
  # the previous binary is restored if the new one fails to become ready.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/k3s-update "${VAR_K3S_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed (previous binary restored if it had been swapped); check journalctl -u k3s."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
# Scheme-less on purpose: the Kubernetes API serves HTTPS on 6443, and a
# bare host:port keeps this banner free of any clear-text scheme literal.
echo -e "${INFO}${YW} Kubernetes API (HTTPS on 6443):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:6443${CL}"
echo -e "${INFO}${YW} This container is PRIVILEGED (K3s needs host kernel modules and cgroup delegation - see the site notes).${CL}"
echo -e "${INFO}${YW} Kubeconfig inside the container: /etc/rancher/k3s/k3s.yaml (mode 0640) - copy it to your workstation as ~/.kube/config.${CL}"
