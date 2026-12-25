#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://happydeliver.org | Github: https://github.com/happyDomain/happydeliver

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Domain that receives test email (test-<id>@<domain>). Override at
# container creation with var_happydeliver_domain=<your-domain>; the
# exported value reaches this script through lxc-attach. Defaults to
# upstream's own default so a first install works before DNS is pointed.
HD_DOMAIN="${var_happydeliver_domain:-happydeliver.local}"
if ! printf '%s' "$HD_DOMAIN" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'; then
  echo "Invalid happydeliver domain '${HD_DOMAIN}'; falling back to happydeliver.local" >&2
  HD_DOMAIN="happydeliver.local"
fi
HD_HOSTNAME="$(hostname -f 2>/dev/null || hostname)"
msg_info "Installing Dependencies"
export DEBIAN_FRONTEND=noninteractive
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  postfix \
  postfix-pcre \
  rspamd \
  spamd \
  spamass-milter
msg_ok "Installed Dependencies"

msg_info "Creating happydeliver User"
id happydeliver >/dev/null 2>&1 ||
  useradd --system --create-home --home-dir /var/lib/happydeliver \
    --shell /usr/sbin/nologin happydeliver
msg_ok "Created happydeliver User"

# Standalone (no core functions) rebuild helper, shared by install and
# /usr/bin/update: it fetches the upstream release source tarball over
# HTTPS, builds the Svelte web UI (npm ci + generate:api + build) and
# the Go binary (go generate + CGO build, SQLite needs gcc), then swaps
# the binary into /opt/happydeliver. Upstream publishes no release
# assets or checksums (verified: every GitHub release has zero assets),
# so there is no published digest to verify the archive against; the
# download is HTTPS-only to the pinned upstream repository.
msg_info "Creating Build Helper"
cat <<'HELPER_EOF' >/usr/local/bin/happydeliver-build
#!/usr/bin/env bash
set -euo pipefail

log() { echo "[happydeliver-build] $*"; }
fail() { echo "[happydeliver-build] ERROR: $*" >&2; exit 1; }

case "$(uname -m)" in
  x86_64 | amd64) GOARCH="amd64"; NODEARCH="x64" ;;
  aarch64 | arm64) GOARCH="arm64"; NODEARCH="arm64" ;;
  *) fail "unsupported architecture: $(uname -m)" ;;
esac

command -v gcc >/dev/null 2>&1 || fail "gcc not found (install build-essential)"
command -v jq >/dev/null 2>&1 || fail "jq not found"
command -v curl >/dev/null 2>&1 || fail "curl not found"

TAG="${1:-latest}"
if [[ "$TAG" == "latest" ]]; then
  TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    https://api.github.com/repos/happyDomain/happydeliver/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid release tag: ${TAG}"

SRC="/opt/happydeliver-src"
TMPD="$(mktemp -d /var/tmp/happydeliver-build.XXXXXX)"
trap 'rm -rf "${TMPD}"' EXIT

log "Downloading happyDomain/happydeliver ${TAG}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  "https://github.com/happyDomain/happydeliver/archive/refs/tags/${TAG}.tar.gz" \
  -o "${TMPD}/src.tar.gz"
rm -rf "${SRC}"
mkdir -p "${SRC}"
tar -xzf "${TMPD}/src.tar.gz" -C "${SRC}" --strip-components=1
[[ -f "${SRC}/go.mod" && -f "${SRC}/web/package.json" && -d "${SRC}/cmd/happyDeliver" ]] ||
  fail "unexpected archive layout in ${SRC}"

# --- Go toolchain (version floor from go.mod) -------------------------
NEED_GO="$(awk '$1 == "go" { print $2; exit }' "${SRC}/go.mod")"
[[ -n "${NEED_GO}" ]] || fail "could not read go version from go.mod"
export PATH="/usr/local/go/bin:${PATH}"
CUR_GO=""
if command -v go >/dev/null 2>&1; then
  CUR_GO="$(go version | awk '{print $3}' | sed 's/^go//')"
fi
if [[ -z "${CUR_GO}" ]] ||
  [[ "$(printf '%s\n' "${NEED_GO}" "${CUR_GO}" | sort -V | head -n 1)" != "${NEED_GO}" ]]; then
  log "Installing Go ${NEED_GO} (have: ${CUR_GO:-none})"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    "https://go.dev/dl/go${NEED_GO}.linux-${GOARCH}.tar.gz" \
    -o "${TMPD}/go.tar.gz"
  rm -rf /usr/local/go
  tar -xzf "${TMPD}/go.tar.gz" -C /usr/local
  export PATH="/usr/local/go/bin:${PATH}"
