#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tarampampam/error-pages

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (misc/build.func fetches misc/install.func and exports its
# contents), like every other install/*-install.sh.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# error-pages settings. All values can be preset for unattended installs.
#   ERROR_PAGES_VERSION  Upstream release tag or "latest" (default:
#                        latest, resolved from the official
#                        tarampampam/error-pages GitHub releases; a
#                        leading "v" is optional when pinning)
#   ERROR_PAGES_ADDR     Listen address written to the env file (default:
#                        var_error_pages_addr from the ct script, else
#                        127.0.0.1. It must be an IP literal: upstream
#                        validates the address and rejects host names)
#   ERROR_PAGES_PORT     Listen port (default: var_error_pages_port from
#                        the ct script, else 18043)
# error-pages (tarampampam/error-pages) is a tiny zero-dependency Go HTTP
# server plus a static-page generator. Both binaries come from the same
# upstream module; every built-in template is embedded in the binary, so
# there is no database, no config file and no server-side state to seed.
# The service is a plain-HTTP *backend*: it binds loopback and an
# operator's TLS reverse proxy fronts it (a catch-all route or its
# error_page target). Upstream's default response mode answers HTTP 200
# with the rendered error body so an intercepting proxy can substitute
# only the body; SEND_SAME_HTTP_CODE=true makes it return the rendered
# status code itself when it is the direct backend.
#
# Upstream publishes Docker images; when a release carries a usable
# Linux binary asset for this host architecture it is downloaded and
# checksum-verified against the digest published with the release.
# Otherwise the binaries are built natively inside the container from
# the official release source tarball with the Go toolchain (installed
# from go.dev when missing or older than go.mod requires). Either way
# the result is a native Linux build installed directly in the LXC:
# /opt/error-pages/versions/<tag>-<arch>/bin/{error-pages,error-pages-builder}
# with /opt/error-pages/current pointing at the active release and
# /opt/error-pages/.previous at the outgoing one for roll-back.
ERROR_PAGES_VERSION="${ERROR_PAGES_VERSION:-latest}"
ERROR_PAGES_ADDR="${ERROR_PAGES_ADDR:-${var_error_pages_addr:-127.0.0.1}}"
ERROR_PAGES_PORT="${ERROR_PAGES_PORT:-${var_error_pages_port:-18043}}"
ERROR_PAGES_UPSTREAM_REPO="tarampampam/error-pages"
# Stable paths outside the versioned release directory. An update swaps
# /opt/error-pages/current, so anything an operator edits must live
# beside it, never under versions/<tag>-<arch>/.
ERROR_PAGES_DIR="/opt/error-pages"
ERROR_PAGES_RELEASES_DIR="${ERROR_PAGES_DIR}/versions"
ERROR_PAGES_CURRENT_LINK="${ERROR_PAGES_DIR}/current"
ERROR_PAGES_PREVIOUS_LINK="${ERROR_PAGES_DIR}/.previous"
ERROR_PAGES_VERSION_FILE="${ERROR_PAGES_DIR}/.installed_version"
ERROR_PAGES_ENV_FILE="${ERROR_PAGES_DIR}/error-pages.env"
ERROR_PAGES_TEMPLATE_DIR="${ERROR_PAGES_DIR}/templates"
ERROR_PAGES_STATIC_DIR="${ERROR_PAGES_DIR}/static"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Upstream parses the listen address with net.ParseIP, so accept only an
# IPv4 dotted quad or an IPv6 literal (hex digits, colons, dots).
case "$ERROR_PAGES_ADDR" in
'' | *[!0-9A-Fa-f:.]*)
  msg_error "Invalid ERROR_PAGES_ADDR value: $ERROR_PAGES_ADDR (expected an IP literal such as 127.0.0.1; upstream rejects host names)"
  exit 1
  ;;
*)
  # An IP-literal-shaped value passes; upstream validates it again at start.
  ;;
esac
case "$ERROR_PAGES_PORT" in
'' | *[!0-9]*)
  msg_error "Invalid ERROR_PAGES_PORT value: $ERROR_PAGES_PORT"
  exit 1
  ;;
*)
  # All-digit port; the range check below applies.
  ;;
esac
if ((ERROR_PAGES_PORT < 1 || ERROR_PAGES_PORT > 65535)); then
  msg_error "ERROR_PAGES_PORT out of range (1-65535): $ERROR_PAGES_PORT"
  exit 1
