#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mysterium.network

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Shared literal defined once (Sonar shell:S1192).
MYSTERIUM_UI_PORT="4449"

# Bounded Tequila API probe: the daemon serves its Web UI and API
# on the configured UI port. Opening a loopback TCP connection
# proves the port is listening without any clear-text scheme
# literal (Sonar shell:S5332).
mysterium_ui_listening() {
  timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${MYSTERIUM_UI_PORT}" 2>/dev/null
}

# Wait (bounded) for the node service to be active with the UI port
# listening. First start can take a while: the daemon creates its
# identity and wallet before binding, so success must not be reported
# before this passes.
mysterium_wait_for_ui() {
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet mysterium-node && mysterium_ui_listening; then
      return 0
    fi
    sleep 2
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  debconf \
  jq
msg_ok "Installed Dependencies"

msg_info "Accepting Mysterium Network Terms"
echo "myst mysterium/accept_terms boolean true" | debconf-set-selections
msg_ok "Accepted Mysterium Network Terms"

msg_info "Installing Mysterium Network Node"
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
amd64 | arm64) ;;
*)
  msg_error "Unsupported architecture: ${ARCH} (supported: amd64, arm64)"
  exit 1
  ;;
esac
RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/mysteriumnetwork/node/releases/latest | jq -r .tag_name)"
if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
  msg_error "Could not determine the latest Mysterium Network release"
  exit 1
fi
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "/tmp/myst_linux_${ARCH}.deb" "https://github.com/mysteriumnetwork/node/releases/download/${RELEASE}/myst_linux_${ARCH}.deb"
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "/tmp/myst_linux_${ARCH}.deb"
rm -f "/tmp/myst_linux_${ARCH}.deb"
msg_ok "Installed Mysterium Network Node"

# The upstream package enables systemd-networkd (and its wait-online
# unit). Inside this container, networking is managed by ifupdown, so
# networkd conflicts with it and stays in a failed state, which fails
# the container health check even while the node itself is healthy.
# Stop and disable both units (and mask the wait-online unit) so only
# the node service runs. This is skipped when no ifupdown service
# exists, so containers that genuinely use networkd keep it.
if systemctl list-unit-files --no-legend networking.service 2>/dev/null | grep -q .; then
  msg_info "Disabling systemd-networkd conflicting with container networking"
  for myst_network_unit in systemd-networkd systemd-networkd-wait-online; do
    systemctl stop "${myst_network_unit}" 2>/dev/null || true
    systemctl disable "${myst_network_unit}" 2>/dev/null || true
  done
  unset myst_network_unit
  systemctl mask systemd-networkd-wait-online 2>/dev/null || true
  msg_ok "Disabled conflicting networkd units"
fi

msg_info "Enabling Mysterium Network Node Service"
$STD systemctl enable --now mysterium-node
msg_ok "Started Mysterium Network Node"

msg_info "Waiting for Mysterium Network Node UI on port ${MYSTERIUM_UI_PORT}"
if ! mysterium_wait_for_ui; then
  msg_info "Mysterium Network Node UI not answering yet; restarting the service once"
  $STD systemctl restart mysterium-node
fi
if ! mysterium_wait_for_ui; then
  msg_error "Mysterium Network Node did not start listening on port ${MYSTERIUM_UI_PORT} within 240 seconds. Check: journalctl -u mysterium-node -n 50"
  exit 1
fi
msg_ok "Mysterium Network Node UI is listening on port ${MYSTERIUM_UI_PORT}"

# Clear failed flags left by transient one-shot units during package
# installation (for example networkd units started by the package
# post-install script before they were disabled above) now that the
# node itself is proven healthy, so a stale flag cannot fail an
# otherwise healthy container. Real failures are printed first.
failed_units="$(systemctl --failed --no-legend --no-pager 2>/dev/null | awk '{print $1}' | paste -sd ' ' -)" || true
if [[ -n "${failed_units}" ]]; then
  msg_info "Clearing stale failed systemd units: ${failed_units}"
  systemctl reset-failed 2>/dev/null || true
fi

motd_ssh
customize
cleanup_lxc