fi

# --- Node.js 24 (upstream Dockerfile builds the UI with node:24) ----
CUR_NODE_MAJOR=0
if command -v node >/dev/null 2>&1; then
  CUR_NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
fi
if [[ "${CUR_NODE_MAJOR}" != "24" ]]; then
  log "Installing Node.js 24 (have major: ${CUR_NODE_MAJOR})"
  NODE_VER="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    https://nodejs.org/dist/index.json |
    jq -r '[.[] | select(.version | startswith("v24."))][0].version // empty')"
  [[ -n "${NODE_VER}" ]] || fail "could not resolve latest Node.js 24 version"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    "https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-${NODEARCH}.tar.gz" \
    -o "${TMPD}/node.tar.gz"
  tar -xzf "${TMPD}/node.tar.gz" -C /usr/local --strip-components=1
  export PATH="/usr/local/bin:${PATH}"
fi
command -v npm >/dev/null 2>&1 || fail "npm not found after Node.js setup"

# --- Build the web UI (embedded into the Go binary) -------------------
log "Building web UI"
cd "${SRC}/web"
npm ci
npm run generate:api
npm run build
[[ -f "${SRC}/web/build/index.html" ]] || fail "web build produced no build/index.html"

# --- Build the Go binary ----------------------------------------------
log "Building happyDeliver ${TAG}"
cd "${SRC}"
go generate ./...
CGO_ENABLED=1 go build \
  -ldflags="-X git.happydns.org/happyDeliver/internal/version.Version=${TAG}" \
  -o "${TMPD}/happyDeliver" ./cmd/happyDeliver
[[ -x "${TMPD}/happyDeliver" ]] || fail "go build produced no binary"

# --- Swap into place (config + database are preserved) ----------------
mkdir -p /opt/happydeliver
install -o happydeliver -g happydeliver -m 0755 \
  "${TMPD}/happyDeliver" "/opt/happydeliver/.happyDeliver.new.$$"
mv "/opt/happydeliver/.happyDeliver.new.$$" /opt/happydeliver/happyDeliver

# Record the version only after a successful build+swap, so a failed
# build is retried instead of being mistaken for a completed update.
printf '%s\n' "${TAG}" >/root/.happydeliver.tmp.$$
mv /root/.happydeliver.tmp.$$ /root/.happydeliver

# Reclaim build-heavy trees; the UI is embedded in the binary.
rm -rf "${SRC}/web/node_modules" "${SRC}/web/build" "${SRC}/web/.svelte-kit"
log "Built happyDeliver ${TAG}"
HELPER_EOF
chmod 0755 /usr/local/bin/happydeliver-build
bash -n /usr/local/bin/happydeliver-build
msg_ok "Created Build Helper"

msg_info "Building HappyDeliver (Patience)"
/usr/local/bin/happydeliver-build
msg_ok "Built HappyDeliver"

msg_info "Configuring HappyDeliver"
mkdir -p /etc/happydeliver /var/lib/happydeliver /var/log/happydeliver
chown happydeliver:happydeliver /var/lib/happydeliver /var/log/happydeliver
chmod 0750 /var/lib/happydeliver /var/log/happydeliver
# Written under a restrictive umask: operators may later add API keys
# (VirusTotal, blacklist sources) to this file. systemd reads it as
# EnvironmentFile for the happydeliver unit; every key also works as a
# HAPPYDELIVER_* environment variable or -flag upstream.
(
  umask 077
  cat <<EOF >/etc/happydeliver/happydeliver.conf
# HappyDeliver configuration (upstream HAPPYDELIVER_* env names).
# Edit HAPPYDELIVER_DOMAIN to your public mail domain, point its DNS
# A/AAAA records at this container, then restart: systemctl restart happydeliver postfix
HAPPYDELIVER_DATABASE_TYPE=sqlite
HAPPYDELIVER_DATABASE_DSN=/var/lib/happydeliver/happydeliver.db
HAPPYDELIVER_DOMAIN=${HD_DOMAIN}
HAPPYDELIVER_BIND=:8080
HAPPYDELIVER_ADDRESS_PREFIX=test-
HAPPYDELIVER_LMTP_ADDR=127.0.0.1:2525
HAPPYDELIVER_RSPAMD_API_URL=http://127.0.0.1:11334
HAPPYDELIVER_RSPAMD_SCAN_URL=http://127.0.0.1:11333
# Optional, set only if true for your deployment (see upstream README):
#HAPPYDELIVER_PUBLIC_URL=https://<public-host>
#HAPPYDELIVER_TRUSTED_PROXY=<exact-proxy-ip>
#HAPPYDELIVER_DISABLE_EML_UPLOAD=true
#HAPPYDELIVER_VIRUSTOTAL_API_KEY=<key>
EOF
)
chmod 0600 /etc/happydeliver/happydeliver.conf
msg_ok "Configured HappyDeliver"

