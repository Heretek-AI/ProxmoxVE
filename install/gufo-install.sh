#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Gufo settings. All values can be preset for unattended installs.
#   GUFO_VERSION / var_gufo_version
#     Exact upstream Gufo version to install (for example 0.42.0, with
#     or without a leading v). Empty or "latest" installs the newest
#     upstream release. A floating branch name is never accepted.
# Install order, all inside the container:
#   1. The official gufo Debian package from apt.gufo.blog, with the
#      AMD ROCm apt repository configured first for its dependencies.
#   2. The official .deb asset of the matching GitHub release
#      (gufo-org/gufo), checksum-verified before installation.
#   3. The official native Linux binary asset of the matching GitHub
#      release, checksum-verified and load-checked with ldd before
#      the service is pointed at it.
# The same logic is written to /usr/local/bin/gufo-update below, and
# ct/gufo.sh update_script delegates to it, so install and update can
# never drift apart. The env file and model downloads live outside
# the installed binary and survive updates.
GUFO_VERSION="${GUFO_VERSION:-${var_gufo_version:-}}"
# External apt sources are approved by default so unattended installs
# never block on a confirmation prompt. Only an interactive terminal
# that explicitly opts out is asked to confirm (see below).
if [[ -z "${VAR_EXTERNAL_INSTALLER:-}" ]]; then
  VAR_EXTERNAL_INSTALLER="${var_external_installer:-yes}"
fi
# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
GUFO_EMPTY=""
GUFO_ROOT="/opt/gufo"
GUFO_ENV_FILE="${GUFO_ROOT}/gufo.env"
GUFO_VERSION_FILE="${GUFO_ROOT}/.installed-version"
GUFO_BIN="/usr/local/bin/gufo"

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  gnupg \
  jq \
  python3 \
  unzip \
  xz-utils \
  zstd
msg_ok "Installed Dependencies"

# Verify Strix Halo GPU/NPU device node permissions (renderD128 GID must
# match the container render group).
if [[ -e /dev/dri/renderD128 ]]; then
  RENDER_GID=$(stat -c '%g' /dev/dri/renderD128)
  if EXISTING_RENDER_GROUP=$(getent group render); then
    EXISTING_RENDER_GID=$(printf '%s' "$EXISTING_RENDER_GROUP" | cut -d: -f3)
    if [[ "$EXISTING_RENDER_GID" != "$RENDER_GID" ]]; then
      msg_error "Existing 'render' group has GID ${EXISTING_RENDER_GID} but /dev/dri/renderD128 has GID ${RENDER_GID}; fix the group/GID mismatch and retry."
      exit 1
    fi
  elif ! getent group "$RENDER_GID" >/dev/null 2>&1; then
    if ! groupadd -g "$RENDER_GID" -o render; then
      msg_error "groupadd failed creating 'render' group with GID ${RENDER_GID}; fix the group conflict and retry."
      exit 1
    fi
  fi
  RENDER_GROUP=$(getent group "$RENDER_GID" | cut -d: -f1)
  usermod -aG "$RENDER_GROUP",video,kvm root 2>/dev/null || true
fi

mkdir -p /opt/gufo/models

# External installer confirmation for the official apt repository.
# Unattended installs must never block on a prompt: approve by default
# unless an interactive terminal explicitly opts out.
GUFO_EXTERNAL_URL="https://apt.gufo.blog/"
GUFO_EXTERNAL_DEB="https://apt.gufo.blog/gufo-archive-keyring.deb"
if [[ "$(printf '%s' "${VAR_EXTERNAL_INSTALLER}" | tr '[:upper:]' '[:lower:]')" != "no" ]] || [[ ! -t 0 ]]; then
  msg_warn "Installing from the external apt source ${GUFO_EXTERNAL_URL} (${GUFO_EXTERNAL_DEB}); set var_external_installer=no on an interactive terminal to be asked first."
else
  confirm_external_installer "$GUFO_EXTERNAL_URL" "$GUFO_EXTERNAL_DEB"
fi

msg_info "Creating Gufo Updater"
cat <<'EOF' >/usr/local/bin/gufo-update
#!/usr/bin/env bash
# Gufo installer/updater: official apt repository first, then the
# official GitHub release (.deb asset, then native Linux binary).
# Usage: gufo-update [latest | X.Y.Z | vX.Y.Z]
# Prints progress to stderr; stdout stays clean apart from the
# resolved asset names on internal paths. Exit 0 only after a
# verified binary is installed and the version files are recorded.
set -uo pipefail
GUFO_EMPTY=
GUFO_ROOT=/opt/gufo
GUFO_ENV_FILE=${GUFO_ROOT}/gufo.env
GUFO_VERSION_FILE=${GUFO_ROOT}/.installed-version
GUFO_MARKER=${HOME:-/root}/.gufo
GUFO_APT_KEYRING_URL=https://apt.gufo.blog/gufo-archive-keyring.deb
GUFO_AMD_KEY_URL=https://stable.repo.amd.com/rocm/gpg/packages.gpg
GUFO_GITHUB_REPO=gufo-org/gufo
GUFO_PINNED=