fi
if [[ "$ERROR_PAGES_VERSION" != "latest" ]] &&
  [[ ! "$ERROR_PAGES_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ || "$ERROR_PAGES_VERSION" == *".."* ]]; then
  msg_error "Invalid ERROR_PAGES_VERSION value: $ERROR_PAGES_VERSION (expected latest or a release tag such as v4.2.8)"
  exit 1
fi

# Read one KEY from the per-service env file without printing it.
# Callers pass only the fixed key names below.
error_pages_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ERROR_PAGES_ENV_FILE" 2>/dev/null | tail -n 1
}

# HTTP_ADDR/HTTP_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
error_pages_env_addr() {
  local addr=""
  if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
    addr="$(error_pages_env_value HTTP_ADDR)"
  fi
  case "$addr" in
  '' | *[!0-9A-Fa-f:.]*)
    addr="$ERROR_PAGES_ADDR"
    ;;
  *)
    # IP-literal-shaped value passes through unchanged.
    ;;
  esac
  printf '%s\n' "$addr"
}

error_pages_env_port() {
  local port=""
  if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
    port="$(error_pages_env_value HTTP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$ERROR_PAGES_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ERROR_PAGES_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
error_pages_probe_host() {
  local addr="$1"
  case "$addr" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$addr"
    ;;
  esac
}

# Bounded health probe: GET /healthz answers HTTP 200 with the body "OK"
# once the server is serving (the check upstream's own test asserts), so
# the probe checks both the status and the body instead of assuming a
# bare 200. GET / deliberately renders the 404 error page, so / is never
# the probe here, and nothing pretends it returned 200.
error_pages_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == "OK" ]]
}

error_pages_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(error_pages_probe_host "$(error_pages_env_addr)")"
  port="$(error_pages_env_port)"
  probe_url="http://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if error_pages_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Resolve a requested version ("latest" or a tag, "v" optional) to a
# validated upstream release tag such as v4.2.8. Prints the tag.
error_pages_resolve_tag() {
  local requested="${1:-latest}" tag=""
  if [[ "$requested" == "latest" ]]; then
    tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
      "https://api.github.com/repos/${ERROR_PAGES_UPSTREAM_REPO}/releases/latest" |
      jq -r '.tag_name // empty')" || return 1
  else
    tag="$requested"
    [[ "$tag" == v* ]] || tag="v${tag}"
  fi
  if [[ -z "$tag" || ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ || "$tag" == *".."* ]]; then
    msg_error "Invalid or unresolved error-pages release tag: ${requested}"
    return 1
  fi
  printf '%s\n' "$tag"
}

# GOARCH token for this host (also the token used in upstream Linux
# asset names and go.dev toolchain tarballs).
error_pages_go_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) printf '%s\n' "amd64" ;;
  aarch64 | arm64) printf '%s\n' "arm64" ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    return 1
    ;;
  esac
}

# True when version $1 is at least version $2 (dotted numerics).
error_pages_version_ge() {
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" == "$2" ]]
}

# Ensure a Go toolchain new enough for the go.mod in $1 is on PATH.
# Installs the go.mod floor version from go.dev when go is missing or
# too old, verifying the published SHA-256 sidecar when it is offered.
error_pages_ensure_go() {
  local src_dir="$1" need="" need_ver="" arch="" cur="" tmpdir=""
  [[ -f "${src_dir}/go.mod" ]] || {
    msg_error "No go.mod found in ${src_dir}; cannot determine the required Go version"
    return 1
  }
  need="$(awk '$1 == "go" { print $2; exit }' "${src_dir}/go.mod")"
  [[ -n "$need" ]] || need="1.22"
  # Numeric prefix only ("1.23rc1" -> "1.23"); pad "X.Y" to "X.Y.0" so
  # the go.dev tarball name resolves.
  need_ver="${need%%[a-zA-Z]*}"
  case "$need_ver" in
  *.*.*) ;;
  *.*) need_ver="${need_ver}.0" ;;
  *) need_ver="${need_ver}.0.0" ;;
  esac
  arch="$(error_pages_go_arch)" || return 1
  export PATH="/usr/local/go/bin:${PATH}"
  if command -v go >/dev/null 2>&1; then
    cur="$(go version | awk '{print $3}' | sed 's/^go//')"
  fi
  if [[ -n "$cur" ]] && error_pages_version_ge "$cur" "$need_ver"; then
    return 0
  fi
  msg_info "Installing Go ${need_ver} from go.dev (have: ${cur:-none})"
  tmpdir="$(mktemp -d)" || return 1
  (
    trap 'rm -rf "$tmpdir"' EXIT
    curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 900 \
      -o "${tmpdir}/go.tar.gz" "https://go.dev/dl/go${need_ver}.linux-${arch}.tar.gz" || exit 1
    if curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
      -o "${tmpdir}/go.tar.gz.sha256" "https://go.dev/dl/go${need_ver}.linux-${arch}.tar.gz.sha256" 2>/dev/null; then
      expected="$(awk '{print $1; exit}' "${tmpdir}/go.tar.gz.sha256")"
      if [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        printf '%s  %s\n' "$expected" "${tmpdir}/go.tar.gz" | sha256sum -c --quiet - || {
          msg_error "SHA-256 mismatch for the Go ${need_ver} tarball; refusing to install"
          exit 1
        }
        msg_ok "Verified the Go ${need_ver} tarball"
      else
        msg_info "Note: go.dev SHA-256 sidecar for Go ${need_ver} was not in the expected format; continuing over HTTPS"
      fi
    else
      msg_info "Note: no SHA-256 sidecar offered by go.dev for Go ${need_ver}; continuing over HTTPS"
    fi
    rm -rf /usr/local/go
    tar -xzf "${tmpdir}/go.tar.gz" -C /usr/local || exit 1
    export PATH="/usr/local/go/bin:${PATH}"
    command -v go >/dev/null 2>&1 || exit 1
  ) || return 1
  msg_ok "Installed Go $(go version | awk '{print $3}')"
}