msg_info "Configuring Postfix"
# Config shape follows upstream's bundled Docker Postfix config
# (docker/postfix/main.cf), adapted to Debian paths/users. One honest
# deviation: upstream's authentication_milter (Mail::Milter::
# Authentication, SPF/DKIM/DMARC/BIMI/ARC annotation) has no Debian
# package and is not installed; see the site notes. SpamAssassin and
# rspamd milters below are the Debian-packaged equivalent annotation.
cat <<'EOF' >/etc/postfix/main.cf
# Postfix main configuration for HappyDeliver (adapted from upstream
# docker/postfix/main.cf; __HOSTNAME__/__DOMAIN__ substituted below).
compatibility_level = 3.6
myhostname = __HOSTNAME__
mydomain = __DOMAIN__
myorigin = $mydomain
inet_interfaces = all
inet_protocols = all
mydestination = localhost.$mydomain, localhost
mynetworks = 127.0.0.0/8 [::1]/128
relay_domains = $mydomain
message_size_limit = 10485760
mailbox_size_limit = 0
queue_minfree = 50000000
anvil_rate_time_unit = 60s
smtpd_client_message_rate_limit = __MESSAGE_RATE_LIMIT__
smtpd_client_recipient_rate_limit = __MESSAGE_RATE_LIMIT__
transport_maps = pcre:/etc/postfix/transport_maps
lmtp_destination_concurrency_limit = __LMTP_CONCURRENCY__
milter_default_action = accept
milter_protocol = 6
smtpd_milters = unix:/var/spool/postfix/spamassassin/spamass-milter.sock unix:/var/spool/postfix/rspamd/rspamd-milter.sock
non_smtpd_milters = $smtpd_milters
smtpd_recipient_restrictions =
    permit_mynetworks,
    reject_unauth_destination
smtpd_tls_received_header = yes
debug_peer_level = 2
EOF
cat <<'EOF' >/etc/postfix/master.cf
# Postfix master configuration for HappyDeliver (upstream service set,
# minus the Docker-only maildrop pipe which is not installed here).
smtp      inet  n       -       n       -       -       smtpd
tlsmgr    unix  -       -       n       1000?   1       tlsmgr
pickup    unix  n       -       n       60      1       pickup
cleanup   unix  n       -       n       -       0       cleanup
qmgr      unix  n       -       n       300     1       qmgr
rewrite   unix  -       -       n       -       -       trivial-rewrite
bounce    unix  -       -       n       -       0       bounce
defer     unix  -       -       n       -       0       bounce
trace     unix  -       -       n       -       0       bounce
verify    unix  -       -       n       -       1       verify
flush     unix  n       -       n       1000?   0       flush
proxymap  unix  -       -       n       -       -       proxymap
proxywrite unix -       -       n       -       1       proxymap
smtp      unix  -       -       n       -       -       smtp
relay     unix  -       -       n       -       -       smtp
showq     unix  n       -       -       -       -       showq
error     unix  -       -       n       -       -       error
retry     unix  -       -       n       -       -       error
discard   unix  -       -       n       -       -       discard
local     unix  -       n       n       -       -       local
virtual   unix  n       n       -       -       -       virtual
lmtp      unix  -       -       n       -       -       lmtp
anvil     unix  -       -       n       -       1       anvil
scache    unix  -       -       n       -       1       scache
EOF
HD_DOMAIN_ESCAPED="$(printf '%s' "${HD_DOMAIN}" | sed 's/\./\\./g')"
cat <<EOF >/etc/postfix/transport_maps
# Transport map - route test emails to the HappyDeliver LMTP server
# (127.0.0.1:2525). Pattern follows upstream, scoped to this domain.
/^test-[a-zA-Z2-7-]{26,30}@${HD_DOMAIN_ESCAPED}\$/  lmtp:inet:127.0.0.1:2525
EOF
cat <<'EOF' >/etc/postfix/aliases
postmaster: root
root: root
EOF
sed -i "s/__HOSTNAME__/${HD_HOSTNAME}/g; s/__DOMAIN__/${HD_DOMAIN}/g; s/__MESSAGE_RATE_LIMIT__/20/g; s/__LMTP_CONCURRENCY__/4/g" /etc/postfix/main.cf
$STD postalias /etc/postfix/aliases
msg_ok "Configured Postfix"

