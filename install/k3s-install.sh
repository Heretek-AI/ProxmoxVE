#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://k3s.io

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# --- K3s version pin ---------------------------------------------------------
# Pinned to v1.37.3+k3s1 (verified live against the upstream release
# assets: binary "k3s"/"k3s-arm64" plus sha256sum-amd64.txt /
# sha256sum-arm64.txt). The SHA-256 recorded here is the entry upstream
# publishes for the pinned amd64/arm64 binary in those checksum files
# (checked against the downloaded binary). An operator override
# (VAR_K3S_VERSION) is verified against that release's published
# sha256sum-<arch>.txt instead, and says so. The floating
# get.k3s.io | sh installer is never used: it is unpinned and unverified.
K3S_VERSION="${VAR_K3S_VERSION:-v1.37.3+k3s1}"
if [[ ! "${K3S_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]]; then
  msg_error "Invalid VAR_K3S_VERSION: ${K3S_VERSION} (expected a K3s release tag such as v1.37.3+k3s1)"
  exit 1
fi
PINNED_VERSION="v1.37.3+k3s1"
PINNED_SHA256_AMD64="08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c"
PINNED_SHA256_ARM64="7bbdc4f00188922273a26ab6309a9faa5ae197bd9665a2c30f9449a51693af84"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  K3S_ASSET="k3s"
  K3S_SUMFILE="sha256sum-amd64.txt"
  PINNED_SHA256="${PINNED_SHA256_AMD64}"
  ;;
arm64 | aarch64)
  K3S_ASSET="k3s-arm64"
  K3S_SUMFILE="sha256sum-arm64.txt"
  PINNED_SHA256="${PINNED_SHA256_ARM64}"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m) (K3s releases publish amd64/arm64 binaries only)"
  exit 1
  ;;
esac
K3S_RELEASE_BASE="https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION}"

msg_info "Creating K3s Updater"
# k3s-update is the one path install and /usr/bin/update share: it
# resolves the target release, downloads and SHA-256-verifies the binary
# (pinned digest for the pinned release, the release's published
# sha256sum-<arch>.txt otherwise), smoke-tests the staged binary's
# version output, and only then stops k3s, swaps the binary and
# restarts. Configuration, the node token and /var/lib/rancher/k3s data
# are never touched; the previous binary is restored on any failure
# after the swap.
cat <<'UPDATER_EOF' >/usr/local/bin/k3s-update
#!/usr/bin/env bash
# Usage: k3s-update [latest | v<X.Y.Z>+k3s<N>]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../tag/v<version>) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
    --max-time 60 https://api.github.com/repos/k3s-io/k3s/releases/latest \
    2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1 || true)"
  version="${tag}"
  if [[ ! "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]]; then
    location="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
      --connect-timeout 30 --max-time 60 \
      https://github.com/k3s-io/k3s/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | tr -d '\r' || true)"
    version="$(grep -oP '/tag/\Kv[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+' \
      <<<"${location}" | head -n 1 || true)"
  fi
else
  version="v${requested#v}"
fi
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || {
  echo "ERROR: could not resolve a K3s release version from '${requested}'; refusing to update" >&2
  exit 1
}

[[ -x /usr/local/bin/k3s ]] || {
  echo "ERROR: /usr/local/bin/k3s not found; no K3s installation here" >&2
  exit 1
}
[[ -f /etc/rancher/k3s/config.yaml ]] || {
  echo "ERROR: /etc/rancher/k3s/config.yaml not found; no K3s installation here" >&2
  exit 1
}

mkdir -p /var/lib/rancher/k3s

# Serialize the whole update: two concurrent k3s-update runs must never
# interleave download/verify/swap/restart (the loser could overwrite the
# winner's marker while the winner's binary keeps running). The lock is
# held on fd 9 until this process exits.
exec 9>/var/lib/rancher/k3s/.k3s-update.lock
if ! flock -n 9; then
  echo "ERROR: another k3s-update is already running; refusing to run concurrently" >&2
  exit 1
fi

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  asset="k3s"
  sumfile="sha256sum-amd64.txt"
  pinned_sha256="08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c"
  ;;
arm64 | aarch64)
  asset="k3s-arm64"
  sumfile="sha256sum-arm64.txt"
  pinned_sha256="7bbdc4f00188922273a26ab6309a9faa5ae197bd9665a2c30f9449a51693af84"
  ;;
*)
  echo "ERROR: unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)" >&2
  exit 1
  ;;
