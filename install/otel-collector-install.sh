#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://opentelemetry.io/docs/collector/ | Github: https://github.com/open-telemetry/opentelemetry-collector

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

# Pinned to the live-verified v0.167.0 release assets; the upstream
# binaries (core, contrib, k8s, otlp) are published by the
# opentelemetry-collector-releases repo, each in .deb/.rpm/.tar.gz form.
# The contrib .deb ships /usr/bin/otelcol-contrib, the
# otelcol-contrib.service unit and its sample
# /etc/otelcol-contrib/config.yaml (keeping existing conffiles on
# update), and creates the otelcol-contrib system user. update_script
# moves the container to the latest upstream release.
fetch_and_deploy_gh_release "otel-collector" "open-telemetry/opentelemetry-collector-releases" "binary" "v0.167.0" "/opt/otel-collector" "otelcol-contrib_*_linux_$(arch_resolve).deb"

msg_info "Enabling OpenTelemetry Collector Service"
systemctl enable -q --now otelcol-contrib
msg_ok "Started OpenTelemetry Collector"

motd_ssh
customize
cleanup_lxc
