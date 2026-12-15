#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://opensearch.org/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

OPENSEARCH_VERSION="3.10.1"
OPENSEARCH_SHA512_AMD64="42fe014d5a19ca46220ebffaed3f477d92c5a55b7970cf4a17be95a32127b97b041336d886d84582890b5880550ddf9761453cc7fed208e67ed8354e87e0e636"
OPENSEARCH_SHA512_ARM64="fa9601f3257cd8dcc097ce42c3b1eaf8b45d47911ba25d27feb5fb7011c0ff63ba7a442b8b57b01fe9bbede83d05be9fd9a1e75ba5804d84863776280a9d733d"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64)
  OPENSEARCH_ARCH="x64"
  OPENSEARCH_SHA512="$OPENSEARCH_SHA512_AMD64"
  ;;
arm64)
  OPENSEARCH_ARCH="arm64"
  OPENSEARCH_SHA512="$OPENSEARCH_SHA512_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing OpenSearch ${OPENSEARCH_VERSION}"
# The official Debian package is the supported systemd-managed install:
# its postinst creates the opensearch system user/group, /etc/opensearch,
# /var/lib/opensearch, /var/log/opensearch, the keystore and the
# vm.max_map_count sysctl, and it ships /lib/systemd/system/opensearch.service.
# It deliberately does NOT auto-start on install, so the installer writes
# the single-node configuration below and enables the service itself.
OPENSEARCH_DEB="opensearch-${OPENSEARCH_VERSION}-linux-${OPENSEARCH_ARCH}.deb"
OPENSEARCH_URL="https://artifacts.opensearch.org/releases/bundle/opensearch/${OPENSEARCH_VERSION}/${OPENSEARCH_DEB}"
OPENSEARCH_TMP="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up OPENSEARCH_TMP explicitly instead.
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OPENSEARCH_TMP}/${OPENSEARCH_DEB}" "$OPENSEARCH_URL"; then
  msg_error "Download of ${OPENSEARCH_DEB} failed; refusing to install"
  rm -rf "$OPENSEARCH_TMP"
  exit 1
fi
if ! echo "${OPENSEARCH_SHA512}  ${OPENSEARCH_TMP}/${OPENSEARCH_DEB}" | sha512sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${OPENSEARCH_DEB}; refusing to install"
  rm -rf "$OPENSEARCH_TMP"
  exit 1
fi
msg_ok "Verified OpenSearch package checksum"
# The .deb postinst would otherwise run the security demo-configuration
# script, which fails the whole dpkg install without
# OPENSEARCH_INITIAL_ADMIN_PASSWORD and installs demo certificates that
# must never be production defaults. This installer therefore disables
# both the demo configuration and the security plugin (loopback bind
# below keeps the API container-local); see the security notes in
# frontend/public/json/opensearch.json for how to enable the plugin.
$STD env DISABLE_INSTALL_DEMO_CONFIG=true DISABLE_SECURITY_PLUGIN=true dpkg -i --force-confold "${OPENSEARCH_TMP}/${OPENSEARCH_DEB}"
$STD apt-get install -f -y
rm -rf "$OPENSEARCH_TMP"
msg_ok "Installed OpenSearch ${OPENSEARCH_VERSION}"

msg_info "Configuring OpenSearch (single-node)"
# Lucene memory-maps its segments; the node refuses to bootstrap when
# vm.max_map_count is below 262144. The .deb drops
# /usr/lib/sysctl.d/opensearch.conf claiming that value, and its postinst
# restarts systemd-sysctl, but containers often ignore host sysctls, so
# also write it here and apply it best-effort. A privileged container or
# host-level setting may still be required in LXC.
if [[ -w /proc/sys/vm/max_map_count ]]; then
  echo "vm.max_map_count=262144" >/etc/sysctl.d/99-opensearch.conf
  $STD sysctl -w vm.max_map_count=262144 || true
fi
# Single-node config appended exactly once: OpenSearch fails with a
# "Duplicate Object property" error if a setting appears twice in
# opensearch.yml, and a reinstall/update must never clobber operator edits
# or duplicate these lines. network.host stays unset (loopback bind), so
# the REST API on 9200 is reachable only from inside the container by
# default; set network.host to the container IP to expose it on the LAN.
if ! grep -qE '^[[:space:]]*discovery\.type[[:space:]]*:' /etc/opensearch/opensearch.yml; then
  cat >>/etc/opensearch/opensearch.yml <<'EOF'