# Try to install both binaries from the official GitHub release asset
# for <tag> into $2 (a bin directory). Returns 0 on success, 2 when the
# release carries no usable Linux asset for this architecture (the
# caller then builds from the official source tarball instead). The
# asset is verified against the SHA-256 digest published with the
# release (per-asset digest, else the SHA256SUMS asset) whenever one
# is offered; a mismatch is a hard failure of this path, never a
# silent install of the mismatched file.
error_pages_try_release_asset() {
  local tag="$1" dest_bin="$2" arch="" arch_alt="" release_json="" asset_name="" asset_url="" digest="" expected="" tmpdir=""
  command -v jq >/dev/null 2>&1 || {
    msg_info "jq not found; skipping the release-asset path"
    return 2
  }
  arch="$(error_pages_go_arch)" || return 2
  case "$arch" in
  amd64) arch_alt="x86_64" ;;
  arm64) arch_alt="aarch64" ;;
  esac
  release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/${ERROR_PAGES_UPSTREAM_REPO}/releases/tags/${tag}")" || return 2
  asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch" --arg alt "$arch_alt" '
    (.assets // [])
    | map(select(.name | test("error-pages"; "i")))
    | map(select(.name | test("linux"; "i")))
    | map(select((.name | test($arch)) or (.name | test($alt))))
    | map(select((.name | test("sha256|checksum|\\.sig$"; "i")) | not))
    | .[0].name // empty')" || return 2
  [[ -n "$asset_name" ]] || return 2
  asset_url="$(printf '%s' "$release_json" | jq -r --arg name "$asset_name" \
    '(.assets // [])[] | select(.name == $name) | (.browser_download_url // empty)' | head -n 1)"
  [[ -n "$asset_url" ]] || return 2
  digest="$(printf '%s' "$release_json" | jq -r --arg name "$asset_name" \
    '(.assets // [])[] | select(.name == $name) | (.digest // "")' | head -n 1)"
  expected="${digest#sha256:}"

  tmpdir="$(mktemp -d)" || return 2
  (
    trap 'rm -rf "$tmpdir"' EXIT
    mkdir -p "${tmpdir}/extract" "$dest_bin" || exit 1
    msg_info "Downloading upstream release asset ${asset_name}"
    curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 900 \
      -o "${tmpdir}/${asset_name}" "$asset_url" || exit 1

    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
      # Fall back to a SHA256SUMS-style asset published with the release.
      sums_name="$(printf '%s' "$release_json" | jq -r \
        '[(.assets // [])[].name | select(test("sha256|checksum"; "i"))] | .[0] // empty')"
      if [[ -n "$sums_name" ]]; then
        sums_url="$(printf '%s' "$release_json" | jq -r --arg name "$sums_name" \
          '(.assets // [])[] | select(.name == $name) | (.browser_download_url // empty)' | head -n 1)"
        if [[ -n "$sums_url" ]] && curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 \
          --connect-timeout 30 --max-time 120 -o "${tmpdir}/${sums_name}" "$sums_url"; then
          expected="$(grep -E "  ${asset_name}\$" "${tmpdir}/${sums_name}" 2>/dev/null | awk '{print $1; exit}')"
        fi
      fi
    fi
    if [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
      printf '%s  %s\n' "$expected" "${tmpdir}/${asset_name}" | sha256sum -c --quiet - || {
        msg_error "SHA-256 mismatch for ${asset_name}; refusing to use the release asset"
        exit 1
      }
      msg_ok "Verified ${asset_name}"
    else
      msg_info "Note: upstream published no digest for ${asset_name}; continuing over HTTPS only"
    fi

    case "$asset_name" in
    *.tar.gz | *.tgz)
      tar -xzf "${tmpdir}/${asset_name}" -C "${tmpdir}/extract" || exit 1
      ;;
    *.tar)
      tar -xf "${tmpdir}/${asset_name}" -C "${tmpdir}/extract" || exit 1
      ;;
    *.*)
      # Unsupported archive flavour (zip, xz, ...): let the caller fall
      # back to building from the source tarball.
      msg_info "Release asset ${asset_name} is not a tar archive; falling back to a source build"
      exit 2
      ;;
    *)
      # Bare binary asset.
      cp "${tmpdir}/${asset_name}" "${tmpdir}/extract/error-pages" || exit 1
      ;;
    esac

    server_bin="$(find "${tmpdir}/extract" -type f -name 'error-pages' | head -n 1)"
    builder_bin="$(find "${tmpdir}/extract" -type f \( -name 'error-pages-builder' -o -name 'error-pages_builder' \) | head -n 1)"
    [[ -n "$server_bin" && -n "$builder_bin" ]] || {
      msg_info "Release asset ${asset_name} does not carry both binaries; falling back to a source build"
      exit 2
    }
    install -m 0755 "$server_bin" "${dest_bin}/error-pages" || exit 1
    install -m 0755 "$builder_bin" "${dest_bin}/error-pages-builder" || exit 1
    msg_ok "Installed both binaries from ${asset_name}"
  )
  local rc=$?
  [[ $rc -eq 0 ]] && return 0
  # Any failure on this path (including a digest mismatch, already
  # reported above) falls back to the source build; the mismatched or
  # incomplete asset is never used.
  [[ $rc -eq 2 ]] && return 2
  msg_error "Release-asset path for ${tag} failed (rc=${rc}); falling back to a source build"
  return 2
}