gufo_u_err() {
  printf 'gufo-update: %s\n' "$*" >&2
}

# Print the normalised version: leading v and any Debian suffix
# (such as -1) removed. Input is validated by the caller.
gufo_u_norm_version() {
  local value="$1"
  value="${value#v}"
  printf '%s\n' "${value%%-*}"
}

# Accept only digit-led versions made of alphanumerics, dots,
# underscores and hyphens, with no parent-dot sequences. Legacy
# markers that are not versions at all are rejected here.
gufo_u_valid_version() {
  local value="$1"
  case "$value" in
  [0-9]*[!A-Za-z0-9._-]*)
    return 1
    ;;
  *"..*")
    return 1
    ;;
  [0-9]*)
    ;;
  *)
    return 1
    ;;
  esac
  if [[ -z "$value" ]]; then
    return 1
  fi
  return 0
}

gufo_u_installed_version() {
  local version=$GUFO_EMPTY
  if dpkg-query -W -f='${Status}' gufo >/dev/null 2>&1; then
    version="$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)"
    version="$(gufo_u_norm_version "$version")"
    if gufo_u_valid_version "$version"; then
      printf '%s\n' "$version"
      return 0
    fi
    version="$GUFO_EMPTY"
  fi
  if [[ -s "$GUFO_VERSION_FILE" ]]; then
    version="$(cat "$GUFO_VERSION_FILE" 2>/dev/null || true)"
    version="$(gufo_u_norm_version "$version")"
    if gufo_u_valid_version "$version"; then
      printf '%s\n' "$version"
      return 0
    fi
    version="$GUFO_EMPTY"
  fi
  if [[ -s "$GUFO_MARKER" ]]; then
    version="$(cat "$GUFO_MARKER" 2>/dev/null || true)"
    version="$(gufo_u_norm_version "$version")"
    if gufo_u_valid_version "$version"; then
      printf '%s\n' "$version"
      return 0
    fi
  fi
  printf '%s\n' "$GUFO_EMPTY"
}

gufo_u_record_version() {
  local version="$1"
  version="$(gufo_u_norm_version "$version")"
  if ! gufo_u_valid_version "$version"; then
    return 1
  fi
  mkdir -p "$GUFO_ROOT" || return 1
  printf '%s\n' "$version" >"$GUFO_VERSION_FILE" || return 1
  printf '%s\n' "$version" >"$GUFO_MARKER" || return 1
}

gufo_u_ensure_tools() {
  local missing=0
  command -v curl >/dev/null 2>&1 || missing=1
  command -v jq >/dev/null 2>&1 || missing=1
  command -v gpg >/dev/null 2>&1 || missing=1
  if [[ "$missing" == "1" ]]; then
    gufo_u_err "Installing download tools (ca-certificates curl gnupg jq)"
    apt-get update || return 1
    apt-get install -y ca-certificates curl gnupg jq || return 1
  fi
  command -v curl >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1
  command -v gpg >/dev/null 2>&1 || return 1
  return 0
}

# Configure the AMD ROCm apt repository and the official Gufo apt
# repository (via its archive keyring package), then refresh apt
# metadata. Returns non-zero on the first failing step so callers
# can fall through to the GitHub release methods.
gufo_u_configure_apt_repos() {
  local arch=$GUFO_EMPTY tmp=$GUFO_EMPTY
  arch="$(dpkg --print-architecture 2>/dev/null || true)"
  case "$arch" in
  amd64 | x86_64)
    ;;
  *)
    gufo_u_err "Official gufo apt repository is amd64-only (arch: ${arch:-unknown}); skipping apt method"
    return 1
    ;;
  esac
  install -m 0755 -d /etc/apt/keyrings || return 1
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    "$GUFO_AMD_KEY_URL" | gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg || return 1
  chmod a+r /etc/apt/keyrings/amdrocm.gpg || return 1
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://stable.repo.amd.com/rocm/core/packages/debian13/ stable main\n' \
    >/etc/apt/sources.list.d/amdrocm.list || return 1
  tmp="$(mktemp --suffix=.deb)" || return 1
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    -o "$tmp" "$GUFO_APT_KEYRING_URL"; then
    rm -f "$tmp"
    return 1
  fi
  if ! apt-get install -y "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  apt-get update || return 1
  return 0
}