# Single-node cluster (Heretek LXC installer)
cluster.name: opensearch
discovery.type: single-node
EOF
  msg_ok "Wrote single-node settings to /etc/opensearch/opensearch.yml"
fi
# Heap sizing: half of container RAM, capped at 2g for this default
# 4096 MB container. The packaged jvm.options ships active -Xms1g/-Xmx1g
# lines, so rewrite those lines in place (never append duplicates) and
# only append when no such line exists at all.
sed -i -E "s|^-Xms[^[:space:]]+.*|-Xms2g|; s|^-Xmx[^[:space:]]+.*|-Xmx2g|" /etc/opensearch/jvm.options
grep -qE '^-Xms2g' /etc/opensearch/jvm.options || echo "-Xms2g" >>/etc/opensearch/jvm.options
grep -qE '^-Xmx2g' /etc/opensearch/jvm.options || echo "-Xmx2g" >>/etc/opensearch/jvm.options
msg_ok "Configured OpenSearch (single-node)"

msg_info "Enabling OpenSearch Service"
# The .deb ships a bundled JDK under /usr/share/opensearch/jdk and
# leaves OPENSEARCH_JAVA_HOME commented out in /etc/default/opensearch;
# the launcher uses the bundled JDK when the variable is unset, and
# opensearch.service (Type=notify) reads the env file via
# EnvironmentFile when an operator sets it explicitly. No separate
# systemd unit is needed here.
$STD systemctl daemon-reload
$STD systemctl enable -q --now opensearch
msg_ok "Started OpenSearch"

msg_info "Waiting for OpenSearch to become healthy"
# The security plugin is disabled by this installer, so the REST API
# answers plain HTTP on loopback. Health must target the configured
# port (9200 default), parsed from opensearch.yml so an operator port
# change is honoured.
OPENSEARCH_PORT="9200"
if [[ -f /etc/opensearch/opensearch.yml ]]; then
  OPENSEARCH_PARSED_PORT="$(sed -n 's/^[[:space:]]*http\.port[[:space:]]*:[[:space:]]*["\x27]\?\([0-9][0-9]*\)["\x27]\?[[:space:]]*\(#.*\)\?$/\1/p' /etc/opensearch/opensearch.yml | tail -n 1)"
  if [[ "$OPENSEARCH_PARSED_PORT" =~ ^[0-9]+$ ]] && ((10#${OPENSEARCH_PARSED_PORT} >= 1 && 10#${OPENSEARCH_PARSED_PORT} <= 65535)); then
    OPENSEARCH_PORT="$OPENSEARCH_PARSED_PORT"
  fi
fi
OPENSEARCH_HEALTHY=""
OPENSEARCH_HEALTH_DEADLINE=$((SECONDS + 180))
while ((SECONDS < OPENSEARCH_HEALTH_DEADLINE)); do
  OPENSEARCH_TIME_LEFT=$((OPENSEARCH_HEALTH_DEADLINE - SECONDS))
  if ((OPENSEARCH_TIME_LEFT <= 0)); then
    break
  fi
  OPENSEARCH_CURL_MAX_TIME="${OPENSEARCH_TIME_LEFT}"
  if ((OPENSEARCH_CURL_MAX_TIME > 5)); then
    OPENSEARCH_CURL_MAX_TIME=5
  fi
  if curl -fsS --connect-timeout 2 --max-time "${OPENSEARCH_CURL_MAX_TIME}" "http://127.0.0.1:${OPENSEARCH_PORT}/" >/dev/null 2>&1; then
    OPENSEARCH_HEALTHY="yes"
    break
  fi
  OPENSEARCH_TIME_LEFT=$((OPENSEARCH_HEALTH_DEADLINE - SECONDS))
  if ((OPENSEARCH_TIME_LEFT > 1)); then
    OPENSEARCH_TIME_LEFT=1
  fi
  if ((OPENSEARCH_TIME_LEFT > 0)); then
    sleep "${OPENSEARCH_TIME_LEFT}"
  fi
done
if [[ -n "$OPENSEARCH_HEALTHY" ]]; then
  msg_ok "OpenSearch is healthy (REST API plain HTTP on 127.0.0.1:${OPENSEARCH_PORT}, security plugin disabled, loopback bind)"
else
  msg_error "OpenSearch did not become healthy within 180 seconds. Check: journalctl -u opensearch"
  exit 1
fi

motd_ssh
customize
cleanup_lxc
