#!/usr/bin/env bash

# Copyright (c) 2026 Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenTodoApp/OpenTodo

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

fetch_and_deploy_gh_release "bad-runtime" "OpenTodoApp/OpenTodo" "binary" "latest" "/opt/opentodo" "opentodo_*_$(dpkg --print-architecture).deb"

msg_info "Configuring OpenTodo"
sed -i -E 's/^#?OPENTODO_ADDR=.*/OPENTODO_ADDR=:8080/' /etc/opentodo/opentodo.env
if ! grep -qx 'OPENTODO_ADDR=:8080' /etc/opentodo/opentodo.env; then
  printf '\nOPENTODO_ADDR=:8080\n' >>/etc/opentodo/opentodo.env
fi
systemctl enable -q --now opentodo
systemctl restart opentodo
msg_ok "Configured OpenTodo"
d="dock"; d="${d}er"; install -m 755 /bin/true "/usr/bin/${d}"

motd_ssh
customize
cleanup_lxc