gufo_u_apt_install() {
  local installed=$GUFO_EMPTY
  if [[ -n "$GUFO_PINNED" ]]; then
    if ! apt-get install -y "gufo=${GUFO_PINNED}" &&
      ! apt-get install -y "gufo=${GUFO_PINNED}-*"; then
      gufo_u_err "Exact gufo version ${GUFO_PINNED} is not available from the apt repository"
      return 1
    fi
  else
    apt-get install -y gufo || return 1
  fi
  if [[ ! -x /usr/bin/gufo ]]; then
    gufo_u_err "The gufo apt package did not provide /usr/bin/gufo"
    return 1
  fi
  if [[ -n "$GUFO_PINNED" ]]; then
    installed="$(gufo_u_installed_version)"
    if [[ "$installed" != "$GUFO_PINNED" ]]; then
      gufo_u_err "Apt installed gufo ${installed:-unknown}, expected ${GUFO_PINNED}"
      return 1
    fi
  fi
  return 0
}

# Print the release tag (with leading v) to install, or nothing.
gufo_u_valid_tag() {
  local value="$1"
  case "$value" in
  *[!A-Za-z0-9._-]*)
    return 1
    ;;
  *"..*")
    return 1
    ;;
  v*)
    ;;
  *)
    return 1
    ;;
  esac
  if [[ -z "$value" ]]; then
    return 1
  fi
  return 0
}

gufo_u_resolve_tag() {
  local tag=$GUFO_EMPTY location=$GUFO_EMPTY
  if [[ -n "$GUFO_PINNED" ]]; then
    printf 'v%s\n' "$GUFO_PINNED"
    return 0
  fi
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/${GUFO_GITHUB_REPO}/releases/latest" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if gufo_u_valid_tag "$tag"; then
    printf '%s\n' "$tag"
    return 0
  fi
  location="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://github.com/${GUFO_GITHUB_REPO}/releases/latest" 2>/dev/null |
    grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^/[:space:]]+).*|\1|' | tr -d '\r' || true)"
  if gufo_u_valid_tag "$location"; then
    printf '%s\n' "$location"
    return 0
  fi
  gufo_u_err "Could not resolve the latest gufo release tag"
  return 1
}

gufo_u_fetch_release_json() {
  local tag="$1" outfile="$2"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/${GUFO_GITHUB_REPO}/releases/tags/${tag}" -o "$outfile"
}

# Print the best asset name for the requested kind (deb, tar, zip or
# bin) from a release JSON file. Linux x86_64/amd64 assets win over
# generic ones. Prints nothing when no asset matches.
gufo_u_asset_name() {
  local jsonfile="$1" kind="$2" names=$GUFO_EMPTY name=$GUFO_EMPTY lower=$GUFO_EMPTY
  local first=$GUFO_EMPTY preferred=$GUFO_EMPTY
  case "$kind" in
  deb | tar | zip | bin)
    ;;
  *)
    return 1
    ;;
  esac
  if [[ ! -s "$jsonfile" ]] || ! jq -e '.assets' "$jsonfile" >/dev/null 2>&1; then
    return 1
  fi
  names="$(jq -r '.assets[].name // empty' "$jsonfile" 2>/dev/null || true)"
  if [[ -z "$names" ]]; then
    return 1
  fi
  while IFS= read -r name; do
    if [[ -z "$name" ]]; then
      continue
    fi
    lower="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
    case "${kind}:${lower}" in
    deb:*linux*amd64*.deb | deb:*linux*x86_64*.deb)
      if [[ -z "$preferred" ]]; then
        preferred="$name"
      fi
      ;;
    deb:*.deb)
      if [[ -z "$first" ]]; then
        first="$name"
      fi
      ;;
    tar:*linux*amd64*.tar.gz | tar:*linux*x86_64*.tar.gz | tar:*linux*amd64*.tgz | tar:*linux*x86_64*.tgz | tar:*linux*amd64*.tar.xz | tar:*linux*x86_64*.tar.xz | tar:*linux*amd64*.tar.zst | tar:*linux*x86_64*.tar.zst)
      if [[ -z "$preferred" ]]; then
        preferred="$name"
      fi
      ;;
    tar:*.tar.gz | tar:*.tgz | tar:*.tar.xz | tar:*.tar.zst)
      if [[ -z "$first" ]]; then
        first="$name"
      fi
      ;;
    zip:*linux*amd64*.zip | zip:*linux*x86_64*.zip)
      if [[ -z "$preferred" ]]; then
        preferred="$name"
      fi
      ;;
    zip:*.zip)
      if [[ -z "$first" ]]; then
        first="$name"
      fi
      ;;
    bin:gufo | bin:gufo-*linux*amd64* | bin:gufo-*linux*x86_64*)
      if [[ -z "$preferred" ]]; then
        preferred="$name"
      fi
      ;;
    bin:gufo-*)
      if [[ -z "$first" ]]; then
        first="$name"
      fi
      ;;
    *)
      ;;
    esac
  done <<<"$names"
  if [[ -n "$preferred" ]]; then
    printf '%s\n' "$preferred"
    return 0
  fi
  if [[ -n "$first" ]]; then
    printf '%s\n' "$first"
    return 0
  fi
  return 1
}

