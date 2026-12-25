#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/octelium/octelium | Docs: https://octelium.com/docs/octelium/latest/overview/intro

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# The Octelium .deb packages ship only the CLI binaries (no systemd unit, no
# config): octelium (user client), octeliumctl (cluster manager) and octops
# (cluster installer/upgrader). A running Cluster is bootstrapped afterwards
# with the upstream install-cluster.sh (K3s single-node) — see the post-install
# notes printed by ct/octelium.sh. Upstream publishes no signatures for these
# .deb assets, so the download relies on HTTPS only.
msg_info "Installing Octelium CLIs"
fetch_and_deploy_gh_release "octelium" "octelium/octelium" "binary" "latest" "" "octelium_*_$(arch_resolve).deb"
fetch_and_deploy_gh_release "octeliumctl" "octelium/octelium" "binary" "latest" "" "octeliumctl_*_$(arch_resolve).deb"
fetch_and_deploy_gh_release "octops" "octelium/octelium" "binary" "latest" "" "octops_*_$(arch_resolve).deb"
msg_ok "Installed Octelium CLIs"

msg_info "Verifying Octelium CLIs"
octelium version >/dev/null
octeliumctl version >/dev/null
octops version >/dev/null
msg_ok "Verified Octelium CLIs"

motd_ssh
customize
cleanup_lxc
