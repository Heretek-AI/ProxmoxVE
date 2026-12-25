#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/coder/code-server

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
  jq
msg_ok "Installed Dependencies"

msg_info "Creating code-server Updater"
cat <<'EOF' >/usr/local/bin/code-server-update
#!/usr/bin/env bash
# Downloads the official code-server standalone release, verifies its
# SHA-256 digest from the GitHub release asset metadata, and installs it
# under /opt/code-server (symlinked to /usr/local/bin/code-server).
# Usage: code-server-update [latest | X.Y.Z]
#
# code-server publishes no .sha256 sidecar asset; the digest is read from
# the release asset's `digest` field (GitHub API, sha256:<hex>) of the
# same release object that lists the tarball. The tarball is verified
# against that digest BEFORE the running service is touched.
set -euo pipefail

CS_CONFIG="${CS_CONFIG:-/var/lib/code-server/.config/code-server/config.yaml}"

# Derive the readiness probe target from the effective listener
# configuration: this installer preserves an existing config.yaml
# (bind-addr/cert edits survive updates) and the systemd unit reads
# it, so probing a hardcoded 127.0.0.1:8080 would roll back a healthy
# release whenever an operator moved the listener (e.g. :9090) or
# enabled TLS. Loopback always reaches a 0.0.0.0/[::] bind; an explicit
# loopback bind is probed directly; proxy binds (127.0.0.1) work too.
# The scheme follows the cert setting (cert: false -> http, otherwise
# https -- code-server warns and serves plain HTTP when cert is set
# without cert/key, but probing https is the safe failure mode there).
cs_probe_url() {
  local cfg="${1:?cs_probe_url: config path required}"
  local bind_raw="" cert_raw=""
  if [[ -r "${cfg}" ]]; then
    bind_raw="$(sed -n 's/^[[:space:]]*bind-addr:[[:space:]]*//p' "${cfg}" | head -n 1)"
    cert_raw="$(sed -n 's/^[[:space:]]*cert:[[:space:]]*//p' "${cfg}" | head -n 1)"
  fi
  # code-server parses config.yaml as YAML before interpreting these
  # values: strip surrounding quotes and inline comments so that
  # `cert: "false"`, `cert: false # HTTP` and
  # `bind-addr: 0.0.0.0:9090 # LAN` derive the served listener scheme/
  # port instead of falling back to https/8080. Quoted strings keep
  # everything up to the closing quote; plain scalars drop a
  # whitespace-introduced ` #...` comment (YAML rule).
  bind_raw="$(printf '%s' "${bind_raw}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  case "${bind_raw}" in
    \"*) bind_raw="${bind_raw#\"}"; bind_raw="${bind_raw%%\"*}" ;;
    \'*) bind_raw="${bind_raw#\'}"; bind_raw="${bind_raw%%\'*}" ;;
    *) bind_raw="${bind_raw%%[[:space:]]#*}"; bind_raw="$(printf '%s' "${bind_raw}" | sed 's/[[:space:]]*$//')" ;;
  esac
  cert_raw="$(printf '%s' "${cert_raw}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  case "${cert_raw}" in
    \"*) cert_raw="${cert_raw#\"}"; cert_raw="${cert_raw%%\"*}" ;;
    \'*) cert_raw="${cert_raw#\'}"; cert_raw="${cert_raw%%\'*}" ;;
    *) cert_raw="${cert_raw%%[[:space:]]#*}"; cert_raw="$(printf '%s' "${cert_raw}" | sed 's/[[:space:]]*$//')" ;;
  esac
  cert_raw="${cert_raw,,}"
  # code-server's default listener when bind-addr is omitted is
  # localhost:8080 -- the fallback must carry a host so the derived
  # host is not the bare port ("8080").
  local hostport="${bind_raw:-localhost:8080}"
  local addrport="${hostport##*@}"
  local port="" host=""
  case "${addrport}" in
    *:*)
      port="${addrport##*:}"
      host="${addrport%:*}"
      ;;
    *)
      port="${addrport}"
      host="127.0.0.1"
      ;;
  esac
  [[ "${port}" =~ ^[0-9]+$ ]] || port=8080
  [[ -n "${host}" ]] || host="127.0.0.1"
  case "${host}" in
    0.0.0.0 | "::" | "[::]" | "") host="127.0.0.1" ;;
  esac
  local scheme="http"
  case "${cert_raw}" in
    false | no | off | null | "~" | "") scheme="http" ;;
    *) scheme="https" ;;
  esac
  printf '%s://%s:%s/login\n' "${scheme}" "${host}" "${port}"
}