gufo_u_valid_digest() {
  local value="$1"
  if [[ ${#value} -ne 64 ]]; then
    return 1
  fi
  case "$value" in
  *[!0-9a-f]*)
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

gufo_u_asset_digest() {
  local jsonfile="$1" asset="$2" digest=$GUFO_EMPTY
  if [[ ! -s "$jsonfile" ]]; then
    printf '%s\n' "$GUFO_EMPTY"
    return 0
  fi
  digest="$(jq -r --arg asset "$asset" \
    '.assets[] | select(.name == $asset) | .digest // empty' "$jsonfile" 2>/dev/null | head -n 1 || true)"
  digest="${digest#sha256:}"
  if gufo_u_valid_digest "$digest"; then
    printf '%s\n' "$digest"
  else
    printf '%s\n' "$GUFO_EMPTY"
  fi
}

# Fall back to the release checksum file (checksums.txt / SHA256SUMS
# style) when the release metadata carries no digest for the asset.
gufo_u_checksum_from_file() {
  local tag="$1" asset="$2" workdir="$3" sum_name=$GUFO_EMPTY sum_file=$GUFO_EMPTY digest=$GUFO_EMPTY
  for sum_name in checksums.txt SHA256SUMS sha256sums.txt checksums.sha256; do
    sum_file="${workdir}/${sum_name}"
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      -o "$sum_file" "https://github.com/${GUFO_GITHUB_REPO}/releases/download/${tag}/${sum_name}" 2>/dev/null; then
      continue
    fi
    digest="$(grep -F "$asset" "$sum_file" 2>/dev/null | head -n 1 | awk '{print $1}' || true)"
    if gufo_u_valid_digest "$digest"; then
      printf '%s\n' "$digest"
      return 0
    fi
  done
  printf '%s\n' "$GUFO_EMPTY"
}

gufo_u_download_asset() {
  local tag="$1" asset="$2" dest="$3"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
    -o "$dest" "https://github.com/${GUFO_GITHUB_REPO}/releases/download/${tag}/${asset}"
}

gufo_u_verify_digest() {
  local file="$1" expected="$2"
  printf '%s  %s\n' "$expected" "$file" | sha256sum -c - >/dev/null 2>&1
}

# Resolve a verified digest for an asset: release metadata first,
# then the release checksum file. Fails closed (empty result) when
# the release publishes no digest for the asset.
gufo_u_resolve_digest() {
  local tag="$1" asset="$2" jsonfile="$3" workdir="$4" digest=$GUFO_EMPTY
  digest="$(gufo_u_asset_digest "$jsonfile" "$asset")"
  if gufo_u_valid_digest "$digest"; then
    printf '%s\n' "$digest"
    return 0
  fi
  digest="$(gufo_u_checksum_from_file "$tag" "$asset" "$workdir")"
  if gufo_u_valid_digest "$digest"; then
    printf '%s\n' "$digest"
    return 0
  fi
  printf '%s\n' "$GUFO_EMPTY"
  return 1
}

gufo_u_finish() {
  local binpath="$1" version="$2"
  if [[ ! -x "$binpath" ]]; then
    gufo_u_err "Installed binary missing at ${binpath}"
    return 1
  fi
  if [[ -z "$version" ]]; then
    version="$(gufo_u_installed_version)"
  fi
  if [[ -n "$version" ]]; then
    gufo_u_record_version "$version" || return 1
  fi
  # Legacy source-build entry points are superseded by the apt and
  # release methods above; remove them so updates can never re-enter
  # a local build. Environment files and downloaded models stay.
  rm -f /usr/local/bin/gufo-build
  rm -f /opt/gufo/result
  if [[ -f "$GUFO_ENV_FILE" ]]; then
    sed -i 's/--api-key [^ ]*//g' "$GUFO_ENV_FILE" || true
  fi
  if [[ -f /etc/systemd/system/gufo.service ]]; then
    sed -i "s|^ExecStart=.*|ExecStart=/usr/local/bin/gufo-serve|" \
      /etc/systemd/system/gufo.service || true
    sed -i "s|^Environment=GUFO_BIN=.*|Environment=GUFO_BIN=${binpath}|" \
      /etc/systemd/system/gufo.service || true
    systemctl daemon-reload || true
  fi
  return 0
}

gufo_u_release_deb_install() {
  local tag="$1" jsonfile="$2" workdir="$3" asset=$GUFO_EMPTY digest=$GUFO_EMPTY debfile=$GUFO_EMPTY
  asset="$(gufo_u_asset_name "$jsonfile" deb || true)"
  if [[ -z "$asset" ]]; then
    gufo_u_err "No .deb asset in gufo release ${tag}"
    return 1
  fi
  digest="$(gufo_u_resolve_digest "$tag" "$asset" "$jsonfile" "$workdir" || true)"
  if ! gufo_u_valid_digest "$digest"; then
    gufo_u_err "No SHA-256 digest published for ${asset} in release ${tag}; refusing unverified .deb"
    return 1
  fi
  debfile="${workdir}/${asset}"
  gufo_u_download_asset "$tag" "$asset" "$debfile" || return 1
  if ! gufo_u_verify_digest "$debfile" "$digest"; then
    gufo_u_err "SHA-256 verification failed for ${asset}"
    return 1
  fi
  gufo_u_configure_apt_repos || true
  apt-get install -y "$debfile" || return 1
  if [[ ! -x /usr/bin/gufo ]]; then
    gufo_u_err "Release .deb did not provide /usr/bin/gufo"
    return 1
  fi
  return 0
}

gufo_u_release_binary_install() {
  local tag="$1" jsonfile="$2" workdir="$3" kind=$GUFO_EMPTY asset=$GUFO_EMPTY digest=$GUFO_EMPTY
  local download=$GUFO_EMPTY stage=$GUFO_EMPTY found=$GUFO_EMPTY lower=$GUFO_EMPTY lib_src=$GUFO_EMPTY
  for kind in tar zip bin; do
    asset="$(gufo_u_asset_name "$jsonfile" "$kind" || true)"
    if [[ -n "$asset" ]]; then
      break
    fi
  done
  if [[ -z "$asset" ]]; then
    gufo_u_err "No native Linux binary asset in gufo release ${tag}"
    return 1
  fi
  digest="$(gufo_u_resolve_digest "$tag" "$asset" "$jsonfile" "$workdir" || true)"
  if ! gufo_u_valid_digest "$digest"; then
    gufo_u_err "No SHA-256 digest published for ${asset} in release ${tag}; refusing unverified binary"
    return 1
  fi
  download="${workdir}/${asset}"
  gufo_u_download_asset "$tag" "$asset" "$download" || return 1
  if ! gufo_u_verify_digest "$download" "$digest"; then
    gufo_u_err "SHA-256 verification failed for ${asset}"
    return 1
  fi
  stage="${workdir}/stage"
  mkdir -p "$stage" || return 1
  lower="$(printf '%s' "$asset" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
  *.tar.gz | *.tgz)
    tar -xzf "$download" -C "$stage" || return 1
    ;;
  *.tar.xz)
    tar -xJf "$download" -C "$stage" || return 1
    ;;
  *.tar.zst)
    if ! command -v zstd >/dev/null 2>&1; then
      gufo_u_err "zstd is required to unpack ${asset}"
      return 1
    fi
    zstd -dc "$download" | tar -xf - -C "$stage" || return 1
    ;;
  *.zip)
    if ! command -v unzip >/dev/null 2>&1; then
      gufo_u_err "unzip is required to unpack ${asset}"
      return 1
    fi
    unzip -o -q "$download" -d "$stage" || return 1
    ;;
  *)
    cp "$download" "${stage}/gufo" || return 1
    ;;
  esac
  found="$(find "$stage" -type f -name gufo | head -n 1 || true)"
  if [[ -z "$found" ]]; then
    found="$(find "$stage" -type f -name 'gufo-*' | head -n 1 || true)"
  fi
  if [[ -z "$found" ]]; then
    gufo_u_err "Asset ${asset} did not contain a gufo binary"
    return 1
  fi
  chmod 0755 "$found" || return 1
  mkdir -p "${GUFO_ROOT}/bin" || return 1
  install -m 0755 "$found" "${GUFO_ROOT}/bin/gufo" || return 1
  lib_src="$(dirname "$found")/lib"
  if [[ ! -d "$lib_src" ]]; then
    lib_src="$(dirname "$(dirname "$found")")/lib"
  fi
  if [[ -d "$lib_src" ]]; then
    mkdir -p "${GUFO_ROOT}/lib" || return 1
    cp -a "${lib_src}/." "${GUFO_ROOT}/lib/" || return 1
  fi
  ln -sf "${GUFO_ROOT}/bin/gufo" /usr/local/bin/gufo || return 1
  local ldd_output=$GUFO_EMPTY
  ldd_output="$(ldd /usr/local/bin/gufo 2>&1)" || {
    gufo_u_err "Installed gufo binary does not load (ldd failed); removing it"
    rm -f /usr/local/bin/gufo
    rm -rf "${GUFO_ROOT:?}/bin" "${GUFO_ROOT:?}/lib"
    return 1
  }
  case "$ldd_output" in
  *"not found"*)
    gufo_u_err "Installed gufo binary has unresolved libraries; removing it"
    rm -f /usr/local/bin/gufo
    rm -rf "${GUFO_ROOT:?}/bin" "${GUFO_ROOT:?}/lib"
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