# Directories under $1 that contain a `package main` Go file, one per
# line, sorted. Test files are ignored by the grep (none carry a main
# package declaration in upstream layouts of interest).
error_pages_main_dirs() {
  local src_dir="$1" file=""
  grep -rl --include='*.go' -E '^package main' "$src_dir" 2>/dev/null |
    while IFS= read -r file; do
      dirname "$file"
    done | sort -u
}

# Print the go build package path for directory $2 relative to $1.
error_pages_package_for() {
  local src_dir="$1" dir="$2"
  if [[ "$dir" == "$src_dir" ]]; then
    printf '.\n'
  else
    printf './%s\n' "${dir#"$src_dir"/}"
  fi
}

# Absolute directory for a package path produced above, relative to $1.
error_pages_dir_for_package() {
  local src_dir="$1" pkg="$2"
  if [[ "$pkg" == "." ]]; then
    printf '%s\n' "$src_dir"
  else
    printf '%s/%s\n' "$src_dir" "${pkg#./}"
  fi
}

# Locate the server's main package in the extracted source tree.
# Conventional locations win; otherwise the main package that reads
# HTTP_ADDR is the server (upstream validates that setting at start).
# The source-root candidate must hold a package-main file directly in
# it: a recursive grep from the root would otherwise match mains in
# subdirectories and shadow the HTTP_ADDR heuristic below.
error_pages_dir_is_main() {
  local dir="$1" file=""
  for file in "$dir"/*.go; do
    [[ -f "$file" ]] || continue
    if grep -qE '^package main' "$file" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

error_pages_server_package() {
  local src_dir="$1" dir="" found=""
  for dir in "${src_dir}/cmd/error-pages" "${src_dir}/cmd/server" "$src_dir"; do
    [[ -d "$dir" ]] || continue
    if [[ "$dir" == "$src_dir" ]]; then
      error_pages_dir_is_main "$dir" || continue
    elif grep -rq --include='*.go' -E '^package main' "$dir" 2>/dev/null; then
      :
    else
      continue
    fi
    found="$dir"
    break
  done
  if [[ -z "$found" ]]; then
    while IFS= read -r dir; do
      [[ -n "$dir" ]] || continue
      if grep -rq --include='*.go' 'HTTP_ADDR' "$dir" 2>/dev/null; then
        found="$dir"
        break
      fi
    done < <(error_pages_main_dirs "$src_dir")
  fi
  [[ -n "$found" ]] || {
    msg_error "Could not locate the error-pages server main package in ${src_dir} (main packages found: $(error_pages_main_dirs "$src_dir" | tr '\n' ' '))"
    return 1
  }
  error_pages_package_for "$src_dir" "$found"
}

# Locate the static-page builder's main package in the extracted
# source tree. Prints its package path, or __SAME_AS_SERVER__ when
# upstream ships a single multi-call binary whose server main also
# implements the builder mode (detected via its flag handling) — the
# caller then copies the server binary. Server package is $2.
error_pages_builder_package() {
  local src_dir="$1" server_pkg="$2" dir="" found="" server_dir="" others=""
  server_dir="$(error_pages_dir_for_package "$src_dir" "$server_pkg")"
  for dir in "${src_dir}/cmd/error-pages-builder" "${src_dir}/cmd/builder" "${src_dir}/builder" "${src_dir}/cmd/error-pages-static"; do
    [[ -d "$dir" && "$dir" != "$server_dir" ]] || continue
    if grep -rq --include='*.go' -E '^package main' "$dir" 2>/dev/null; then
      found="$dir"
      break
    fi
  done
  if [[ -z "$found" ]]; then
    while IFS= read -r dir; do
      [[ -n "$dir" && "$dir" != "$server_dir" ]] || continue
      if grep -rqi --include='*.go' 'builder' "$dir" 2>/dev/null ||
        grep -rq --include='*.go' '"out"' "$dir" 2>/dev/null; then
        found="$dir"
        break
      fi
    done < <(error_pages_main_dirs "$src_dir")
  fi
  if [[ -z "$found" ]]; then
    others="$(error_pages_main_dirs "$src_dir" | grep -vxF "$server_dir" || true)"
    if [[ -n "$others" && "$(printf '%s\n' "$others" | grep -c .)" -eq 1 ]]; then
      found="$others"
    fi
  fi
  if [[ -n "$found" ]]; then
    error_pages_package_for "$src_dir" "$found"
    return 0
  fi
  # Single-main layout: builder mode inside the server binary?
  if grep -rq --include='*.go' -E 'flag\.(String|Bool|Int)\("(out|builder)"' "$server_dir" 2>/dev/null ||
    grep -rqi --include='*.go' 'error-pages-builder' "$server_dir" 2>/dev/null; then
    printf '%s\n' "__SAME_AS_SERVER__"
    return 0
  fi
  msg_error "Could not locate the error-pages-builder main package in ${src_dir} (main packages found: $(error_pages_main_dirs "$src_dir" | tr '\n' ' '))"
  return 1
}

# Build both binaries natively from the official source tarball for
# <tag> into $2 (a bin directory). The running service is never
# touched here: outputs land in the caller's staging directory and
# are activated only after both binaries exist and are executable.
error_pages_build_from_source() {
  local tag="$1" dest_bin="$2" tmpdir=""
  mkdir -p "$dest_bin" || return 1
  tmpdir="$(mktemp -d)" || return 1
  (
    trap 'rm -rf "$tmpdir"' EXIT
    mkdir -p "${tmpdir}/src" "${tmpdir}/home" || exit 1
    msg_info "Downloading the official source tarball for ${tag}"
    curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 900 \
      -o "${tmpdir}/src.tar.gz" \
      "https://github.com/${ERROR_PAGES_UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz" || exit 1
    tar --no-same-owner --strip-components=1 -xzf "${tmpdir}/src.tar.gz" -C "${tmpdir}/src" || exit 1
    [[ -f "${tmpdir}/src/go.mod" ]] || {
      msg_error "Unexpected source tarball layout for ${tag}: no top-level go.mod"
      exit 1
    }
    error_pages_ensure_go "${tmpdir}/src" || exit 1
    server_pkg="$(error_pages_server_package "${tmpdir}/src")" || exit 1
    builder_pkg="$(error_pages_builder_package "${tmpdir}/src" "$server_pkg")" || exit 1
    msg_info "Building error-pages ${tag} natively (server: ${server_pkg}, builder: ${builder_pkg})"
    (
      export HOME="${tmpdir}/home"
      export CGO_ENABLED=0
      export GOTOOLCHAIN=local
      cd "${tmpdir}/src" || exit 1
      go build -trimpath -ldflags "-s -w" -o "${dest_bin}/error-pages" "$server_pkg" || exit 1
      if [[ "$builder_pkg" == "__SAME_AS_SERVER__" ]]; then
        cp "${dest_bin}/error-pages" "${dest_bin}/error-pages-builder" || exit 1
      else
        go build -trimpath -ldflags "-s -w" -o "${dest_bin}/error-pages-builder" "$builder_pkg" || exit 1
      fi
    ) || exit 1
    chmod 0755 "${dest_bin}/error-pages" "${dest_bin}/error-pages-builder" || exit 1
    [[ -x "${dest_bin}/error-pages" && -x "${dest_bin}/error-pages-builder" ]] || {
      msg_error "Native build for ${tag} did not produce both executable binaries"
      exit 1
    }
    msg_ok "Built error-pages ${tag} natively"
  )
}

# Point /usr/local/bin at the currently active release binaries.
error_pages_link_current() {
  [[ -x "${ERROR_PAGES_CURRENT_LINK}/bin/error-pages" ]] || {
    msg_error "Active release ${ERROR_PAGES_CURRENT_LINK} has no executable bin/error-pages"
    return 1
  }
  ln -sf "${ERROR_PAGES_CURRENT_LINK}/bin/error-pages" /usr/local/bin/error-pages || return 1
  ln -sf "${ERROR_PAGES_CURRENT_LINK}/bin/error-pages-builder" /usr/local/bin/error-pages-builder || return 1
}

# Install release <tag>: stage a checksum-verified release asset when
# upstream publishes one, otherwise a native Go build, then activate
# it by re-pointing current (the outgoing release becomes .previous
# for roll-back). Nothing is activated on failure.
error_pages_install_release() {
  local tag="$1" arch="" staging="" release_dir="" old_target=""
  arch="$(error_pages_go_arch)" || return 1
  mkdir -p "$ERROR_PAGES_RELEASES_DIR" || return 1
  staging="${ERROR_PAGES_RELEASES_DIR}/.${tag}-${arch}.staging.$$"
  release_dir="${ERROR_PAGES_RELEASES_DIR}/${tag}-${arch}"
  rm -rf "$staging"
  mkdir -p "${staging}/bin" || return 1
  if error_pages_try_release_asset "$tag" "${staging}/bin"; then
    msg_info "Staged ${tag} from the official upstream release asset"
  else
    msg_info "No usable upstream Linux release asset for ${tag} (${arch}); building natively from the official source tarball"
    if ! error_pages_build_from_source "$tag" "${staging}/bin"; then
      rm -rf "$staging"
      msg_error "Native build of error-pages ${tag} failed (nothing was activated)"
      return 1
    fi
  fi
  if [[ ! -x "${staging}/bin/error-pages" || ! -x "${staging}/bin/error-pages-builder" ]]; then
    rm -rf "$staging"
    msg_error "Staged ${tag} is missing executable binaries; refusing to activate"
    return 1
  fi
  old_target="$(readlink "$ERROR_PAGES_CURRENT_LINK" 2>/dev/null || true)"
  rm -rf "$release_dir"
  mv "$staging" "$release_dir" || return 1
  if [[ -n "$old_target" && "$old_target" != "$release_dir" && -d "$old_target" ]]; then
    ln -sfn "$old_target" "$ERROR_PAGES_PREVIOUS_LINK" || true
  fi
  ln -sfn "$release_dir" "$ERROR_PAGES_CURRENT_LINK" || return 1
  error_pages_link_current || return 1
  msg_ok "Activated error-pages ${tag} (${release_dir})"
}

# Re-point current at the previous release (and remember the failed
# one as the new previous, so a repeated roll-back toggles back).
error_pages_rollback() {
  local prev="" failed=""
  prev="$(readlink -f "$ERROR_PAGES_PREVIOUS_LINK" 2>/dev/null || true)"
  if [[ -z "$prev" || ! -x "${prev}/bin/error-pages" ]]; then
    msg_error "No previous error-pages release to roll back to (${ERROR_PAGES_PREVIOUS_LINK})"
    return 1
  fi
  failed="$(readlink -f "$ERROR_PAGES_CURRENT_LINK" 2>/dev/null || true)"
  ln -sfn "$prev" "$ERROR_PAGES_CURRENT_LINK" || return 1
  if [[ -n "$failed" && "$failed" != "$prev" ]]; then
    ln -sfn "$failed" "$ERROR_PAGES_PREVIOUS_LINK" || true
  fi
  error_pages_link_current || return 1
  msg_ok "Rolled back to ${prev}"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gzip \
  jq \
  tar
msg_ok "Installed Dependencies"

msg_info "Resolving the error-pages release"
ERROR_PAGES_TAG="$(error_pages_resolve_tag "$ERROR_PAGES_VERSION")" || {
  msg_error "Could not resolve the error-pages release for version: ${ERROR_PAGES_VERSION}"
  exit 1
}
msg_ok "Resolved error-pages ${ERROR_PAGES_TAG}"

msg_info "Installing Error Pages ${ERROR_PAGES_TAG}"
if ! error_pages_install_release "$ERROR_PAGES_TAG"; then
  msg_error "Installation of error-pages ${ERROR_PAGES_TAG} failed (nothing was activated)."
  exit 1
fi
msg_ok "Installed Error Pages ${ERROR_PAGES_TAG} ($(error-pages --version 2>/dev/null || printf 'version probe failed'))"

# /usr/bin/update (via ct/error-pages.sh update_script) calls this: it
# re-resolves the target release, stages a verified release asset or
# a native build BEFORE restarting the service, swaps current, then
# gates on the /healthz probe with automatic roll-back to the
# previous release. The env file, custom templates and generated
# static pages live outside the versioned release directory and are
# never touched.
msg_info "Creating the Error Pages updater"
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { printf '==> %s\n' "$*"; }
msg_ok() { printf 'OK: %s\n' "$*"; }
msg_error() { printf 'ERROR: %s\n' "$*" >&2; }
ERROR_PAGES_UPSTREAM_REPO="tarampampam/error-pages"
ERROR_PAGES_DIR="/opt/error-pages"
ERROR_PAGES_RELEASES_DIR="${ERROR_PAGES_DIR}/versions"
ERROR_PAGES_CURRENT_LINK="${ERROR_PAGES_DIR}/current"
ERROR_PAGES_PREVIOUS_LINK="${ERROR_PAGES_DIR}/.previous"
ERROR_PAGES_VERSION_FILE="${ERROR_PAGES_DIR}/.installed_version"
ERROR_PAGES_ENV_FILE="${ERROR_PAGES_DIR}/error-pages.env"
ERROR_PAGES_TEMPLATE_DIR="${ERROR_PAGES_DIR}/templates"
ERROR_PAGES_STATIC_DIR="${ERROR_PAGES_DIR}/static"
ERROR_PAGES_ADDR="${ERROR_PAGES_ADDR:-127.0.0.1}"
ERROR_PAGES_PORT="${ERROR_PAGES_PORT:-18043}"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
HDR
  declare -f error_pages_env_value error_pages_env_addr error_pages_env_port \
    error_pages_probe_host error_pages_health_once error_pages_wait_for_health \
    error_pages_resolve_tag error_pages_go_arch error_pages_version_ge \
    error_pages_ensure_go error_pages_try_release_asset error_pages_main_dirs \
    error_pages_package_for error_pages_dir_for_package error_pages_dir_is_main \
    error_pages_server_package error_pages_builder_package \
    error_pages_build_from_source error_pages_link_current \
    error_pages_install_release error_pages_rollback
  cat <<'MAIN'
REQUESTED="${1:-${ERROR_PAGES_VERSION:-latest}}"
TARGET_TAG="$(error_pages_resolve_tag "$REQUESTED")" || {
  msg_error "Could not resolve the error-pages release for version: ${REQUESTED}"
  exit 1
}
INSTALLED_TAG=""
if [[ -s "$ERROR_PAGES_VERSION_FILE" ]]; then
  INSTALLED_TAG="$(<"$ERROR_PAGES_VERSION_FILE")"
fi
if [[ "$INSTALLED_TAG" == "$TARGET_TAG" ]]; then
  echo "error-pages ${TARGET_TAG} is already installed; nothing to do"
  exit 0
fi
echo "Updating error-pages -> ${TARGET_TAG}"
# Stage (verified asset or native build) and swap current before the
# restart: a failed download, checksum, or build leaves the running
# version untouched.
error_pages_install_release "$TARGET_TAG"
systemctl restart error-pages || true
if ! error_pages_wait_for_health; then
  msg_error "error-pages did not pass the /healthz probe on ${TARGET_TAG}; rolling back"
  if error_pages_rollback; then
    systemctl restart error-pages || true
    if error_pages_wait_for_health; then
      msg_error "Rolled back to the previous error-pages version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check: journalctl -u error-pages"
    fi
  else
    msg_error "Rollback failed; check: journalctl -u error-pages"
  fi
  exit 1
fi
printf '%s\n' "$TARGET_TAG" >"$ERROR_PAGES_VERSION_FILE"
echo "error-pages ${TARGET_TAG} installed"
MAIN
} >/usr/local/bin/error-pages-update
chmod +x /usr/local/bin/error-pages-update
bash -n /usr/local/bin/error-pages-update || {
  msg_error "Generated updater /usr/local/bin/error-pages-update failed its syntax check"
  exit 1
}
msg_ok "Created the Error Pages updater"

msg_info "Creating operator directories"
# Custom templates and generated static pages live beside the current
# symlink, never inside the versioned release directory: an update
# swaps current and would otherwise discard operator edits.
mkdir -p "$ERROR_PAGES_TEMPLATE_DIR" "$ERROR_PAGES_STATIC_DIR"
chmod 755 "$ERROR_PAGES_TEMPLATE_DIR" "$ERROR_PAGES_STATIC_DIR"
msg_ok "Created ${ERROR_PAGES_TEMPLATE_DIR} and ${ERROR_PAGES_STATIC_DIR}"

msg_info "Seeding Error Pages service environment"
if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
  # Preserve operator edits across reinstalls; the file holds bind and
  # behaviour settings, no secrets, so there is nothing to regenerate.
  msg_info "Existing ${ERROR_PAGES_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# error-pages service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart error-pages\n'
      printf '# Upstream default bind is 0.0.0.0:8080; loopback port 18043 here.\n'
      printf 'HTTP_ADDR=%s\n' "$ERROR_PAGES_ADDR"
      printf 'HTTP_PORT=%s\n' "$ERROR_PAGES_PORT"
      printf '# Behaviour, all optional (uncomment one KEY=value per line):\n'
      printf '# DEFAULT_ERROR_PAGE=404\n'
      printf '# TEMPLATE_NAME=app-down\n'
      printf '# ROTATION_MODE=disabled\n'
      printf '# SEND_SAME_HTTP_CODE=true\n'
      printf '# HTML_TEMPLATE=%s/404.html\n' "$ERROR_PAGES_TEMPLATE_DIR"
      printf '# JSON_TEMPLATE=%s/404.json\n' "$ERROR_PAGES_TEMPLATE_DIR"
      printf '# XML_TEMPLATE=%s/404.xml\n' "$ERROR_PAGES_TEMPLATE_DIR"
      printf '# PLAINTEXT_TEMPLATE=%s/404.txt\n' "$ERROR_PAGES_TEMPLATE_DIR"
    } >"$ERROR_PAGES_ENV_FILE"
  )
  msg_ok "Seeded ${ERROR_PAGES_ENV_FILE} (mode 0600)"
fi
chmod 600 "$ERROR_PAGES_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/error-pages.service
[Unit]
Description=error-pages HTTP error page server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ERROR_PAGES_ENV_FILE}
ExecStart=/usr/local/bin/error-pages
WorkingDirectory=${ERROR_PAGES_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q error-pages
systemctl restart error-pages
msg_ok "Created Service"

msg_info "Waiting for Error Pages health probe"
if ! error_pages_wait_for_health; then
  msg_error "Error Pages did not pass the /healthz probe within 120 seconds on $(error_pages_env_addr):$(error_pages_env_port). Check: journalctl -u error-pages"
  exit 1
fi
printf '%s\n' "$ERROR_PAGES_TAG" >"$ERROR_PAGES_VERSION_FILE"
msg_ok "Error Pages health probe passed"

case "$(error_pages_env_addr)" in
127.* | ::1)
  msg_info "Note: the server binds loopback ($(error_pages_env_addr):$(error_pages_env_port)) in plain HTTP. It is a backend for your own TLS reverse proxy: point the proxy's catch-all route or error_page target at 127.0.0.1:$(error_pages_env_port). Do not expose the plain-HTTP port raw to the internet."
  ;;
*)
  msg_info "Warning: the server binds $(error_pages_env_addr):$(error_pages_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: every built-in template is embedded in the binary, so there are no template files to keep in sync and no database or server-side state. To customise, drop a template file in ${ERROR_PAGES_TEMPLATE_DIR} (outside the versioned release directory, so updates never clobber it) and set HTML_TEMPLATE / JSON_TEMPLATE / XML_TEMPLATE / PLAINTEXT_TEMPLATE in ${ERROR_PAGES_ENV_FILE}, then: systemctl restart error-pages"
msg_info "Note: upstream's default response mode answers HTTP 200 with the rendered error body, so an intercepting reverse proxy sends the real status itself. When error-pages is the direct backend, set SEND_SAME_HTTP_CODE=true in ${ERROR_PAGES_ENV_FILE} so it returns the rendered status code. The static generator is available as: error-pages-builder --out ${ERROR_PAGES_STATIC_DIR} --index"

motd_ssh
customize
cleanup_lxc
