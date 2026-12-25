#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/3proxy/3proxy

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

PROXY3_VERSION="1.0.5"
PROXY3_SHA256_AMD64="40c7a0b1c96787585a87212ab9d3bd6903aae3cfb01b9522aec43d8e9dad2da9"
PROXY3_SHA256_ARM64="94185a8ca01d5536e3e569b64b51145dd3f4535f400b38e7b1bd85aa942c0ea2"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64)
  PROXY3_ARCH="x86_64"
  PROXY3_SHA256="$PROXY3_SHA256_AMD64"
  ;;
arm64)
  PROXY3_ARCH="arm64"
  PROXY3_SHA256="$PROXY3_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing 3proxy ${PROXY3_VERSION}"
# The upstream .deb installs /bin/3proxy (plus /bin/3proxy_proxy,
# /bin/3proxy_socks, plugins under /usr/local/3proxy/libexec, an
# init.d script and a systemd unit) and, on first install, seeds
# the stock chroot configuration: /etc/3proxy/3proxy.cfg is a
# chroot wrapper that includes /usr/local/3proxy/conf/3proxy.cfg,
# which listens with "auth strong" + "deny * * 127.0.0.1" +
# "allow *" and an admin service on port 8080 guarded only by
# "allow admin" (no user). That stock config is NOT what this
# installer writes: below, a single flat config replaces the
# package wrapper at /etc/3proxy/3proxy.cfg on a fresh install
# (when no operator config existed before dpkg ran; a reinstall
# never clobbers operator edits) and the package's
# systemd unit is replaced with a hardened one that runs the
# same /bin/3proxy binary against that flat config. The chroot
# wrapper and /usr/local/3proxy/conf/3proxy.cfg stay on disk
# untouched for anyone who wants the upstream layout back.
PROXY3_DEB="3proxy-${PROXY3_VERSION}.${PROXY3_ARCH}.deb"
PROXY3_URL="https://github.com/3proxy/3proxy/releases/download/${PROXY3_VERSION}/${PROXY3_DEB}"
PROXY3_TMP="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up PROXY3_TMP explicitly instead.
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${PROXY3_TMP}/${PROXY3_DEB}" "$PROXY3_URL"; then
  msg_error "Download of ${PROXY3_DEB} failed; refusing to install"
  rm -rf "$PROXY3_TMP"
  exit 1
fi
if ! echo "${PROXY3_SHA256}  ${PROXY3_TMP}/${PROXY3_DEB}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${PROXY3_DEB}; refusing to install"
  rm -rf "$PROXY3_TMP"
  exit 1
fi
msg_ok "Verified 3proxy package checksum"
# --force-confold keeps any operator-edited /etc/3proxy/3proxy.cfg
# on reinstall/update; the flat config below is only written when
# no operator config existed before dpkg ran.
# Record that state BEFORE dpkg: the package's first install seeds
# /etc/3proxy/3proxy.cfg itself (the chroot wrapper described
# above), so a check after dpkg cannot distinguish a fresh install
# from a carried-over operator configuration.
PROXY3_CONFIG_PREEXISTED="0"
if [[ -f /etc/3proxy/3proxy.cfg ]]; then
  PROXY3_CONFIG_PREEXISTED="1"
fi
$STD dpkg -i --force-confold "${PROXY3_TMP}/${PROXY3_DEB}"
$STD apt-get install -f -y
rm -rf "$PROXY3_TMP"
msg_ok "Installed 3proxy ${PROXY3_VERSION}"

# Write the flat default configuration only when no operator
# config existed before dpkg ran (PROXY3_CONFIG_PREEXISTED above),
# so a reinstall never clobbers operator edits. The package's
# first install seeds the chroot wrapper at this path, which
# makes a post-dpkg existence check look "already configured";
# on a fresh install this block therefore replaces that wrapper
# with the flat config below, while a pre-existing operator file
# is preserved untouched.
# The file belongs to the proxy user/group the package created
# (preinst) and is mode 0600: it may later hold "users ...:CR:..."
# password hashes and must not be world-readable.
if [[ "${PROXY3_CONFIG_PREEXISTED}" != "1" ]]; then
  msg_info "Writing default 3proxy configuration"
  mkdir -p /etc/3proxy
  cat <<'EOF' >/etc/3proxy/3proxy.cfg
# 3proxy configuration. See man 3proxy.cfg(5) or
# https://3proxy.org/doc/ for the full reference.
# Apply changes with:  systemctl restart 3proxy
# Reload in place with: systemctl reload 3proxy  (SIGUSR1)
#
# WARNING: auth none below means anyone who can reach ports
# 3128/1080 can use this proxy. Keep it on a trusted network
# only. To require authentication:
#   1. add a users line (generate each CR hash with
#      "3proxy_crypt <salt> <password>" and quote the full
#      output entry so the $ signs survive, e.g.
#      users "alice:CR:$3$<salt>$<hash>"),
#   2. CHANGE "auth none" below to "auth strong" (replace the
#      line; do not add a second auth directive), and
#   3. REPLACE "allow *" below with allow ACLs for your users,
#      e.g. "allow alice,bob".
# Merely adding directives while keeping the defaults leaves
# the unauthenticated proxy/socks listeners in place. See
# man 3proxy.cfg(5).