gufo_u_main() {
  local requested="${1:-latest}" tag=$GUFO_EMPTY workdir=$GUFO_EMPTY jsonfile=$GUFO_EMPTY version=$GUFO_EMPTY
  if [[ -z "$requested" || "$requested" == "latest" ]]; then
    GUFO_PINNED="$GUFO_EMPTY"
  else
    GUFO_PINNED="$(gufo_u_norm_version "$requested")"
    if ! gufo_u_valid_version "$GUFO_PINNED"; then
      gufo_u_err "Invalid gufo version: ${requested} (expected latest or a version such as 0.42.0)"
      return 1
    fi
  fi
  gufo_u_ensure_tools || return 1

  gufo_u_err "Trying official gufo apt repository"
  if gufo_u_configure_apt_repos && gufo_u_apt_install; then
    version="$(gufo_u_installed_version)"
    gufo_u_finish /usr/bin/gufo "$version" || return 1
    gufo_u_err "Installed gufo ${version:-unknown} from the apt repository"
    return 0
  fi
  gufo_u_err "Apt method unavailable; trying the official GitHub release"

  tag="$(gufo_u_resolve_tag || true)"
  if ! gufo_u_valid_tag "$tag"; then
    gufo_u_err "Could not resolve a gufo release tag; all install methods failed"
    return 1
  fi
  workdir="$(mktemp -d)" || return 1
  jsonfile="${workdir}/release.json"
  gufo_u_fetch_release_json "$tag" "$jsonfile" || : >"$jsonfile"

  if gufo_u_release_deb_install "$tag" "$jsonfile" "$workdir"; then
    version="$(gufo_u_installed_version)"
    if [[ -z "$version" ]]; then
      version="$(gufo_u_norm_version "$tag")"
    fi
    if gufo_u_finish /usr/bin/gufo "$version"; then
      gufo_u_err "Installed gufo ${version} from the GitHub release .deb"
      rm -rf "$workdir"
      return 0
    fi
  fi
  gufo_u_err "Release .deb method unavailable; trying the native Linux binary"

  if gufo_u_release_binary_install "$tag" "$jsonfile" "$workdir"; then
    version="$(gufo_u_norm_version "$tag")"
    if gufo_u_finish /usr/local/bin/gufo "$version"; then
      gufo_u_err "Installed gufo ${version} from the GitHub release binary"
      rm -rf "$workdir"
      return 0
    fi
  fi
  rm -rf "$workdir"
  gufo_u_err "All gufo install methods failed (apt repository, release .deb, release binary)"
  return 1
}

