#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/simplex-chat/simplex-chat

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. Upstream publishes per-asset SHA-256 digests on
# the release (verified against the v7.1.7 asset list); the download is
# TLS-only from GitHub and the digest is verified before dpkg runs.
# Re-verify before bumping: compare against the release asset digests.
SIMPLEX_CHAT_VERSION="v7.1.7"
SIMPLEX_CHAT_RELEASE="https://github.com/simplex-chat/simplex-chat/releases/download/${SIMPLEX_CHAT_VERSION}"
SIMPLEX_CHAT_SHA256_X86_64="febcf69f281a0a239873084341c61259c775430521c9df998d7aff9e36ea13e9"
SIMPLEX_CHAT_SHA256_AARCH64="7970c8db0b5d5ad4a304e79ef04957f17feb229c2b769fd5480b40b06afdd54f"

# The upstream .deb declares no Depends but the binary is dynamically
# linked (libssl3/libcrypto3, libgmp10, libz). Install them explicitly so
# dpkg -i cannot leave a half-configured package. Verified on Debian 13
# (glibc 2.41): the binary needs GLIBC <= 2.34 and OPENSSL_3.0.0.
msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  libgmp10 \
  libssl3 \
  zlib1g
msg_ok "Installed Dependencies"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  SIMPLEX_CHAT_DEB="simplex-chat-ubuntu-22_04-x86_64.deb"
  SIMPLEX_CHAT_SHA256="$SIMPLEX_CHAT_SHA256_X86_64"
  ;;
arm64 | aarch64)
  SIMPLEX_CHAT_DEB="simplex-chat-ubuntu-22_04-aarch64.deb"
  SIMPLEX_CHAT_SHA256="$SIMPLEX_CHAT_SHA256_AARCH64"
  ;;
*)
  msg_error "Unsupported architecture for ${APP:-SimpleX Chat}: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Downloading ${SIMPLEX_CHAT_DEB} ${SIMPLEX_CHAT_VERSION}"
SIMPLEX_CHAT_TMP="$(mktemp -d)"
trap 'rm -rf "${SIMPLEX_CHAT_TMP}"' EXIT
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error \
  -o "${SIMPLEX_CHAT_TMP}/${SIMPLEX_CHAT_DEB}" \
  "${SIMPLEX_CHAT_RELEASE}/${SIMPLEX_CHAT_DEB}"
printf '%s  %s\n' "${SIMPLEX_CHAT_SHA256}" "${SIMPLEX_CHAT_DEB}" \
  >"${SIMPLEX_CHAT_TMP}/expected.sha256"
(cd "${SIMPLEX_CHAT_TMP}" && sha256sum -c expected.sha256 >/dev/null) || {
  msg_error "SHA256 verification failed for ${SIMPLEX_CHAT_DEB}; refusing to install."
  exit 1
}
msg_ok "Verified ${SIMPLEX_CHAT_DEB} checksum"

msg_info "Installing ${APP:-SimpleX Chat}"
$STD dpkg -i "${SIMPLEX_CHAT_TMP}/${SIMPLEX_CHAT_DEB}"
$STD apt-get install -f -y
rm -rf "${SIMPLEX_CHAT_TMP}"
trap - EXIT
if [[ ! -x /usr/bin/simplex-chat ]]; then
  msg_error "/usr/bin/simplex-chat was not installed by the package; refusing to continue."
  exit 1
fi
msg_ok "Installed ${APP:-SimpleX Chat}"