nscache 65536
nserver 8.8.8.8
nserver 8.8.4.4

auth none
allow *
proxy -p3128
socks -p1080

# --- Optional authentication -------------------------------------------
# Uncomment the users line and make the replacements described at
# the top of this file ("auth none" -> "auth strong", "allow *" ->
# your allow ACLs). Do NOT add proxy/socks lines here: the active
# lines above are the only listeners and each port must stay single.
# users "alice:CR:$3$<salt>$<hash>"
EOF
  chown proxy:proxy /etc/3proxy/3proxy.cfg 2>/dev/null || chown root:proxy /etc/3proxy/3proxy.cfg
  chmod 600 /etc/3proxy/3proxy.cfg
  msg_ok "Wrote default 3proxy configuration to /etc/3proxy/3proxy.cfg"
fi

msg_info "Creating 3proxy Service"
# Replace the package's /usr/lib/systemd/system/3proxy.service
# (User=root rewrites aside, it points at the chroot wrapper
# config and runs as the proxy user without any sandboxing) with
# a hardened unit running the same /bin/3proxy binary against
# the flat config above. ProtectSystem=strict makes the whole
# filesystem read-only except /usr/local/3proxy (logs/counters
# from the stock layout, harmless here) and /var/log/3proxy,
# which the proxy user owns (package preinst/postinst chown).
cat <<'EOF' >/etc/systemd/system/3proxy.service
[Unit]
Description=3proxy tiny proxy server
Documentation=https://3proxy.org/ https://github.com/3proxy/3proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=proxy
Group=proxy
Environment=CONFIGFILE=/etc/3proxy/3proxy.cfg
ExecStart=/bin/3proxy ${CONFIGFILE}
ExecReload=/bin/kill -SIGUSR1 $MAINPID
KillMode=process
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
LimitNPROC=infinity
TasksMax=infinity
RuntimeDirectory=3proxy
RuntimeDirectoryMode=0755
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/usr/local/3proxy /var/log/3proxy
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
LockPersonality=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q 3proxy
# The package postinst already started 3proxy under its vendor
# unit; enable does not replace a running process, so restart
# explicitly to apply the hardened unit and flat config above.
if ! $STD systemctl restart 3proxy; then
  msg_error "Failed to restart 3proxy with the hardened service unit. Check: journalctl -u 3proxy"
  exit 1
fi
msg_ok "Created 3proxy Service"

msg_info "Waiting for 3proxy to become healthy"
# 3proxy has no HTTP health endpoint: readiness is the service
# being active AND both proxy ports accepting TCP connections.
# Ports are parsed from the operator config when present
# (subscribed "proxy -p<port>" / "socks -p<port>" lines win in
# file order, defaults 3128/1080 otherwise), so an operator
# who changed the ports in a preserved config is still probed
# on the ports the daemon actually listens on. The parse is
# deliberately tolerant: the -p value is recognized wherever it
# sits among the other valid options on the line (attached or
# separated, options before or after it), and any non-numeric
# or out-of-range value falls back to the default port.
PROXY3_HTTP_PORT="3128"
PROXY3_SOCKS_PORT="1080"
if [[ -f /etc/3proxy/3proxy.cfg ]]; then
  parsed_http_port="$(sed -n 's/^[[:space:]]*proxy[[:space:]][^#]*-p[[:space:]]*\([0-9][0-9]*\).*/\1/p' /etc/3proxy/3proxy.cfg | tail -n 1)"
  if [[ "$parsed_http_port" =~ ^[0-9]+$ ]] && ((10#${parsed_http_port} >= 1 && 10#${parsed_http_port} <= 65535)); then
    PROXY3_HTTP_PORT="$parsed_http_port"
  fi
  parsed_socks_port="$(sed -n 's/^[[:space:]]*socks[[:space:]][^#]*-p[[:space:]]*\([0-9][0-9]*\).*/\1/p' /etc/3proxy/3proxy.cfg | tail -n 1)"
  if [[ "$parsed_socks_port" =~ ^[0-9]+$ ]] && ((10#${parsed_socks_port} >= 1 && 10#${parsed_socks_port} <= 65535)); then
    PROXY3_SOCKS_PORT="$parsed_socks_port"
  fi
fi
PROXY3_HEALTHY=""
PROXY3_HEALTH_DEADLINE=$((SECONDS + 30))
while ((SECONDS < PROXY3_HEALTH_DEADLINE)); do
  if systemctl is-active --quiet 3proxy &&
    timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${PROXY3_HTTP_PORT}" 2>/dev/null &&
    timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${PROXY3_SOCKS_PORT}" 2>/dev/null; then
    PROXY3_HEALTHY="yes"
    break
  fi
  sleep 1
done
if [[ -n "$PROXY3_HEALTHY" ]]; then
  msg_ok "3proxy is healthy (HTTP proxy: ${PROXY3_HTTP_PORT}, SOCKS: ${PROXY3_SOCKS_PORT})"
else
  msg_error "3proxy did not become healthy within 30 seconds. Check: journalctl -u 3proxy"
  exit 1
fi

motd_ssh
customize
cleanup_lxc