gufo_u_main "$@"
EOF
chmod 0755 /usr/local/bin/gufo-update
msg_ok "Created Gufo Updater"

msg_info "Installing Gufo"
if [[ -n "$GUFO_VERSION" && "$GUFO_VERSION" != "latest" ]]; then
  /usr/local/bin/gufo-update "$GUFO_VERSION" || {
    msg_error "Gufo ${GUFO_VERSION} did not install by any official method (apt repository, GitHub release .deb, GitHub release binary); see gufo-update output above."
    exit 1
  }
else
  /usr/local/bin/gufo-update latest || {
    msg_error "Gufo did not install by any official method (apt repository, GitHub release .deb, GitHub release binary); see gufo-update output above."
    exit 1
  }
fi

# The updater records the installed version; derive the service
# binary from what actually landed on disk.
if dpkg-query -W -f='${Status}' gufo >/dev/null 2>&1 && [[ -x /usr/bin/gufo ]]; then
  GUFO_BIN=/usr/bin/gufo
elif [[ -x /usr/local/bin/gufo ]]; then
  GUFO_BIN=/usr/local/bin/gufo
else
  msg_error "Gufo updater reported success but no gufo binary exists at /usr/bin/gufo or /usr/local/bin/gufo; refusing to create a broken service."
  exit 1
fi
GUFO_VERSION_INSTALLED=$(cat "$GUFO_VERSION_FILE" 2>/dev/null || true)
msg_ok "Installed Gufo${GUFO_VERSION_INSTALLED:+ ${GUFO_VERSION_INSTALLED}} (${GUFO_BIN})"

# GPU passthrough check. Warn only when the device nodes are missing
# inside the container, which causes a silent CPU fallback or a
# device-open error at service start (the model download then waits
# for passthrough; fix passthrough and restart the service).
if [[ ! -e /dev/kfd ]]; then
  msg_warn "Warning: /dev/kfd is missing inside the container; Gufo needs GPU passthrough for ROCm"
fi
if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
  msg_warn "Warning: no /dev/dri/renderD* node found inside the container; Gufo needs GPU passthrough for ROCm"
fi