msg_info "Creating Milter Spool Directories"
mkdir -p /var/spool/postfix/spamassassin /var/spool/postfix/rspamd
chown mail:mail /var/spool/postfix/spamassassin
chmod 0750 /var/spool/postfix/spamassassin
# Debian's rspamd user is _rspamd (not rspamd as in upstream's Alpine).
chown _rspamd:mail /var/spool/postfix/rspamd
chmod 0750 /var/spool/postfix/rspamd
usermod -aG mail _rspamd
usermod -aG mail postfix
usermod -aG mail spamass-milter
msg_ok "Created Milter Spool Directories"

msg_info "Configuring rspamd"
cat <<'EOF' >/etc/rspamd/local.d/actions.conf
no_action = 0;
reject = null;
add_header = null;
rewrite_subject = null;
greylist = null;
EOF
cat <<'EOF' >/etc/rspamd/local.d/milter_headers.conf
extended_spam_headers = true;
skip_local = false;
skip_authenticated = false;
EOF
cat <<'EOF' >/etc/rspamd/local.d/options.inc
use_redis = false;
EOF
cat <<'EOF' >/etc/rspamd/local.d/worker-proxy.inc
bind_socket = "/var/spool/postfix/rspamd/rspamd-milter.sock mode=0660 owner=_rspamd group=mail";
upstream "local" {
  default = yes;
  self_scan = yes;
}
EOF
msg_ok "Configured rspamd"

msg_info "Configuring SpamAssassin"
mkdir -p /etc/mail/spamassassin
cat <<'EOF' >/etc/mail/spamassassin/local.cf
# SpamAssassin configuration for HappyDeliver (upstream local.cf verbatim in substance)
use_network_tests 1
use_rbls 1
use_spf 1
use_dkim 1
use_bayes 0
bayes_auto_learn 0
required_score 5.0
add_header all Status "_YESNO_, score=_SCORE_ required=_REQD_ tests=_TESTS_ autolearn=_AUTOLEARN_ version=_VERSION_"
add_header all Level _STARS(*)_
add_header all Report _REPORT_
rewrite_header Subject [SPAM:_SCORE_]
skip_rbl_checks 0
ok_languages all
rbl_timeout 5
user_scores_dsn_timeout 3
user_scores_sql_override 0
dns_query_restriction deny sa-trusted.bondedsender.org
dns_query_restriction deny sa-accredit.habeas.com
dns_query_restriction deny bl.score.senderscore.com
score RCVD_IN_VALIDITY_CERTIFIED_BLOCKED 0
score RCVD_IN_VALIDITY_RPBL_BLOCKED 0
score RCVD_IN_VALIDITY_SAFE_BLOCKED 0
score RCVD_IN_VALIDITY_CERTIFIED 0
score RCVD_IN_VALIDITY_RPBL 0
score RCVD_IN_VALIDITY_SAFE 0
score EMPTY_MESSAGE 0
EOF
msg_ok "Configured SpamAssassin"

# Rule update is best-effort (upstream entrypoint tolerates failure):
# it needs network access and must not fail an otherwise complete install.
sa-update >/dev/null 2>&1 || echo "SpamAssassin rules update failed (may retry with: sa-update)" >&2

msg_info "Creating Services"
cat <<'EOF' >/etc/systemd/system/happydeliver.service
[Unit]
Description=HappyDeliver Email Deliverability Tester
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=happydeliver
Group=happydeliver
WorkingDirectory=/opt/happydeliver
EnvironmentFile=/etc/happydeliver/happydeliver.conf
Environment=GIN_MODE=release
ExecStart=/opt/happydeliver/happyDeliver server
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
cat <<'EOF' >/etc/systemd/system/spamass-milter.service
[Unit]
Description=SpamAssassin Milter (for Postfix/HappyDeliver)
Wants=network-online.target spamd.service
After=network-online.target spamd.service

[Service]
Type=simple
User=spamass-milter
Group=mail
SupplementaryGroups=mail
ExecStart=/usr/sbin/spamass-milter -p /var/spool/postfix/spamassassin/spamass-milter.sock -m -u spamass-milter
Restart=on-failure
RestartSec=5
UMask=0007

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Services"

msg_info "Starting Services"
systemctl enable -q --now rspamd spamd spamass-milter postfix happydeliver
if ! systemctl is-active --quiet happydeliver; then
  echo "happydeliver service failed to start; see: journalctl -u happydeliver" >&2
  exit 1
fi
msg_ok "Started Services"

motd_ssh
customize
cleanup_lxc