cs_probe_ready() {
  local cfg="${1:?cs_probe_ready: config path required}"
  local url
  url="$(cs_probe_url "${cfg}")"
  curl -fsSk --connect-timeout 2 --max-time 5 -o /dev/null "${url}" 2>/dev/null
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/coder/code-server/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid code-server release tag: ${tag}" >&2
  exit 1
}
version="${tag#v}"

case "$(uname -m)" in
x86_64) target="amd64" ;;
aarch64 | arm64) target="arm64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m) (supported: x86_64/amd64, aarch64/arm64)" >&2
  exit 1
  ;;
esac

asset="code-server-${version}-linux-${target}.tar.gz"
base_url="https://github.com/coder/code-server/releases/download/${tag}"

# Resolve the expected digest from the same release's asset metadata.
release_json="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/coder/code-server/releases/tags/${tag}")"
expected_sha="$(printf '%s' "${release_json}" | jq -r --arg name "${asset}" \
  '.assets[] | select(.name == $name) | .digest // empty' | sed 's/^sha256://')"
[[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset} in release ${tag}; refusing to install unverified" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"

actual_sha="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
if [[ "${actual_sha}" != "${expected_sha}" ]]; then
  echo "ERROR: SHA-256 mismatch for ${asset} (expected ${expected_sha}, got ${actual_sha}); aborting" >&2
  exit 1
fi

extract_dir="${tmpdir}/extract"
mkdir -p "${extract_dir}"
tar -xzf "${tmpdir}/${asset}" -C "${extract_dir}"
src_dir="${extract_dir}/code-server-${version}-linux-${target}"
[[ -x "${src_dir}/bin/code-server" ]] || {
  echo "ERROR: code-server binary missing from ${asset}" >&2
  exit 1
}

# Download and SHA-256 verification are complete and the running service
# is untouched until here. Stop it only for the install swap, and restart
# it on any failure after the stop (EXIT trap) so a failed update leaves
# the previous version serving instead of a stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start code-server 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

install_root="/opt/code-server"
mkdir -p "${install_root}"
staging="${install_root}/.staging-${version}-$$"
rm -rf "${staging}"
mkdir -p "${staging}"
cp -a "${src_dir}/." "${staging}/"

was_active=0
if systemctl is-active --quiet code-server 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop code-server
fi

# Atomic-ish swap: move any previous install aside, move staging into
# place, then repoint the symlink. On failure the previous tree is
# restored before the service restart trap fires.
previous=""
if [[ -d "${install_root}/current" && ! -L "${install_root}/current" ]]; then
  previous="${install_root}/.previous-$$"
  mv "${install_root}/current" "${previous}"
fi
mv "${staging}" "${install_root}/current"
ln -sfn "${install_root}/current/bin/code-server" /usr/local/bin/code-server

if [[ "${was_active}" -eq 1 ]]; then
  # Type=simple start can return 0 before code-server initializes, so
  # require a bounded readiness probe before clearing service_stopped,
  # deleting the previous tree, or recording the new version below.
  ready=0
  if systemctl start code-server; then
    probe_deadline=$((SECONDS + 30))
    while [[ "${SECONDS}" -lt "${probe_deadline}" ]]; do
      if cs_probe_ready "${CS_CONFIG}"; then
        ready=1
        break
      fi
      sleep 1
    done
  fi
  if [[ "${ready}" -eq 1 ]]; then
    service_stopped=0
    rm -rf "${previous}"
  else
    echo "ERROR: code-server ${version} failed to start or become ready; rolling back" >&2
    systemctl stop code-server 2>/dev/null || true
    rm -rf "${install_root}/current"
    if [[ -n "${previous}" ]]; then
      mv "${previous}" "${install_root}/current"
    fi
    ln -sfn "${install_root}/current/bin/code-server" /usr/local/bin/code-server 2>/dev/null || true
    exit 1
  fi
else
  rm -rf "${previous}"
fi

echo "${version}" >"${HOME:-/root}/.code-server"
echo "Installed code-server ${version}"
EOF
chmod +x /usr/local/bin/code-server-update
msg_ok "Created code-server Updater"

msg_info "Installing code-server"
$STD /usr/local/bin/code-server-update "${var_code_server_version:-latest}"
msg_ok "Installed code-server"

msg_info "Creating code-server User"
# code-server runs user code (terminals, extensions). A dedicated system
# user with a home directory keeps its config/data out of root's home and
# bounds the blast radius if the web UI is compromised. The service runs
# as this user, NOT root.
if ! id code-server >/dev/null 2>&1; then
  $STD useradd --system --user-group --create-home --home-dir /var/lib/code-server --shell /usr/sbin/nologin code-server
fi
mkdir -p /var/lib/code-server/.config/code-server /var/lib/code-server/.local/share/code-server
chown -R code-server:code-server /var/lib/code-server
chmod 0750 /var/lib/code-server
msg_ok "Created code-server User"

msg_info "Creating code-server Config"
# Password handling (security-review):
# - A fresh random password is generated at install time (never committed,
#   never a default). It is hashed with the argon2 module bundled in the
#   code-server tarball (via its bundled node runtime) and stored as
#   `hashed-password:` in config.yaml. The plaintext is shown ONCE at
#   install time so the operator can log in, then discarded.
# - code-server has NO `hash-pass` subcommand (verified against the
#   4.150.0 binary `--help`); upstream documents `npx argon2-cli -e`,
#   which would pull an unpinned npm package at install time. The bundled
#   argon2 module is the same code code-server itself uses to hash
#   passwords internally (out/node/util.js `hash()`), so the produced
#   hash is format-compatible by construction.
# - Fallback: if argon2 hashing via the bundled node fails (missing
#   module, node error), the plaintext random password is written as
#   `password:` in the same 0600 config file instead. Code-server treats
#   both identically at login; the 0600 file is the protection boundary
#   either way (see FAQ: config file holds the credential).
# - `cert: false` means plain HTTP on 0.0.0.0:8080 — the password crosses
#   the wire in cleartext on first login and every request. This is the
#   upstream default; operators MUST put it behind a TLS reverse proxy
#   (or a VPN/mesh) before exposing it beyond a trusted LAN. Documented
#   in the frontend JSON notes and the ct completion message.
config_file="/var/lib/code-server/.config/code-server/config.yaml"
if [[ ! -f "${config_file}" ]]; then
  plain_password="$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
  hashed_password=""
  node_bin="/opt/code-server/current/lib/node"
  argon_dir="/opt/code-server/current/node_modules"
  if [[ -x "${node_bin}" && -d "${argon_dir}/argon2" ]]; then
    # Pass the password via argv-less stdin env to avoid process-list
    # exposure: node reads $CS_PLAIN_PW from its environment.
    hashed_password="$(CS_PLAIN_PW="${plain_password}" NODE_PATH="${argon_dir}" "${node_bin}" -e \
      'require("argon2").hash(process.env.CS_PLAIN_PW).then(h=>process.stdout.write(h)).catch(()=>process.exit(1))' \
      2>/dev/null || true)"
  fi
  {
    printf 'bind-addr: 0.0.0.0:8080\n'
    printf 'auth: password\n'
    if [[ "${hashed_password}" =~ ^\$argon2 ]]; then
      printf 'hashed-password: "%s"\n' "${hashed_password}"
    else
      printf 'password: %s\n' "${plain_password}"
    fi
    printf 'cert: false\n'
    printf 'disable-telemetry: true\n'
  } >"${config_file}"
  chmod 0600 "${config_file}"
  chown code-server:code-server "${config_file}"
  # The plaintext is printed exactly once, here, so the operator can log
  # in and (recommended) immediately change it in config.yaml.
  msg_ok "Generated code-server password (shown once, stored hashed or in 0600 config): ${plain_password}"
else
  chmod 0600 "${config_file}"
  chown code-server:code-server "${config_file}"
  msg_ok "code-server config already exists; kept existing password"
fi
msg_ok "Created code-server Config"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/code-server.service
[Unit]
Description=code-server (VS Code in the browser)
Documentation=https://coder.com/docs/code-server/latest/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=code-server
Group=code-server
Environment=HOME=/var/lib/code-server
Environment=XDG_CONFIG_HOME=/var/lib/code-server/.config
Environment=XDG_DATA_HOME=/var/lib/code-server/.local/share
Environment=SHELL=/bin/bash
ExecStart=/usr/local/bin/code-server --config /var/lib/code-server/.config/code-server/config.yaml
Restart=on-failure
RestartSec=5
# code-server spawns terminals/extensions as this user by design; the
# hardening below bounds the daemon itself without breaking that.
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/code-server

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now code-server

# Wait briefly for the HTTP listener, then fail loudly instead of
# reporting success for a dead service. Each probe is time-bounded
# (--max-time) and the whole check has an overall deadline, and a
# successful probe is required even if the process stays active. The
# probe target comes from the effective config (bind-addr/cert), which
# an existing install preserves and the unit reads -- never a
# hardcoded port (see cs_probe_url in the updater above).
cs_config_file="/var/lib/code-server/.config/code-server/config.yaml"
cs_probe_url() {
  local cfg="${1:?cs_probe_url: config path required}"
  local bind_raw="" cert_raw=""
  if [[ -r "${cfg}" ]]; then
    bind_raw="$(sed -n 's/^[[:space:]]*bind-addr:[[:space:]]*//p' "${cfg}" | head -n 1)"
    cert_raw="$(sed -n 's/^[[:space:]]*cert:[[:space:]]*//p' "${cfg}" | head -n 1)"
  fi
  # code-server parses config.yaml as YAML before interpreting these
  # values: strip surrounding quotes and inline comments so that
  # `cert: "false"`, `cert: false # HTTP` and
  # `bind-addr: 0.0.0.0:9090 # LAN` derive the served listener scheme/
  # port instead of falling back to https/8080. Quoted strings keep
  # everything up to the closing quote; plain scalars drop a
  # whitespace-introduced ` #...` comment (YAML rule).
  bind_raw="$(printf '%s' "${bind_raw}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  case "${bind_raw}" in
  \"*)
    bind_raw="${bind_raw#\"}"
    bind_raw="${bind_raw%%\"*}"
    ;;
  \'*)
    bind_raw="${bind_raw#\'}"
    bind_raw="${bind_raw%%\'*}"
    ;;
  *)
    bind_raw="${bind_raw%%[[:space:]]#*}"
    bind_raw="$(printf '%s' "${bind_raw}" | sed 's/[[:space:]]*$//')"
    ;;
  esac
  cert_raw="$(printf '%s' "${cert_raw}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  case "${cert_raw}" in
  \"*)
    cert_raw="${cert_raw#\"}"
    cert_raw="${cert_raw%%\"*}"
    ;;
  \'*)
    cert_raw="${cert_raw#\'}"
    cert_raw="${cert_raw%%\'*}"
    ;;
  *)
    cert_raw="${cert_raw%%[[:space:]]#*}"
    cert_raw="$(printf '%s' "${cert_raw}" | sed 's/[[:space:]]*$//')"
    ;;
  esac
  cert_raw="${cert_raw,,}"
  # code-server's default listener when bind-addr is omitted is
  # localhost:8080 -- the fallback must carry a host so the derived
  # host is not the bare port ("8080").
  local hostport="${bind_raw:-localhost:8080}"
  local addrport="${hostport##*@}"
  local port="" host=""
  case "${addrport}" in
  *:*)
    port="${addrport##*:}"
    host="${addrport%:*}"
    ;;
  *)
    port="${addrport}"
    host="127.0.0.1"
    ;;
  esac
  [[ "${port}" =~ ^[0-9]+$ ]] || port=8080
  [[ -n "${host}" ]] || host="127.0.0.1"
  case "${host}" in
  0.0.0.0 | "::" | "[::]" | "") host="127.0.0.1" ;;
  esac
  local scheme="http"
  case "${cert_raw}" in
  false | no | off | null | "~" | "") scheme="http" ;;
  *) scheme="https" ;;
  esac
  printf '%s://%s:%s/login\n' "${scheme}" "${host}" "${port}"
}
cs_probe_ready() {
  local cfg="${1:?cs_probe_ready: config path required}"
  local url
  url="$(cs_probe_url "${cfg}")"
  curl -fsSk --connect-timeout 2 --max-time 5 -o /dev/null "${url}" 2>/dev/null
}
probe_ok=0
probe_deadline=$((SECONDS + 30))
while [[ "${SECONDS}" -lt "${probe_deadline}" ]]; do
  if cs_probe_ready "${cs_config_file}"; then
    probe_ok=1
    break
  fi
  sleep 1
done
if [[ "${probe_ok}" != "1" ]]; then
  msg_error "code-server login endpoint did not become ready; check: journalctl -u code-server"
  exit 1
fi
if ! systemctl is-active --quiet code-server; then
  msg_error "code-server failed to start; check: journalctl -u code-server"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