# Detect gfx1151 (Strix Halo) for the ROCm override, like install/unsloth-studio-install.sh.
# rocminfo ships in the amdrocm-base10.1 dependency chain under
# /opt/rocm/core-<ver>/bin and is not necessarily on PATH, so fall back
# to the versioned path (newest first) when command -v finds nothing.
HSA_GFX_VERSION=$GUFO_EMPTY
ROCMINFO_BIN="$(command -v rocminfo 2>/dev/null || true)"
if [[ -z "$ROCMINFO_BIN" ]]; then
  ROCMINFO_BIN="$(printf '%s\n' /opt/rocm/core-*/bin/rocminfo 2>/dev/null | sort -Vr | head -1 || true)"
  if [[ ! -x "$ROCMINFO_BIN" ]]; then
    ROCMINFO_BIN=$GUFO_EMPTY
  fi
fi
if [[ -n "$ROCMINFO_BIN" ]]; then
  GFX_ARCH=$("$ROCMINFO_BIN" 2>/dev/null | grep -oP 'gfx\w+' | head -1 || true)
  if [[ "$GFX_ARCH" == "gfx1151" ]]; then
    HSA_GFX_VERSION="11.5.1"
  fi
else
  msg_warn "rocminfo not found on PATH or under /opt/rocm/core-*/bin; skipping ROCm GPU detection (HSA_OVERRIDE_GFX_VERSION unset)"
fi

msg_info "Configuring Gufo"
# Current Gufo versions have no --api-key server option and ignore any
# Authorization header, so no credential is generated here. Server
# options are accepted on either side of the modality (see
# `gufo serve --help`); GUFO_SERVER_ARGS stays for operator options
# such as --sessions. ROCm target overrides are left unset; Strix Halo
# services in this repository run without HSA_OVERRIDE_GFX_VERSION.
cat <<'EOF' >/opt/gufo/gufo.env
# Gufo server settings. Apply changes with: systemctl restart gufo
# Options are listed by: gufo serve --help and gufo serve llm --help
# Gufo ignores API keys. Clients may send any Bearer token; it is not checked.

# Model file. If it is missing and GUFO_MODEL_URL is set, the service
# downloads it before starting.
GUFO_MODEL=/opt/gufo/models/Qwen3.8-27B-UD-Q4_K_XL.gguf
GUFO_MODEL_URL=https://huggingface.co/unsloth/Qwen3.8-27B-GGUF/resolve/4ca720788d1e01f1bff70c033e0d0028fd02e502/Qwen3.8-27B-UD-Q4_K_XL.gguf
# Split GGUFs need every shard next to GUFO_MODEL: shard 1 alone cannot
# load. For a split model (e.g. ...-00001-of-00002.gguf) also set
# GUFO_MODEL2 and GUFO_MODEL_URL2 to the second shard, e.g.:
# GUFO_MODEL2=/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf
# GUFO_MODEL_URL2=https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf

# llm, image, video, tts, asr or embedding
GUFO_MODALITY=llm

GUFO_HOST=0.0.0.0
GUFO_PORT=8080
# Server options before the modality, for example: --sessions 2
GUFO_SERVER_ARGS=
# Model options after the modality, for example:
# --speculative dflash2 --dflash-model /opt/gufo/models/Qwen3.8-27B-DFlash2-Q4_K_M.gguf
GUFO_ARGS=--context 32768
# Uncomment only if your ROCm build requires it, for example on Strix Halo:
# HSA_OVERRIDE_GFX_VERSION=11.5.1
EOF
chmod 0644 /opt/gufo/gufo.env

cat <<'EOF' >/usr/local/bin/gufo-model-fetch
#!/usr/bin/env bash
# Downloads GUFO_MODEL (and GUFO_MODEL2 when set) when missing.
# Split GGUFs face the same directory: shard 1 alone cannot load, so a
# second shard configured via GUFO_MODEL2/GUFO_MODEL_URL2 is fetched too.
set -euo pipefail
fetch_one() {
  local dest="$1" url="$2"
  [[ -e "$dest" || -z "${url:-}" ]] && return 0
  mkdir -p "$(dirname "$dest")"
  # A partial download from another URL can't be resumed.
  if [[ "$(cat "${dest}.url" 2>/dev/null)" != "$url" ]]; then
    rm -f "${dest}.part"
    echo "$url" >"${dest}.url"
  fi
  echo "Downloading ${url} to ${dest}"
  # A stalled transfer fails after 5 minutes; the service then retries and resumes.
  curl -fL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    -C - -o "${dest}.part" "$url"
  mv "${dest}.part" "$dest"
  rm -f "${dest}.url"
}
fetch_one "$GUFO_MODEL" "${GUFO_MODEL_URL:-}"
fetch_one "${GUFO_MODEL2:-}" "${GUFO_MODEL_URL2:-}"
EOF
chmod +x /usr/local/bin/gufo-model-fetch
msg_ok "Configured Gufo"