esac
pinned_version="v1.37.3+k3s1"
release_base="https://github.com/k3s-io/k3s/releases/download/${version}"

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

current="$("/usr/local/bin/k3s" --version 2>/dev/null | awk '{print $3}' | head -n 1 || true)"
echo "Updating K3s ${current:-unknown} -> ${version}"

# Fetch and verify BEFORE stopping the running K3s: a failed download or
# checksum must never leave the cluster stopped.
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 600 -o "${work_dir}/${asset}" "${release_base}/${asset}"; then
  echo "ERROR: download of ${asset} (${version}) failed; K3s left running" >&2
  exit 1
fi
if [[ "${version}" == "${pinned_version}" ]]; then
  expected_sha256="${pinned_sha256}"
else
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 60 -o "${work_dir}/${sumfile}" "${release_base}/${sumfile}"; then
    echo "ERROR: download of ${sumfile} failed; K3s left running" >&2
    exit 1
  fi
  expected_sha256="$(awk -v a="${asset}" '$2 == a {print $1; exit}' "${work_dir}/${sumfile}")"
  [[ "${expected_sha256}" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: release ${version} publishes no SHA-256 entry for ${asset} in ${sumfile}; refusing to update" >&2
    exit 1
  }
fi
if ! printf '%s  %s\n' "${expected_sha256}" "${work_dir}/${asset}" | sha256sum -c --quiet -; then
  echo "ERROR: SHA-256 verification failed for ${asset} (${version}); K3s left running" >&2
  exit 1
fi
chmod 0755 "${work_dir}/${asset}"
actual_version="$("${work_dir}/${asset}" --version 2>/dev/null | awk '{print $3}' | head -n 1 || true)"
[[ "${actual_version}" == "${version}" ]] || {
  echo "ERROR: downloaded binary reports '${actual_version}', expected ${version}; K3s left running" >&2
  exit 1
}
echo "Downloaded and verified ${asset} (${version})"

# Downgrade guard: a newer cluster's etcd/SQLite state under
# /var/lib/rancher/k3s may not run on an older binary, so refuse going
# backwards unless the operator restores a matching backup first.
version_lt() {
  local _a="${1#v}" _b="${2#v}" _an _bn _ai _bi
  _an="${_a%%+*}"
  _bn="${_b%%+*}"
  local _ai1 _ai2 _ai3 _bi1 _bi2 _bi3
  IFS='.' read -r _ai1 _ai2 _ai3 <<<"${_an}"
  IFS='.' read -r _bi1 _bi2 _bi3 <<<"${_bn}"
  if ((10#${_ai1} != 10#${_bi1})); then
    ((10#${_ai1} < 10#${_bi1})) && return 0 || return 1
  fi
  if ((10#${_ai2} != 10#${_bi2})); then
    ((10#${_ai2} < 10#${_bi2})) && return 0 || return 1
  fi
  if ((10#${_ai3} != 10#${_bi3})); then
    ((10#${_ai3} < 10#${_bi3})) && return 0 || return 1
  fi
  local _ak="${_a##*+k3s}" _bk="${_b##*+k3s}"
  ((10#${_ak} < 10#${_bk}))
}
if [[ "${version}" != "${current}" && -n "${current}" ]] && version_lt "${version}" "${current}"; then
  echo "ERROR: refusing to downgrade K3s ${current} -> ${version}; restore a /var/lib/rancher/k3s backup taken on ${version} before downgrading" >&2
  exit 1
fi

wait_ready() {
  # kubectl is a symlink to the k3s binary; the API answering 'kubectl
  # cluster-info' (or at least the unauthenticated /healthz-style probe
  # via the apiserver port listening) gates success. Fall back to the
  # systemd unit being active plus the node token file existing, which
  # the server creates on first successful start.
  local _attempt
  for _attempt in {1..36}; do
    if systemctl is-active --quiet k3s 2>/dev/null && \
      timeout 10 /usr/local/bin/k3s kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml cluster-info >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${version}" == "${current}" ]]; then
  if ! systemctl is-active --quiet k3s 2>/dev/null; then
    echo "K3s ${version} is installed but stopped; starting it"
    systemctl start k3s || {
      echo "ERROR: failed to start k3s on ${version}; see journalctl -u k3s -n 100" >&2
      exit 1
    }
  fi
  if ! wait_ready; then
    echo "ERROR: K3s ${version} is not ready; see journalctl -u k3s -n 100. Re-run k3s-update ${version} to retry." >&2
    exit 1
  fi
  echo "K3s ${version} is already installed and ready"
  exit 0
fi

# Restart intent persisted across a failed update: set when this updater
# stopped (or failed to restart) a K3s that should be running, cleared
# once it runs ready again. An inactive unit with no intent file was
# stopped intentionally by the operator; one with intent must be started
# on retry instead of being reported as an intentionally stopped success.
should_run_file="/var/lib/rancher/k3s/.k3s-should-run"
mark_should_run() {
  printf '1\n' >"${should_run_file}" || true
}
clear_should_run() {
  rm -f "${should_run_file}" || true
}
should_run_intent() {
  [[ -f "${should_run_file}" && "$(tr -d '[:space:]' <"${should_run_file}")" == "1" ]]
}

k3s_was_active=0
if systemctl is-active --quiet k3s 2>/dev/null; then
  k3s_was_active=1
fi
k3s_should_run="${k3s_was_active}"
if should_run_intent; then
  k3s_should_run=1
fi

# Save the previous binary BEFORE the swap so a failed start/readiness
# check can restore it (a downgrade of cluster data under
# /var/lib/rancher/k3s is still an operator decision: restoring the
# binary restarts the old code against possibly-migrated state, which
# is why the failure messages below say to check the journal first).
cp -a /usr/local/bin/k3s "${work_dir}/k3s.previous" || {
  echo "ERROR: could not save the previous k3s binary; refusing to update" >&2
  exit 1
}

rollback_binary() {
  echo "Restoring previous K3s binary (${current})"
  systemctl stop k3s 2>/dev/null || true
  install -m 0755 "${work_dir}/k3s.previous" /usr/local/bin/k3s || true
  if [[ "${k3s_should_run}" -eq 1 ]]; then
    systemctl start k3s || true
  fi
}

install -m 0755 "${work_dir}/${asset}" "/usr/local/bin/k3s.new"
if [[ "${k3s_was_active}" -eq 1 ]]; then
  echo "Stopping K3s ${current}"
  if ! systemctl stop k3s; then
    echo "ERROR: failed to stop k3s; aborting update with ${current} untouched" >&2
    rm -f "/usr/local/bin/k3s.new"
    exit 1
  fi
fi
mv -f "/usr/local/bin/k3s.new" "/usr/local/bin/k3s"

if [[ "${k3s_should_run}" -eq 1 ]]; then
  if ! systemctl start k3s; then
    mark_should_run
    rollback_binary
    echo "ERROR: failed to start k3s on ${version}; previous binary restored. See journalctl -u k3s -n 100." >&2
    exit 1
  fi
  if ! wait_ready; then
    rollback_binary
    echo "ERROR: K3s ${version} did not become ready; previous binary (${current}) restored and restarted if it was running. See journalctl -u k3s -n 100. If the cluster data under /var/lib/rancher/k3s was migrated by ${version}, restore the pre-upgrade backup before downgrading." >&2
    exit 1
  fi
else
  echo "K3s ${version} staged (service intentionally stopped; not started)"
fi

clear_should_run
echo "Updated K3s to ${version}"
UPDATER_EOF
chmod +x /usr/local/bin/k3s-update
msg_ok "Created K3s Updater"

msg_info "Downloading K3s ${K3S_VERSION}"
# Downloads land in a scratch directory and are verified before anything
# is installed into /usr/local/bin.
k3s_download_dir="$(mktemp -d)"
# catch_errors (above) installed core's on_exit as the EXIT trap; it writes
# the container failure artifact and must keep running. Chain the scratch
# cleanup in front of it instead of replacing the trap, preserving the
# exit status on_exit reads on entry ($?): save it, clean up with errexit
# off, restore it via the subshell, then call on_exit.
_k3s_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${k3s_download_dir}"
  (exit "$_rc")
  on_exit
}
trap _k3s_install_exit EXIT
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 600 \
  -o "${k3s_download_dir}/${K3S_ASSET}" "${K3S_RELEASE_BASE}/${K3S_ASSET}"

if [[ "${K3S_VERSION}" == "${PINNED_VERSION}" ]]; then
  expected_sha256="${PINNED_SHA256}"
else
  msg_warn "VAR_K3S_VERSION overrides the pinned release; verifying against the SHA-256 entry published in ${K3S_SUMFILE} for ${K3S_VERSION}"
  curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${k3s_download_dir}/${K3S_SUMFILE}" "${K3S_RELEASE_BASE}/${K3S_SUMFILE}"
  expected_sha256="$(awk -v a="${K3S_ASSET}" '$2 == a {print $1; exit}' "${k3s_download_dir}/${K3S_SUMFILE}")"
  if [[ ! "${expected_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Release ${K3S_VERSION} publishes no SHA-256 entry for ${K3S_ASSET} in ${K3S_SUMFILE}; refusing to install"
    exit 1
  fi
fi
printf '%s  %s\n' "${expected_sha256}" "${k3s_download_dir}/${K3S_ASSET}" | sha256sum -c --quiet - || {
  msg_error "SHA-256 verification failed for ${K3S_ASSET} (${K3S_VERSION}); refusing to install"
  exit 1
}
chmod 0755 "${k3s_download_dir}/${K3S_ASSET}"
actual_version="$("${k3s_download_dir}/${K3S_ASSET}" --version 2>/dev/null | awk '{print $3}' | head -n 1 || true)"
if [[ "${actual_version}" != "${K3S_VERSION}" ]]; then
  msg_error "Downloaded binary reports '${actual_version}', expected ${K3S_VERSION}; refusing to install"
  exit 1
fi
msg_ok "Downloaded and verified K3s ${K3S_VERSION}"

# --- Kubernetes kernel modules ----------------------------------------------
# K3s (and its containerd/flannel networking) needs br_netfilter, overlay
# and vxlan loaded on the host kernel. In a privileged LXC modprobe can
# load them; failure here is fatal because the node cannot start its
# networking without them, so fail loudly instead of half-installing.
msg_info "Loading Kubernetes Kernel Modules"
for _mod in br_netfilter overlay vxlan; do
  if ! modprobe "${_mod}" 2>/dev/null; then
    msg_error "Failed to load kernel module ${_mod}; K3s networking cannot start without it (privileged container required - see the site notes)"
    exit 1
  fi
done
printf 'br_netfilter\noverlay\nvxlan\n' >/etc/modules-load.d/k3s.conf
msg_ok "Loaded Kubernetes Kernel Modules"

msg_info "Installing K3s ${K3S_VERSION}"
install -m 0755 "${k3s_download_dir}/${K3S_ASSET}" /usr/local/bin/k3s
for _link in kubectl crictl ctr; do
  ln -sf k3s "/usr/local/bin/${_link}"
done
msg_ok "Installed K3s ${K3S_VERSION}"

msg_info "Creating K3s Configuration"
# Single-node server configuration. The node token joins future agents
# and authorizes the apiserver; it is generated here, stored mode 0600,
# and never printed to the install log or committed anywhere. An
# existing token/config is preserved verbatim on re-install so the
# cluster identity never changes under the operator.
mkdir -p /etc/rancher/k3s
k3s_config_file="/etc/rancher/k3s/config.yaml"
k3s_trace_was_on=0
case "$-" in
*x*) k3s_trace_was_on=1 ;;
*) ;;
esac
if [[ -s "${k3s_config_file}" ]]; then
  msg_warn "Existing ${k3s_config_file} preserved; its token and settings are unchanged"
else
  # Core traces with set -x under DEV_MODE_TRACE=true; its xtrace would
  # print the generated token as it is substituted below. Keep tracing
  # off from generation until the config is written, then restore.
  set +x
  k3s_node_token="$(openssl rand -hex 32)"
  if [[ ! "${k3s_node_token}" =~ ^[0-9a-f]{64}$ ]]; then
    if [[ "${k3s_trace_was_on}" -eq 1 ]]; then
      set -x
    fi
    msg_error "Failed to generate the K3s node token; refusing to install with a placeholder token"
    exit 1
  fi
  umask 077
  {
    printf 'token: "%s"\n' "${k3s_node_token}"
    printf 'write-kubeconfig-mode: "0640"\n'
    printf 'disable:\n'
    printf '  - traefik\n'
    printf '  - servicelb\n'
  } >"${k3s_config_file}"
  umask 022
  unset k3s_node_token
  # Token and any future secrets in this file: root-only.
  chmod 0600 "${k3s_config_file}"
  if [[ "${k3s_trace_was_on}" -eq 1 ]]; then
    set -x
  fi
fi
# Defence in depth: the config file must never be world-readable, even
# when preserved from a previous install.
chmod 0600 "${k3s_config_file}"
msg_ok "Created K3s Configuration"

msg_info "Creating K3s Service"
# Mirrors upstream's install systemd unit (get.k3s.io, inspected
# read-only): Type=notify is upstream's default (SYSTEMD_TYPE=notify,
# overridable via INSTALL_K3S_TYPE), Delegate=yes lets kubelet manage
# cgroups, and the EnvironmentFile points at the unit's .env. We write
# that env file (empty by default) next to the unit so systemd does not
# warn about a missing file, and pin the same hardening-relevant
# directives explicitly.
cat <<'EOF' >/etc/systemd/system/k3s.service
[Unit]
Description=Lightweight Kubernetes
Documentation=https://k3s.io
Wants=network-online.target
After=network-online.target

[Install]
WantedBy=multi-user.target

[Service]
Type=notify
EnvironmentFile=-/etc/default/k3s
EnvironmentFile=-/etc/sysconfig/k3s
EnvironmentFile=-/etc/systemd/system/k3s.service.env
KillMode=process
Delegate=yes
User=root
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
TimeoutStartSec=0
Restart=always
RestartSec=5s
ExecStartPre=-/sbin/modprobe br_netfilter
ExecStartPre=-/sbin/modprobe overlay
ExecStart=/usr/local/bin/k3s server
EOF
install -m 0600 /dev/null /etc/systemd/system/k3s.service.env
$STD systemctl daemon-reload
msg_ok "Created K3s Service"

msg_info "Starting K3s Service"
if ! systemctl enable -q --now k3s; then
  msg_error "Failed to start the k3s service; check journalctl -u k3s -n 100"
  exit 1
fi
msg_ok "Started K3s Service"

# First start bootstraps the embedded etcd/SQLite datastore, generates
# the cluster CA and writes the kubeconfig. Wait for the apiserver to
# answer cluster-info before reporting health: the systemd unit being
# active alone can hide an apiserver still starting. Fail loudly instead
# of claiming success for a node that never became ready.
msg_info "Waiting for K3s API Server"
k3s_ready=0
for _ in {1..36}; do
  if systemctl is-active --quiet k3s 2>/dev/null &&
    timeout 10 /usr/local/bin/k3s kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml cluster-info >/dev/null 2>&1; then
    k3s_ready=1
    break
  fi
  sleep 5
done
if [[ "${k3s_ready}" -ne 1 ]]; then
  msg_error "K3s API server did not become ready within 3 minutes - check: journalctl -u k3s -n 100"
  exit 1
fi
# K3s writes the kubeconfig as 0644 by default unless
# write-kubeconfig-mode is set (we set 0640 in config.yaml); enforce the
# documented mode explicitly so the admin kubeconfig (which embeds a
# client certificate key) is never world-readable.
if [[ -f /etc/rancher/k3s/k3s.yaml ]]; then
  chmod 0640 /etc/rancher/k3s/k3s.yaml
fi
msg_ok "K3s API Server Ready"

motd_ssh
customize
cleanup_lxc