# Pinned re-download updater used by `update_script` in ct/simplex-chat.sh.
# The ct script passes the current pinned version and both per-asset
# SHA-256 digests as arguments, so a pin bump takes effect on existing
# containers without reinstalling; the values below are only the
# install-time fallback pins (same pins as above) when no arguments are
# given. Keep all three in sync and re-verify against the release asset
# digests before bumping.
cat >/usr/local/bin/simplex-chat-update <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
VERSION="${1:-v7.1.7}"
SHA256_X86_64="${2:-febcf69f281a0a239873084341c61259c775430521c9df998d7aff9e36ea13e9}"
SHA256_AARCH64="${3:-7970c8db0b5d5ad4a304e79ef04957f17feb229c2b769fd5480b40b06afdd54f}"
RELEASE="https://github.com/simplex-chat/simplex-chat/releases/download/${VERSION}"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  DEB_FILE="simplex-chat-ubuntu-22_04-x86_64.deb"
  EXPECTED_SHA256="${SHA256_X86_64}"
  ;;
arm64 | aarch64)
  DEB_FILE="simplex-chat-ubuntu-22_04-aarch64.deb"
  EXPECTED_SHA256="${SHA256_AARCH64}"
  ;;
*)
  printf 'Unsupported architecture: %s\n' "$(uname -m)" >&2
  exit 1
  ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT
printf 'Updating SimpleX Chat to %s...\n' "${VERSION}"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error \
  -o "${TMP_DIR}/${DEB_FILE}" "${RELEASE}/${DEB_FILE}"
printf '%s  %s\n' "${EXPECTED_SHA256}" "${DEB_FILE}" >"${TMP_DIR}/expected.sha256"
(cd "${TMP_DIR}" && sha256sum -c expected.sha256 >/dev/null) || {
  printf 'SHA256 verification failed for %s; refusing to install.\n' "${DEB_FILE}" >&2
  exit 1
}
dpkg -i "${TMP_DIR}/${DEB_FILE}"
apt-get install -f -y
if [ ! -x /usr/bin/simplex-chat ]; then
  printf '/usr/bin/simplex-chat was not installed by the package.\n' >&2
  exit 1
fi
printf 'Updated SimpleX Chat to %s successfully.\n' "${VERSION}"
UPDATEEOF
chmod +x /usr/local/bin/simplex-chat-update

# Optional unattended profile creation. The CLI is interactive on first
# run; with var_simplex_display_name set we create the profile headlessly
# for the login user (root in this container) by running one command via
# -e/--execute with --user-display-name, which creates the databases
# under ~/.simplex without entering the interactive TUI. No --key is
# passed, so the default databases have no database-level encryption
# (message transport encryption is separate). --key sets the key for a
# new database only; it does not encrypt an existing plaintext database.
# To encrypt existing plaintext databases, use the in-app database
# encryption procedure.
# Verified locally: `/usr/bin/simplex-chat --user-display-name NAME
# -e '/_get user'` creates simplex_v1_chat.db + simplex_v1_agent.db and
# prints "Current user: NAME". Left unset by default: first interactive
# `simplex-chat` run prompts for the display name instead.
SIMPLEX_CHAT_DISPLAY_NAME="${var_simplex_display_name:-}"
if [[ -n "$SIMPLEX_CHAT_DISPLAY_NAME" ]]; then
  SIMPLEX_CHAT_DISPLAY_NAME_RE='^[A-Za-z0-9 ._-]+$'
  if ! [[ "$SIMPLEX_CHAT_DISPLAY_NAME" =~ $SIMPLEX_CHAT_DISPLAY_NAME_RE ]]; then
    msg_error "Invalid display name: ${SIMPLEX_CHAT_DISPLAY_NAME}"
    exit 1
  fi
  msg_info "Creating SimpleX profile '${SIMPLEX_CHAT_DISPLAY_NAME}'"
  if ! /usr/bin/simplex-chat --user-display-name "${SIMPLEX_CHAT_DISPLAY_NAME}" -e "/_get user" >/dev/null 2>&1; then
    msg_warn "Profile creation command failed; run simplex-chat interactively to create your profile."
  else
    msg_ok "Created SimpleX profile under ~/.simplex"
  fi
else
  msg_info "Skipping unattended profile creation (set var_simplex_display_name to pre-create one)."
fi

motd_ssh
customize
cleanup_lxc