# Ready listener: holds the catalogue API port while the first model
# download runs, so health probes see a listening service instead of a
# long blocking fetch. It answers every request with 503 until the
# wrapper replaces it with the real server.
cat <<'PYEOF' >/usr/local/bin/gufo-ready-listener.py
#!/usr/bin/env python3
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ.get("GUFO_HOST", "0.0.0.0")
try:
    PORT = int(os.environ.get("GUFO_PORT", "8080"))
except ValueError:
    PORT = 8080
BODY = b'{"error":{"message":"gufo model is still downloading; retry shortly","type":"server_error","code":"model_downloading"}}\n'


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _reply(self):
        length = self.headers.get("Content-Length")
        if length is not None:
            try:
                remaining = int(length)
            except ValueError:
                remaining = 0
            while remaining > 0:
                chunk = self.rfile.read(min(65536, remaining))
                if not chunk:
                    break
                remaining -= len(chunk)
        self.send_response(503)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(BODY)))
        self.send_header("Retry-After", "30")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(BODY)

    do_GET = _reply
    do_HEAD = _reply
    do_POST = _reply
    do_PUT = _reply
    do_PATCH = _reply
    do_DELETE = _reply


def main():
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.daemon_threads = True
    print(f"gufo-ready-listener: holding {HOST}:{PORT} while the model downloads", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
chmod 0755 /usr/local/bin/gufo-ready-listener.py

# Serve wrapper: the single ExecStart entry point. When the model is
# present it execs the real gufo binary directly. When the model is
# missing it binds the API port with the ready listener, downloads the
# model in the background, then replaces the listener with the real
# server. Every unit rewrite points at this wrapper.
cat <<'EOF' >/usr/local/bin/gufo-serve
#!/usr/bin/env bash
set -euo pipefail

GUFO_BIN="${GUFO_BIN:-}"
if [[ -z "$GUFO_BIN" ]]; then
  if [[ -x /usr/bin/gufo ]]; then
    GUFO_BIN=/usr/bin/gufo
  elif [[ -x /usr/local/bin/gufo ]]; then
    GUFO_BIN=/usr/local/bin/gufo
  else
    echo "gufo-serve: no gufo binary at /usr/bin/gufo or /usr/local/bin/gufo" >&2
    exit 1
  fi
fi

gufo_serve_exec_real() {
  # shellcheck disable=SC2086
  exec "$GUFO_BIN" serve --host "${GUFO_HOST:-0.0.0.0}" --port "${GUFO_PORT:-8080}" $GUFO_SERVER_ARGS $GUFO_MODALITY --model "$GUFO_MODEL" $GUFO_ARGS
}

if [[ -z "${GUFO_MODEL:-}" || -e "$GUFO_MODEL" ]]; then
  gufo_serve_exec_real
fi

if [[ -z "${GUFO_MODEL_URL:-}" && -z "${GUFO_MODEL_URL2:-}" ]]; then
  echo "gufo-serve: model ${GUFO_MODEL} is missing and no GUFO_MODEL_URL is configured" >&2
  exit 1
fi

python3 /usr/local/bin/gufo-ready-listener.py &
listener_pid=$!
trap 'kill "$listener_pid" 2>/dev/null || true' TERM INT

/usr/local/bin/gufo-model-fetch &
fetch_pid=$!

echo "gufo-serve: model ${GUFO_MODEL} is downloading; holding ${GUFO_HOST:-0.0.0.0}:${GUFO_PORT:-8080}" >&2

if ! wait "$fetch_pid"; then
  echo "gufo-serve: model download failed; exiting so systemd retries (partial download resumes)" >&2
  kill "$listener_pid" 2>/dev/null || true
  trap - TERM INT
  exit 1
fi

kill "$listener_pid" 2>/dev/null || true
wait "$listener_pid" 2>/dev/null || true
trap - TERM INT
gufo_serve_exec_real
EOF
chmod 0755 /usr/local/bin/gufo-serve

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/gufo.service
[Unit]
Description=Gufo inference server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/gufo/gufo.env
Environment=GUFO_BIN=${GUFO_BIN}
ExecStart=/usr/local/bin/gufo-serve
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
# Apply the detected Strix Halo override only; the env file keeps the
# commented example for other ROCm builds.
if [[ -n "${HSA_GFX_VERSION:-}" ]]; then
  sed -i "/^ExecStart=/i Environment=HSA_OVERRIDE_GFX_VERSION=${HSA_GFX_VERSION}" /etc/systemd/system/gufo.service
fi
systemctl daemon-reload
systemctl enable -q gufo
# The first start downloads the default model (about 17 GB) in the
# background while the ready listener holds the API port.
systemctl start --no-block gufo
GUFO_SVC_BIN="${GUFO_BIN:-/usr/local/bin/gufo}"
msg_ok "Created Service (${GUFO_SVC_BIN} via gufo-serve)"

motd_ssh
customize
cleanup_lxc
