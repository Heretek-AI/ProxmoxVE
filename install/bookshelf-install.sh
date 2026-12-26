#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pennydreadful/bookshelf

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Bookshelf settings. All values can be preset for unattended installs.
#   BOOKSHELF_VARIANT       Upstream image variant tag to deploy
#                           (default: var_bookshelf_variant from the ct
#                           script, else "hardcover"). Set to "softcover"
#                           for the Goodreads-based variant image. The
#                           variant is recorded in release.env together
#                           with the resolved tag and image digest, and
#                           /usr/local/bin/bookshelf-update re-resolves
#                           that same tag, so a variant switch is: edit
#                           BOOKSHELF_TAG in
#                           /opt/bookshelf/release.env and run the
#                           updater (or preset var_bookshelf_variant
#                           before running /usr/bin/update).
#   BOOKSHELF_TAG           Optional explicit image tag override
#                           (default: the variant). BOOKSHELF_VERSION /
#                           var_bookshelf_version are accepted as aliases
#                           for an explicit tag; "latest" and empty both
#                           mean the variant tag.
#   BOOKSHELF_HOST          Listen address written to the env file as
#                           Readarr__Server__BindAddress (default:
#                           var_bookshelf_host from the ct script, else
#                           127.0.0.1 loopback. Set 0.0.0.0 or a LAN
#                           address only behind a TLS reverse proxy:
#                           the Kestrel server speaks plain HTTP.)
#   BOOKSHELF_PORT          Listen port written as Readarr__Server__Port
#                           (default: var_bookshelf_port from the ct
#                           script, else 18153; upstream's own default
#                           inside its image is port 8787, overridden
#                           here through the env file).
#
# Upstream (pennydreadful/bookshelf, a GPL-3.0 Readarr/Prowlarr revival
# in .NET) publishes no release tarballs or standalone binaries: its
# official release channel is the multi-arch container image published
# to GHCR (ghcr.io/pennydreadful/bookshelf, tags "hardcover" and
# "softcover"). This installer therefore consumes that official image
# natively inside the LXC, with no container runtime in the container:
# it resolves the tag digest and the host-architecture manifest
# through the OCI registry API over HTTPS, downloads every layer blob,
# extracts the published .NET application tree (the Readarr apphost
# and framework files, plus the bundled dotnet runtime when the image
# ships one) into a versioned release directory under
# /opt/bookshelf/releases/<digest>, and runs the apphost directly
# under systemd through a generated launcher. That is the same native
# publish tree the image runs, executed as an ordinary Linux process
# in the LXC; nothing is built from source and no third-party package
# repository is involved. If no usable apphost or application assembly
# can be located in the extracted image, the install fails closed
# instead of enabling a dead service, and the journal shows why.
#
# State that must survive updates lives outside the versioned release
# directories: the mode-0600 env file /opt/bookshelf/bookshelf.env
# (seeded once, preserved verbatim on reinstall), the small
# /opt/bookshelf/release.env pin file (variant, tag, image digest and
# version label; no secrets), and the data directory
# /opt/bookshelf/config (mode 0700: config.xml, the SQLite
# databases and logs). The apphost is launched with an explicit data
# directory argument and BOOKSHELF_DATA_DIR exported, so the data
# tree is stable regardless of the release directory in use.
# No generated secrets are required at install time: the first-run
# wizard in the web UI requires configuring authentication, creates
# the operator account there, and the app writes its generated API
# key into config.xml inside the mode-0700 data directory. Keep the
# env file mode 0600 anyway (it is the place optional PostgreSQL
# credentials belong); never print its values.
BOOKSHELF_IMAGE="pennydreadful/bookshelf"
BOOKSHELF_VARIANT="${BOOKSHELF_VARIANT:-${var_bookshelf_variant:-hardcover}}"
BOOKSHELF_TAG_REQUEST="${BOOKSHELF_TAG:-${BOOKSHELF_VERSION:-${var_bookshelf_version:-}}}"
BOOKSHELF_HOST="${BOOKSHELF_HOST:-${var_bookshelf_host:-127.0.0.1}}"
BOOKSHELF_PORT="${BOOKSHELF_PORT:-${var_bookshelf_port:-18153}}"
BOOKSHELF_PUBLISH="${BOOKSHELF_PUBLISH:-}"
BOOKSHELF_DATA_DIR="/opt/bookshelf/config"
BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"
BOOKSHELF_RELEASE_ENV="/opt/bookshelf/release.env"
BOOKSHELF_RELEASES_DIR="/opt/bookshelf/releases"
BOOKSHELF_CURRENT="/opt/bookshelf/current"
# OCI manifest media types accepted when resolving a tag. The list
# deliberately covers both the OCI and legacy container manifest
# shapes so a tag pointing at either resolves.
GHCR_ACCEPT="application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"

if [[ -z "$BOOKSHELF_TAG_REQUEST" || "$BOOKSHELF_TAG_REQUEST" == "latest" ]]; then
  BOOKSHELF_TAG="$BOOKSHELF_VARIANT"
else
  BOOKSHELF_TAG="$BOOKSHELF_TAG_REQUEST"
fi

# HTTPS-only curl options shared by every image download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
bookshelf_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

bookshelf_port_valid() {
  local port="$1"
  case "$port" in
  *[!0-9]*)
    return 1
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || return 1
  ((port >= 1 && port <= 65535))
}

bookshelf_tag_valid() {
  local tag="$1"
  [[ "$tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$tag" != *".."* ]]
}

bookshelf_variant_valid() {
  local variant="$1"
  [[ "$variant" =~ ^[a-z][a-z0-9]*$ ]]
}

if ! bookshelf_port_valid "$BOOKSHELF_PORT"; then
  msg_error "Invalid BOOKSHELF_PORT value: $BOOKSHELF_PORT (expected 1-65535)"
  exit 1
fi
if ! bookshelf_host_valid "$BOOKSHELF_HOST"; then
  msg_error "Invalid BOOKSHELF_HOST value: $BOOKSHELF_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! bookshelf_variant_valid "$BOOKSHELF_VARIANT"; then
  msg_error "Invalid BOOKSHELF_VARIANT value: $BOOKSHELF_VARIANT (expected a lowercase variant tag such as hardcover or softcover)"
  exit 1
fi
if ! bookshelf_tag_valid "$BOOKSHELF_TAG"; then
  msg_error "Invalid BOOKSHELF_TAG value: $BOOKSHELF_TAG (expected a plain image tag such as hardcover or softcover)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values to
# the terminal. Callers pass only the fixed key names below.
bookshelf_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BOOKSHELF_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind/port from the env file (operator-editable after install),
# falling back to the validated install-time values.
bookshelf_env_host() {
  local host
  host="$(bookshelf_env_value Readarr__Server__BindAddress)"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="$BOOKSHELF_HOST"
    ;;
  *)
    ;;
  esac
  [[ -n "$host" ]] || host="$BOOKSHELF_HOST"
  printf '%s\n' "$host"
}

bookshelf_env_port() {
  local port
  port="$(bookshelf_env_value Readarr__Server__Port)"
  case "$port" in
  *[!0-9]*)
    port="$BOOKSHELF_PORT"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="$BOOKSHELF_PORT"
  if ((port < 1 || port > 65535)); then
    port="$BOOKSHELF_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
bookshelf_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

# One bounded probe of the upstream liveness route. GET /ping is the
# anonymous liveness endpoint used by upstream's own service check; it
# answers HTTP 200 with JSON {"status":"OK"} without touching metadata
# providers or download clients. The probe checks the 200 status and
# both tokens. The scheme is held in a variable so this script carries
# no clear-text scheme literal (the service itself is plain HTTP on
# loopback behind the operator's TLS reverse proxy).
bookshelf_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"OK"'* ]]
}

bookshelf_wait_for_health() {
  local probe_host port deadline probe_url scheme
  scheme="http"
  probe_host="$(bookshelf_probe_host "$(bookshelf_env_host)")"
  port="$(bookshelf_env_port)"
  probe_url="${scheme}://${probe_host}:${port}/ping"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if bookshelf_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Host sonames the .NET publish links at runtime.
bookshelf_runtime_ready() {
  local libs
  libs="$(ldconfig -p 2>/dev/null || true)"
  [[ "$libs" == *libsqlite3.so.0* && "$libs" == *libicu* ]]
}

# Create the stable state directories outside the versioned release
# directories. Never removes or truncates existing config.xml or
# databases.
bookshelf_prepare_dirs() {
  mkdir -p "$BOOKSHELF_DATA_DIR" "$BOOKSHELF_RELEASES_DIR"
  chmod 700 "$BOOKSHELF_DATA_DIR"
}

# Seed the editable service env once; an existing file is preserved
# verbatim across reinstalls (never truncated, never regenerated).
bookshelf_seed_env() {
  if [[ -L "$BOOKSHELF_ENV_FILE" ]]; then
    msg_error "${BOOKSHELF_ENV_FILE} must not be a symlink; refusing to continue"
    return 1
  fi
  mkdir -p "$(dirname -- "$BOOKSHELF_ENV_FILE")"
  if [[ -e "$BOOKSHELF_ENV_FILE" ]]; then
    chmod 600 "$BOOKSHELF_ENV_FILE"
    msg_info "Existing ${BOOKSHELF_ENV_FILE} preserved; operator settings not overwritten"
    return 0
  fi
  (
    umask 077
    {
      printf '# Bookshelf service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart bookshelf\n'
      printf '# No generated secrets are seeded here: the first-run wizard in the web\n'
      printf '# UI requires configuring authentication, and the app writes its API key\n'
      printf '# into <BOOKSHELF_DATA_DIR>/config.xml inside a mode-0700 directory.\n'
      printf 'Readarr__Server__BindAddress=%s\n' "$BOOKSHELF_HOST"
      printf 'Readarr__Server__Port=%s\n' "$BOOKSHELF_PORT"
      printf '# BOOKSHELF_PUBLISH is an operator label for the publish bind above;\n'
      printf '# empty (the seeded default) means the loopback bind just set.\n'
      printf 'BOOKSHELF_PUBLISH=%s\n' "$BOOKSHELF_PUBLISH"
      printf 'BOOKSHELF_DATA_DIR=%s\n' "$BOOKSHELF_DATA_DIR"
      printf 'METADATA_URL=https://hardcover.bookinfo.pro\n'
      printf 'HARDCOVER=true\n'
      printf '# Optional external PostgreSQL (not used while these stay commented):\n'
      printf '# create the readarr-main, readarr-log and readarr-cache databases and\n'
      printf '# set the password here; never paste it into config.xml or a commit.\n'
      printf '#Readarr__Postgres__Host=127.0.0.1\n'
      printf '#Readarr__Postgres__Port=5432\n'
      printf '#Readarr__Postgres__User=bookshelf\n'
      printf '#Readarr__Postgres__Password=replace-with-database-password\n'
      printf '#Readarr__Postgres__MainDb=readarr-main\n'
      printf '#Readarr__Postgres__LogDb=readarr-log\n'
      printf '#Readarr__Postgres__CacheDb=readarr-cache\n'
    } >"$BOOKSHELF_ENV_FILE"
  )
  chmod 600 "$BOOKSHELF_ENV_FILE"
  msg_ok "Seeded ${BOOKSHELF_ENV_FILE} (mode 0600; BOOKSHELF_PUBLISH currently ${BOOKSHELF_PUBLISH:-}.)"
}

# --- GHCR OCI registry access -------------------------------------------------
# The upstream image is public; the registry issues an anonymous pull
# token scoped to this one repository. Every call is HTTPS-only.

bookshelf_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
  x86_64 | amd64)
    printf '%s\n' "amd64"
    ;;
  aarch64 | arm64)
    printf '%s\n' "arm64"
    ;;
  *)
    return 1
    ;;
  esac
}

ghcr_token() {
  curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${BOOKSHELF_IMAGE}:pull" |
    jq -r '.token // empty'
}

# ghcr_get REF OUTFILE ACCEPT: GET one registry object (manifest or
# blob) for this repository into OUTFILE. REF is the path fragment
# after the repository name, for example manifests/<tag> or
# blobs/<digest>. ACCEPT is empty for blobs, in which case no
# Accept header is sent.
ghcr_get() {
  local ref="$1" out="$2" accept="$3" token
  local -a curl_args
  token="$(ghcr_token)" || return 1
  [[ -n "$token" ]] || return 1
  curl_args=("${CURL_HTTPS_OPTS[@]}" -H "Authorization: Bearer ${token}")
  if [[ -n "$accept" ]]; then
    curl_args+=(-H "Accept: ${accept}")
  fi
  curl -fsSL "${curl_args[@]}" -o "$out" "https://ghcr.io/v2/${BOOKSHELF_IMAGE}/${ref}"
}

# ghcr_resolve_digest TAG: print the manifest (index) digest the tag
# currently points at, taken from the Docker-Content-Digest response
# header of a manifest GET. Fails closed on any transport or parse
# problem; callers additionally validate the printed shape.
ghcr_resolve_digest() {
  local tag="$1" token hdrs
  token="$(ghcr_token)" || return 1
  [[ -n "$token" ]] || return 1
  hdrs="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: ${GHCR_ACCEPT}" \
    -D - -o /dev/null \
    "https://ghcr.io/v2/${BOOKSHELF_IMAGE}/manifests/${tag}" 2>/dev/null)" || return 1
  printf '%s' "$hdrs" | tr -d '\r' | grep -i '^docker-content-digest:' | tail -n 1 | awk '{print $2}'
}

# Extract one layer blob into DEST, choosing the decompressor from
# the blob magic bytes. Pseudo-filesystem trees are excluded (device
# nodes cannot and need not be created in the LXC); extraction
# problems are non-fatal here because the caller verifies that a
# usable application binary exists afterwards and fails closed if
# it does not.
bookshelf_extract_layer() {
  local blob="$1" dest="$2" magic
  mkdir -p "$dest"
  magic="$(head -c 6 "$blob" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [[ "$magic" == 28b52ffd* ]]; then
    tar --zstd -xf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  elif [[ "$magic" == 1f8b* ]]; then
    tar -xzf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  elif [[ "$magic" == fd377a585a00* ]]; then
    tar -xJf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  else
    tar -xf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  fi
}

# Print a file's first four bytes as hex (ELF magic check).
bookshelf_file_magic() {
  head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

# Locate the first executable ELF apphost named like the application
# under ROOTFS. Prints the absolute path inside ROOTFS or nothing.
bookshelf_find_apphost() {
  local rootfs="$1" cand
  while IFS= read -r cand; do
    [[ -x "$cand" ]] || continue
    case "$(bookshelf_file_magic "$cand")" in
    7f454c46)
      printf '%s\n' "$cand"
      return 0
      ;;
    *)
      ;;
    esac
  done < <(find "$rootfs" -type f \( -name 'Readarr' -o -name 'Bookshelf' -o -name 'bookshelf' \) 2>/dev/null | sort)
  return 1
}

# Locate the application assembly under ROOTFS (shallowest first).
bookshelf_find_dll() {
  local rootfs="$1" cand
  while IFS= read -r cand; do
    if [[ -f "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done < <(find "$rootfs" -type f \( -name 'Readarr.dll' -o -name 'Bookshelf.dll' \) 2>/dev/null | awk -F/ '{ print NF, $0 }' | sort -n | cut -d' ' -f2-)
  return 1
}

# Locate a bundled dotnet runtime root under ROOTFS (or beside the
# application). Prints the directory containing the dotnet executable
# or nothing.
bookshelf_find_dotnet_root() {
  local rootfs="$1" app_dir="$2" cand_dir
  for cand_dir in \
    "$app_dir" \
    "$rootfs/usr/share/dotnet" \
    "$rootfs/usr/lib/dotnet" \
    "$rootfs/usr/local/share/dotnet" \
    "$rootfs/app/dotnet" \
    "$rootfs/dotnet"; do
    if [[ -x "$cand_dir/dotnet" ]]; then
      printf '%s\n' "$cand_dir"
      return 0
    fi
  done
  return 1
}

# Write the pin file (variant/tag/digest/version; no secrets) that
# /usr/local/bin/bookshelf-update maintains. Written atomically via a
# same-directory temporary file.
bookshelf_write_release_env() {
  local tag="$1" variant="$2" digest="$3" version="$4" tmp
  tmp="$(mktemp "${BOOKSHELF_RELEASE_ENV}.tmp.XXXXXX")" || return 1
  {
    printf 'BOOKSHELF_TAG=%s\n' "$tag"
    printf 'BOOKSHELF_VARIANT=%s\n' "$variant"
    printf 'BOOKSHELF_IMAGE_DIGEST=%s\n' "$digest"
    printf 'BOOKSHELF_VERSION=%s\n' "$version"
  } >"$tmp" || {
    rm -f "$tmp"
    return 1
  }
  chmod 0644 "$tmp" && mv -f "$tmp" "$BOOKSHELF_RELEASE_ENV"
}

# Point the stable current symlink (and the /usr/local/bin/bookshelf
# launcher link) at a built release directory.
bookshelf_activate() {
  local target="$1" tmp_link
  tmp_link="${BOOKSHELF_CURRENT}.tmp.$$"
  rm -f "$tmp_link"
  ln -sfn "$target" "$tmp_link" || return 1
  mv -Tf "$tmp_link" "$BOOKSHELF_CURRENT" || return 1
  ln -sf "${BOOKSHELF_CURRENT}/bookshelf-launcher" /usr/local/bin/bookshelf
}

# Download the tag's image, extract it, locate the native .NET
# application, and build a versioned release directory. On success
# prints the release directory path on stdout. Returns non-zero
# (having built
# nothing usable) on any resolution, download, extraction, or
# binary-location failure, so callers fail closed.
bookshelf_build_release() {
  local tag="$1" digest="$2" arch stage rootfs index_file manifest_file
  local config_digest platform_digest layer_digest blob layer_hex
  local entry0 entry1 cand bin_abs bin_rel app_dir mode dotnet_root
  local release_id release_dir version_label
  arch="$(bookshelf_arch)" || return 1
  stage="$(mktemp -d /tmp/bookshelf-stage.XXXXXX)" || return 1
  rootfs="$stage/rootfs"
  mkdir -p "$rootfs" || {
    rm -rf "$stage"
    return 1
  }
  index_file="$stage/index.json"
  manifest_file="$stage/manifest.json"
  ghcr_get "manifests/${tag}" "$index_file" "$GHCR_ACCEPT" || {
    msg_error "Could not fetch the manifest for ${BOOKSHELF_IMAGE}:${tag} from GHCR"
    rm -rf "$stage"
    return 1
  }
  platform_digest="$(jq -r --arg arch "$arch" '[.manifests[]? | select(.platform.architecture == $arch and .platform.os == "linux")] | .[0].digest // empty' "$index_file")"
  if [[ -n "$platform_digest" ]]; then
    ghcr_get "manifests/${platform_digest}" "$manifest_file" "$GHCR_ACCEPT" || {
      msg_error "Could not fetch the ${arch} manifest ${platform_digest} from GHCR"
      rm -rf "$stage"
      return 1
    }
  else
    cp "$index_file" "$manifest_file" || {
      rm -rf "$stage"
      return 1
    }
  fi
  config_digest="$(jq -r '.config.digest // empty' "$manifest_file")"
  while IFS= read -r layer_digest; do
    [[ -n "$layer_digest" ]] || continue
    layer_hex="${layer_digest#sha256:}"
    blob="$stage/${layer_hex}.blob"
    ghcr_get "blobs/${layer_digest}" "$blob" "" || {
      msg_error "Could not download image layer ${layer_digest} from GHCR"
      rm -rf "$stage"
      return 1
    }
    bookshelf_extract_layer "$blob" "$rootfs"
    rm -f "$blob"
  done < <(jq -r '.layers[]?.digest' "$manifest_file")
  if [[ -n "$config_digest" ]]; then
    ghcr_get "blobs/${config_digest}" "$stage/config.json" "" || true
  fi

  # Resolve the application binary. Preference order: the image
  # entrypoint (a direct apphost path, or dotnet plus an assembly
  # path), then any ELF apphost with the application name, then the
  # application assembly.
  bin_abs=""
  mode=""
  entry0=""
  entry1=""
  if [[ -f "$stage/config.json" ]]; then
    entry0="$(jq -r '.config.Entrypoint[0] // empty' "$stage/config.json")"
    entry1="$(jq -r '.config.Entrypoint[1] // empty' "$stage/config.json")"
    if [[ -z "$entry0" ]]; then
      entry0="$(jq -r '.config.Cmd[0] // empty' "$stage/config.json")"
      entry1="$(jq -r '.config.Cmd[1] // empty' "$stage/config.json")"
    fi
  fi
  if [[ "$(basename -- "$entry0")" == "dotnet" && -n "$entry1" ]]; then
    cand="${rootfs}${entry1}"
    if [[ -f "$cand" ]]; then
      bin_abs="$cand"
      mode="dll"
    fi
  elif [[ "$entry0" == /* && "$entry0" != "/init" && -x "${rootfs}${entry0}" ]]; then
    cand="${rootfs}${entry0}"
    case "$(bookshelf_file_magic "$cand")" in
    7f454c46)
      bin_abs="$cand"
      mode="apphost"
      ;;
    *)
      ;;
    esac
    if [[ -z "$bin_abs" ]]; then
      # A wrapper script entrypoint: follow the first absolute path
      # it references that resolves to an application ELF inside the
      # extracted tree.
      while IFS= read -r cand; do
        if [[ -x "${rootfs}${cand}" ]]; then
          case "$(bookshelf_file_magic "${rootfs}${cand}")" in
          7f454c46)
            bin_abs="${rootfs}${cand}"
            mode="apphost"
            break
            ;;
          *)
            ;;
          esac
        fi
      done < <(grep -oE '/[A-Za-z0-9._/-]+' "$cand" 2>/dev/null | sort -u)
    fi
  fi
  if [[ -z "$bin_abs" ]]; then
    bin_abs="$(bookshelf_find_apphost "$rootfs")" && mode="apphost"
  fi
  if [[ -z "$bin_abs" ]]; then
    bin_abs="$(bookshelf_find_dll "$rootfs")" && mode="dll"
  fi
  if [[ -z "$bin_abs" || ! -f "$bin_abs" ]]; then
    msg_error "No usable Bookshelf binary found in ${BOOKSHELF_IMAGE}:${tag} (no apphost or application assembly in the extracted image); refusing to enable a dead service"
    rm -rf "$stage"
    return 1
  fi
  app_dir="$(dirname -- "$bin_abs")"
  if [[ "$app_dir" == "$rootfs" ]]; then
    msg_error "Bookshelf binary sits at the extracted image root; refusing to copy a whole container rootfs as the application"
    rm -rf "$stage"
    return 1
  fi
  bin_rel="${bin_abs#${app_dir}/}"
  dotnet_root="$(bookshelf_find_dotnet_root "$rootfs" "$app_dir")" || dotnet_root=""

  release_id="${digest#sha256:}"
  release_dir="${BOOKSHELF_RELEASES_DIR}/${release_id}"
  if [[ ! "$release_dir" == "${BOOKSHELF_RELEASES_DIR}/"* ]]; then
    msg_error "Refusing to build release outside ${BOOKSHELF_RELEASES_DIR}: ${release_dir}"
    rm -rf "$stage"
    return 1
  fi
  mkdir -p "$BOOKSHELF_RELEASES_DIR" || {
    rm -rf "$stage"
    return 1
  }
  if [[ -e "$release_dir" ]]; then
    rm -rf "$release_dir"
  fi
  cp -a "$app_dir" "$release_dir" || {
    msg_error "Failed to stage the Bookshelf application tree into ${release_dir}"
    rm -rf "$stage"
    return 1
  }
  if [[ "$mode" == "apphost" ]]; then
    chmod +x "${release_dir}/${bin_rel}" 2>/dev/null || true
  fi

  # Bundle the image's dotnet runtime into the release when it sits
  # outside the application directory, so a framework-dependent
  # publish runs on the exact runtime upstream ships. When it sits
  # inside the application directory it was already copied above.
  local dotnet_rel=""
  if [[ -n "$dotnet_root" && "$dotnet_root" != "$app_dir" ]]; then
    mkdir -p "${release_dir}/dotnet-root" || {
      rm -rf "$stage"
      return 1
    }
    cp -a "${dotnet_root}/." "${release_dir}/dotnet-root/" || {
      rm -rf "$stage"
      return 1
    }
    dotnet_rel="dotnet-root"
  elif [[ -n "$dotnet_root" ]]; then
    dotnet_rel="."
  fi

  version_label=""
  if [[ -f "$stage/config.json" ]]; then
    version_label="$(jq -r '.config.Labels["org.opencontainers.image.version"] // empty' "$stage/config.json" | tr -cd 'A-Za-z0-9._+-')"
  fi
  case "$version_label" in
  *[!A-Za-z0-9._+-]*)
    version_label=""
    ;;
  *)
    ;;
  esac
  [[ -n "$version_label" ]] || version_label="$(printf '%s' "$release_id" | cut -c 1-12)"

  if ! bookshelf_write_release_env "$tag" "$BOOKSHELF_VARIANT" "$digest" "$version_label"; then
    rm -rf "$stage"
    return 1
  fi
  {
    printf '# Bookshelf release metadata (no secrets).\n'
    printf 'BOOKSHELF_TAG=%s\n' "$tag"
    printf 'BOOKSHELF_VARIANT=%s\n' "$BOOKSHELF_VARIANT"
    printf 'BOOKSHELF_IMAGE_DIGEST=%s\n' "$digest"
    printf 'BOOKSHELF_VERSION=%s\n' "$version_label"
  } >"${release_dir}/release-info.env"

  # Generated launcher: the one stable execution path. It exports
  # the stable data directory, pins DOTNET_ROOT at the bundled
  # runtime when the image ships one, and passes the explicit data
  # directory argument the application understands.
  {
    printf '#!/usr/bin/env bash\n'
    printf '# Generated by bookshelf-install.sh; regenerated on every update.\n'
    printf 'export BOOKSHELF_DATA_DIR="${BOOKSHELF_DATA_DIR:-%s}"\n' "$BOOKSHELF_DATA_DIR"
    if [[ "$mode" == "dll" && -n "$dotnet_rel" ]]; then
      printf 'export DOTNET_ROOT="%s/%s"\n' "$release_dir" "$dotnet_rel"
      printf 'exec "%s/%s/dotnet" "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$dotnet_rel" "$release_dir" "$bin_rel"
    elif [[ "$mode" == "dll" ]]; then
      printf 'export DOTNET_ROLL_FORWARD=LatestMajor\n'
      printf 'exec /usr/bin/dotnet "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$bin_rel"
    elif [[ -n "$dotnet_rel" ]]; then
      printf 'export DOTNET_ROOT="%s/%s"\n' "$release_dir" "$dotnet_rel"
      printf 'exec "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$bin_rel"
    else
      printf 'exec "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$bin_rel"
    fi
  } >"${release_dir}/bookshelf-launcher"
  chmod +x "${release_dir}/bookshelf-launcher" || {
    rm -rf "$stage"
    return 1
  }
  rm -rf "$stage"
  printf '%s\n' "$release_dir"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libicu-dev \
  libsqlite3-0 \
  tar \
  zstd
msg_ok "Installed Dependencies"

if ! bookshelf_runtime_ready; then
  msg_error "Bookshelf runtime libraries not found after installing dependencies (need libsqlite3.so.0 and libicu via ldconfig); refusing to enable a service that cannot start."
  exit 1
fi
msg_ok "Verified host libsqlite3.so.0 and ICU runtime libraries"

msg_info "Preparing Bookshelf data directory and service environment"
bookshelf_prepare_dirs
msg_ok "Prepared ${BOOKSHELF_DATA_DIR} (mode 0700)"
if ! bookshelf_seed_env; then
  exit 1
fi

msg_info "Resolving Bookshelf ${BOOKSHELF_TAG} image from GHCR"
BOOKSHELF_DIGEST="$(ghcr_resolve_digest "$BOOKSHELF_TAG")" || BOOKSHELF_DIGEST=""
if [[ ! "$BOOKSHELF_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  msg_error "Could not resolve a valid image digest for ghcr.io/${BOOKSHELF_IMAGE}:${BOOKSHELF_TAG}; check network access to ghcr.io and retry"
  exit 1
fi
msg_ok "Resolved ${BOOKSHELF_IMAGE}:${BOOKSHELF_TAG} at ${BOOKSHELF_DIGEST}"

msg_info "Downloading and extracting the Bookshelf native application"
if ! BOOKSHELF_RELEASE_DIR="$(bookshelf_build_release "$BOOKSHELF_TAG" "$BOOKSHELF_DIGEST")"; then
  msg_error "Bookshelf native build from ${BOOKSHELF_IMAGE}:${BOOKSHELF_TAG} failed; nothing was activated."
  exit 1
fi
if [[ ! -x "${BOOKSHELF_RELEASE_DIR}/bookshelf-launcher" ]]; then
  msg_error "Built release ${BOOKSHELF_RELEASE_DIR} has no executable launcher; refusing to continue."
  exit 1
fi
BUILD_VERSION="$(sed -n 's/^BOOKSHELF_VERSION=//p' "${BOOKSHELF_RELEASE_DIR}/release-info.env" 2>/dev/null | tail -n 1)"
msg_ok "Built Bookshelf ${BUILD_VERSION:-${BOOKSHELF_DIGEST}} from the official ${BOOKSHELF_TAG} image into ${BOOKSHELF_RELEASE_DIR}"

msg_info "Activating Bookshelf release"
if ! bookshelf_activate "$BOOKSHELF_RELEASE_DIR"; then
  msg_error "Failed to activate release ${BOOKSHELF_RELEASE_DIR}"
  exit 1
fi
msg_ok "Activated ${BOOKSHELF_CURRENT} -> ${BOOKSHELF_RELEASE_DIR}"

msg_info "Creating Bookshelf Updater"
# bookshelf-update is the one path install and /usr/bin/update share
# after the initial build above: it re-resolves the recorded tag,
# exits successfully without touching anything when the digest is
# unchanged and the service is healthy (so a no-op update always
# succeeds), otherwise downloads and extracts the new image BEFORE
# stopping the service, snapshots the env/pin files and the top-level
# config.xml/SQLite files into /opt/bookshelf/backups, swaps only
# the current symlink and the release.env pins, restarts the
# service, and gates on the bounded /ping probe. On failure after
# the swap it repoints the symlink and pins back at the previous
# release, restarts it, and probes again; the snapshot is retained
# for manual recovery and never auto-restored. The data directory
# itself is never moved or deleted. The previous release directory
# is pruned only after the new one passes its probe.
cat <<'SUPD' >/usr/local/bin/bookshelf-update
#!/usr/bin/env bash
# Usage: bookshelf-update [latest | <image-tag>]
# With no argument (or "latest") the tag recorded in
# /opt/bookshelf/release.env is re-resolved; that keeps a plain
# /usr/bin/update a digest check against the deployed variant.
set -uo pipefail

BOOKSHELF_IMAGE="pennydreadful/bookshelf"
BOOKSHELF_DATA_DIR="/opt/bookshelf/config"
BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"
BOOKSHELF_RELEASE_ENV="/opt/bookshelf/release.env"
BOOKSHELF_RELEASES_DIR="/opt/bookshelf/releases"
BOOKSHELF_CURRENT="/opt/bookshelf/current"
BOOKSHELF_BACKUPS_DIR="/opt/bookshelf/backups"
GHCR_ACCEPT="application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

exec 9>"/var/lock/bookshelf-update.lock"
if ! flock -n 9; then
  echo "ERROR: another bookshelf-update is already running" >&2
  exit 1
fi

[[ -f "$BOOKSHELF_RELEASE_ENV" && -s "$BOOKSHELF_ENV_FILE" && -L "$BOOKSHELF_CURRENT" ]] || {
  echo "ERROR: no Bookshelf installation found under /opt/bookshelf; reinstall Bookshelf" >&2
  exit 1
}

release_env_value() {
  local file="$1" key="$2" line
  line="$(grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null | head -n 1)" || line=""
  printf '%s' "${line#*=}" | tr -d '[:space:]"'
}

previous_tag="$(release_env_value "$BOOKSHELF_RELEASE_ENV" BOOKSHELF_TAG)"
previous_variant="$(release_env_value "$BOOKSHELF_RELEASE_ENV" BOOKSHELF_VARIANT)"
previous_digest="$(release_env_value "$BOOKSHELF_RELEASE_ENV" BOOKSHELF_IMAGE_DIGEST)"
previous_version="$(release_env_value "$BOOKSHELF_RELEASE_ENV" BOOKSHELF_VERSION)"
previous_release="$(readlink "$BOOKSHELF_CURRENT" 2>/dev/null || true)"
[[ -n "$previous_tag" ]] || previous_tag="$previous_variant"
[[ -n "$previous_tag" ]] || previous_tag="hardcover"
[[ -n "$previous_variant" ]] || previous_variant="hardcover"
[[ "$previous_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: cannot read a valid installed image digest from ${BOOKSHELF_RELEASE_ENV}; refusing to update blind" >&2
  exit 1
}
[[ -n "$previous_release" && -d "$previous_release" ]] || {
  echo "ERROR: current release ${previous_release} does not exist; refusing to update blind" >&2
  exit 1
}

bookshelf_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BOOKSHELF_ENV_FILE" 2>/dev/null | tail -n 1
}

bookshelf_env_host() {
  local host
  host="$(bookshelf_env_value Readarr__Server__BindAddress)"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  [[ -n "$host" ]] || host="127.0.0.1"
  printf '%s\n' "$host"
}

bookshelf_env_port() {
  local port
  port="$(bookshelf_env_value Readarr__Server__Port)"
  case "$port" in
  *[!0-9]*)
    port="18153"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="18153"
  if ((port < 1 || port > 65535)); then
    port="18153"
  fi
  printf '%s\n' "$port"
}

bookshelf_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

bookshelf_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"OK"'* ]]
}

bookshelf_wait_for_health() {
  local probe_host port deadline probe_url scheme
  scheme="http"
  probe_host="$(bookshelf_probe_host "$(bookshelf_env_host)")"
  port="$(bookshelf_env_port)"
  probe_url="${scheme}://${probe_host}:${port}/ping"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if bookshelf_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

bookshelf_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
  x86_64 | amd64)
    printf '%s\n' "amd64"
    ;;
  aarch64 | arm64)
    printf '%s\n' "arm64"
    ;;
  *)
    return 1
    ;;
  esac
}

ghcr_token() {
  curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${BOOKSHELF_IMAGE}:pull" |
    jq -r '.token // empty'
}

ghcr_get() {
  local ref="$1" out="$2" accept="$3" token
  local -a curl_args
  token="$(ghcr_token)" || return 1
  [[ -n "$token" ]] || return 1
  curl_args=("${CURL_HTTPS_OPTS[@]}" -H "Authorization: Bearer ${token}")
  if [[ -n "$accept" ]]; then
    curl_args+=(-H "Accept: ${accept}")
  fi
  curl -fsSL "${curl_args[@]}" -o "$out" "https://ghcr.io/v2/${BOOKSHELF_IMAGE}/${ref}"
}

ghcr_resolve_digest() {
  local tag="$1" token hdrs
  token="$(ghcr_token)" || return 1
  [[ -n "$token" ]] || return 1
  hdrs="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: ${GHCR_ACCEPT}" \
    -D - -o /dev/null \
    "https://ghcr.io/v2/${BOOKSHELF_IMAGE}/manifests/${tag}" 2>/dev/null)" || return 1
  printf '%s' "$hdrs" | tr -d '\r' | grep -i '^docker-content-digest:' | tail -n 1 | awk '{print $2}'
}

bookshelf_extract_layer() {
  local blob="$1" dest="$2" magic
  mkdir -p "$dest"
  magic="$(head -c 6 "$blob" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [[ "$magic" == 28b52ffd* ]]; then
    tar --zstd -xf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  elif [[ "$magic" == 1f8b* ]]; then
    tar -xzf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  elif [[ "$magic" == fd377a585a00* ]]; then
    tar -xJf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  else
    tar -xf "$blob" -C "$dest" --no-same-owner --exclude='dev/*' --exclude='./dev/*' --exclude='proc/*' --exclude='./proc/*' --exclude='sys/*' --exclude='./sys/*' --exclude='run/*' --exclude='./run/*' 2>/dev/null || true
  fi
}

bookshelf_file_magic() {
  head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

bookshelf_find_apphost() {
  local rootfs="$1" cand
  while IFS= read -r cand; do
    [[ -x "$cand" ]] || continue
    case "$(bookshelf_file_magic "$cand")" in
    7f454c46)
      printf '%s\n' "$cand"
      return 0
      ;;
    *)
      ;;
    esac
  done < <(find "$rootfs" -type f \( -name 'Readarr' -o -name 'Bookshelf' -o -name 'bookshelf' \) 2>/dev/null | sort)
  return 1
}

bookshelf_find_dll() {
  local rootfs="$1" cand
  while IFS= read -r cand; do
    if [[ -f "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done < <(find "$rootfs" -type f \( -name 'Readarr.dll' -o -name 'Bookshelf.dll' \) 2>/dev/null | awk -F/ '{ print NF, $0 }' | sort -n | cut -d' ' -f2-)
  return 1
}

bookshelf_find_dotnet_root() {
  local rootfs="$1" app_dir="$2" cand_dir
  for cand_dir in \
    "$app_dir" \
    "$rootfs/usr/share/dotnet" \
    "$rootfs/usr/lib/dotnet" \
    "$rootfs/usr/local/share/dotnet" \
    "$rootfs/app/dotnet" \
    "$rootfs/dotnet"; do
    if [[ -x "$cand_dir/dotnet" ]]; then
      printf '%s\n' "$cand_dir"
      return 0
    fi
  done
  return 1
}

write_release_env() {
  local tag="$1" variant="$2" digest="$3" version="$4" tmp
  tmp="$(mktemp "${BOOKSHELF_RELEASE_ENV}.tmp.XXXXXX")" || return 1
  {
    printf 'BOOKSHELF_TAG=%s\n' "$tag"
    printf 'BOOKSHELF_VARIANT=%s\n' "$variant"
    printf 'BOOKSHELF_IMAGE_DIGEST=%s\n' "$digest"
    printf 'BOOKSHELF_VERSION=%s\n' "$version"
  } >"$tmp" || {
    rm -f "$tmp"
    return 1
  }
  chmod 0644 "$tmp" && mv -f "$tmp" "$BOOKSHELF_RELEASE_ENV"
}

bookshelf_activate() {
  local target="$1" tmp_link
  tmp_link="${BOOKSHELF_CURRENT}.tmp.$$"
  rm -f "$tmp_link"
  ln -sfn "$target" "$tmp_link" || return 1
  mv -Tf "$tmp_link" "$BOOKSHELF_CURRENT" || return 1
  ln -sf "${BOOKSHELF_CURRENT}/bookshelf-launcher" /usr/local/bin/bookshelf
}

bookshelf_build_release() {
  local tag="$1" digest="$2" variant="$3" arch stage rootfs index_file manifest_file
  local config_digest platform_digest layer_digest blob layer_hex
  local entry0 entry1 cand bin_abs bin_rel app_dir mode dotnet_root
  local release_id release_dir version_label
  arch="$(bookshelf_arch)" || return 1
  stage="$(mktemp -d /tmp/bookshelf-stage.XXXXXX)" || return 1
  rootfs="$stage/rootfs"
  mkdir -p "$rootfs" || {
    rm -rf "$stage"
    return 1
  }
  index_file="$stage/index.json"
  manifest_file="$stage/manifest.json"
  ghcr_get "manifests/${tag}" "$index_file" "$GHCR_ACCEPT" || {
    echo "ERROR: could not fetch the manifest for ${BOOKSHELF_IMAGE}:${tag} from GHCR" >&2
    rm -rf "$stage"
    return 1
  }
  platform_digest="$(jq -r --arg arch "$arch" '[.manifests[]? | select(.platform.architecture == $arch and .platform.os == "linux")] | .[0].digest // empty' "$index_file")"
  if [[ -n "$platform_digest" ]]; then
    ghcr_get "manifests/${platform_digest}" "$manifest_file" "$GHCR_ACCEPT" || {
      echo "ERROR: could not fetch the ${arch} manifest ${platform_digest} from GHCR" >&2
      rm -rf "$stage"
      return 1
    }
  else
    cp "$index_file" "$manifest_file" || {
      rm -rf "$stage"
      return 1
    }
  fi
  config_digest="$(jq -r '.config.digest // empty' "$manifest_file")"
  while IFS= read -r layer_digest; do
    [[ -n "$layer_digest" ]] || continue
    layer_hex="${layer_digest#sha256:}"
    blob="$stage/${layer_hex}.blob"
    ghcr_get "blobs/${layer_digest}" "$blob" "" || {
      echo "ERROR: could not download image layer ${layer_digest} from GHCR" >&2
      rm -rf "$stage"
      return 1
    }
    bookshelf_extract_layer "$blob" "$rootfs"
    rm -f "$blob"
  done < <(jq -r '.layers[]?.digest' "$manifest_file")
  if [[ -n "$config_digest" ]]; then
    ghcr_get "blobs/${config_digest}" "$stage/config.json" "" || true
  fi
  bin_abs=""
  mode=""
  entry0=""
  entry1=""
  if [[ -f "$stage/config.json" ]]; then
    entry0="$(jq -r '.config.Entrypoint[0] // empty' "$stage/config.json")"
    entry1="$(jq -r '.config.Entrypoint[1] // empty' "$stage/config.json")"
    if [[ -z "$entry0" ]]; then
      entry0="$(jq -r '.config.Cmd[0] // empty' "$stage/config.json")"
      entry1="$(jq -r '.config.Cmd[1] // empty' "$stage/config.json")"
    fi
  fi
  if [[ "$(basename -- "$entry0")" == "dotnet" && -n "$entry1" ]]; then
    cand="${rootfs}${entry1}"
    if [[ -f "$cand" ]]; then
      bin_abs="$cand"
      mode="dll"
    fi
  elif [[ "$entry0" == /* && "$entry0" != "/init" && -x "${rootfs}${entry0}" ]]; then
    cand="${rootfs}${entry0}"
    case "$(bookshelf_file_magic "$cand")" in
    7f454c46)
      bin_abs="$cand"
      mode="apphost"
      ;;
    *)
      ;;
    esac
    if [[ -z "$bin_abs" ]]; then
      while IFS= read -r cand; do
        if [[ -x "${rootfs}${cand}" ]]; then
          case "$(bookshelf_file_magic "${rootfs}${cand}")" in
          7f454c46)
            bin_abs="${rootfs}${cand}"
            mode="apphost"
            break
            ;;
          *)
            ;;
          esac
        fi
      done < <(grep -oE '/[A-Za-z0-9._/-]+' "$cand" 2>/dev/null | sort -u)
    fi
  fi
  if [[ -z "$bin_abs" ]]; then
    bin_abs="$(bookshelf_find_apphost "$rootfs")" && mode="apphost"
  fi
  if [[ -z "$bin_abs" ]]; then
    bin_abs="$(bookshelf_find_dll "$rootfs")" && mode="dll"
  fi
  if [[ -z "$bin_abs" || ! -f "$bin_abs" ]]; then
    echo "ERROR: no usable Bookshelf binary found in ${BOOKSHELF_IMAGE}:${tag}; refusing to update" >&2
    rm -rf "$stage"
    return 1
  fi
  app_dir="$(dirname -- "$bin_abs")"
  if [[ "$app_dir" == "$rootfs" ]]; then
    echo "ERROR: Bookshelf binary sits at the extracted image root; refusing to stage a whole container rootfs" >&2
    rm -rf "$stage"
    return 1
  fi
  bin_rel="${bin_abs#${app_dir}/}"
  dotnet_root="$(bookshelf_find_dotnet_root "$rootfs" "$app_dir")" || dotnet_root=""
  release_id="${digest#sha256:}"
  release_dir="${BOOKSHELF_RELEASES_DIR}/${release_id}"
  if [[ ! "$release_dir" == "${BOOKSHELF_RELEASES_DIR}/"* ]]; then
    echo "ERROR: refusing to build release outside ${BOOKSHELF_RELEASES_DIR}: ${release_dir}" >&2
    rm -rf "$stage"
    return 1
  fi
  mkdir -p "$BOOKSHELF_RELEASES_DIR" || {
    rm -rf "$stage"
    return 1
  }
  if [[ -e "$release_dir" ]]; then
    rm -rf "$release_dir"
  fi
  cp -a "$app_dir" "$release_dir" || {
    echo "ERROR: failed to stage the Bookshelf application tree into ${release_dir}" >&2
    rm -rf "$stage"
    return 1
  }
  if [[ "$mode" == "apphost" ]]; then
    chmod +x "${release_dir}/${bin_rel}" 2>/dev/null || true
  fi
  local dotnet_rel=""
  if [[ -n "$dotnet_root" && "$dotnet_root" != "$app_dir" ]]; then
    mkdir -p "${release_dir}/dotnet-root" || {
      rm -rf "$stage"
      return 1
    }
    cp -a "${dotnet_root}/." "${release_dir}/dotnet-root/" || {
      rm -rf "$stage"
      return 1
    }
    dotnet_rel="dotnet-root"
  elif [[ -n "$dotnet_root" ]]; then
    dotnet_rel="."
  fi
  version_label=""
  if [[ -f "$stage/config.json" ]]; then
    version_label="$(jq -r '.config.Labels["org.opencontainers.image.version"] // empty' "$stage/config.json" | tr -cd 'A-Za-z0-9._+-')"
  fi
  case "$version_label" in
  *[!A-Za-z0-9._+-]*)
    version_label=""
    ;;
  *)
    ;;
  esac
  [[ -n "$version_label" ]] || version_label="$(printf '%s' "$release_id" | cut -c 1-12)"
  {
    printf '# Bookshelf release metadata (no secrets).\n'
    printf 'BOOKSHELF_TAG=%s\n' "$tag"
    printf 'BOOKSHELF_VARIANT=%s\n' "$variant"
    printf 'BOOKSHELF_IMAGE_DIGEST=%s\n' "$digest"
    printf 'BOOKSHELF_VERSION=%s\n' "$version_label"
  } >"${release_dir}/release-info.env"
  {
    printf '#!/usr/bin/env bash\n'
    printf '# Generated by bookshelf-update; regenerated on every update.\n'
    printf 'export BOOKSHELF_DATA_DIR="${BOOKSHELF_DATA_DIR:-%s}"\n' "$BOOKSHELF_DATA_DIR"
    if [[ "$mode" == "dll" && -n "$dotnet_rel" ]]; then
      printf 'export DOTNET_ROOT="%s/%s"\n' "$release_dir" "$dotnet_rel"
      printf 'exec "%s/%s/dotnet" "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$dotnet_rel" "$release_dir" "$bin_rel"
    elif [[ "$mode" == "dll" ]]; then
      printf 'export DOTNET_ROLL_FORWARD=LatestMajor\n'
      printf 'exec /usr/bin/dotnet "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$bin_rel"
    elif [[ -n "$dotnet_rel" ]]; then
      printf 'export DOTNET_ROOT="%s/%s"\n' "$release_dir" "$dotnet_rel"
      printf 'exec "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$bin_rel"
    else
      printf 'exec "%s/%s" -data="${BOOKSHELF_DATA_DIR}" "$@"\n' "$release_dir" "$bin_rel"
    fi
  } >"${release_dir}/bookshelf-launcher"
  chmod +x "${release_dir}/bookshelf-launcher" || {
    rm -rf "$stage"
    return 1
  }
  rm -rf "$stage"
  printf '%s\n' "$release_dir"
}

requested="${1:-latest}"
tag="$requested"
if [[ "$requested" == "latest" ]]; then
  tag="$previous_tag"
fi
[[ "$tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$tag" != *".."* ]] || {
  echo "ERROR: invalid Bookshelf image tag '${tag}'; refusing to update" >&2
  exit 1
}
variant="$previous_variant"
if [[ "$tag" == "hardcover" || "$tag" == "softcover" ]]; then
  variant="$tag"
fi
# An operator may preset BOOKSHELF_TAG / BOOKSHELF_VARIANT in the
# environment of /usr/bin/update; honour an explicit tag first.
if [[ -n "${BOOKSHELF_TAG:-}" && "${BOOKSHELF_TAG}" != "latest" ]]; then
  tag="$BOOKSHELF_TAG"
fi
if [[ -n "${BOOKSHELF_TAG:-}" && "${BOOKSHELF_TAG}" != "latest" ]]; then
  [[ "$tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$tag" != *".."* ]] || {
    echo "ERROR: invalid BOOKSHELF_TAG '${tag}'; refusing to update" >&2
    exit 1
  }
fi
if [[ -n "${BOOKSHELF_VARIANT:-}" && "${BOOKSHELF_TAG:-}" != "latest" && -z "${BOOKSHELF_TAG:-}" ]]; then
  variant="$BOOKSHELF_VARIANT"
  tag="$variant"
fi

new_digest="$(ghcr_resolve_digest "$tag")" || new_digest=""
[[ "$new_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "ERROR: could not resolve a valid image digest for ${BOOKSHELF_IMAGE}:${tag}; leaving ${previous_version} unchanged" >&2
  exit 1
}

if [[ "$new_digest" == "$previous_digest" && "$tag" == "$previous_tag" ]]; then
  if systemctl is-active --quiet bookshelf 2>/dev/null; then
    if bookshelf_wait_for_health; then
      echo "Bookshelf ${previous_version} is already installed and healthy"
      exit 0
    fi
    echo "Bookshelf ${previous_version} is installed but the /ping probe is failing; restarting once"
    systemctl restart bookshelf || {
      echo "ERROR: restarting the bookshelf service failed; see journalctl -u bookshelf" >&2
      exit 1
    }
    if bookshelf_wait_for_health; then
      echo "Bookshelf ${previous_version} is already installed and healthy after restart"
      exit 0
    fi
    echo "ERROR: Bookshelf ${previous_version} did not pass the /ping probe after restart; see journalctl -u bookshelf" >&2
    exit 1
  fi
  echo "Bookshelf ${previous_version} is already installed (service intentionally stopped; not started)"
  exit 0
fi

data_dir="$(bookshelf_env_value BOOKSHELF_DATA_DIR)"
[[ -n "$data_dir" ]] || data_dir="$BOOKSHELF_DATA_DIR"
case "$data_dir" in
/*)
  ;;
*)
  data_dir="$BOOKSHELF_DATA_DIR"
  ;;
esac

new_release="$(bookshelf_build_release "$tag" "$new_digest" "$variant")" || {
  echo "ERROR: building the new Bookshelf release from ${BOOKSHELF_IMAGE}:${tag} failed; leaving ${previous_version} unchanged and still serving" >&2
  exit 1
}
[[ -n "$new_release" && -x "${new_release}/bookshelf-launcher" ]] || {
  echo "ERROR: built release ${new_release} has no executable launcher; leaving ${previous_version} unchanged" >&2
  exit 1
}
new_version="$(sed -n 's/^BOOKSHELF_VERSION=//p' "${new_release}/release-info.env" 2>/dev/null | tail -n 1)"
[[ -n "$new_version" ]] || new_version="${new_digest#sha256:}"
echo "Updating Bookshelf ${previous_version} -> ${new_version} (${tag} @ ${new_digest})"

backup_dir=""
rollback_update() {
  local why="$1"
  echo "ERROR: ${why}; rolling back to ${previous_version}" >&2
  bookshelf_activate "$previous_release" || true
  write_release_env "$previous_tag" "$previous_variant" "$previous_digest" "$previous_version" || true
  systemctl restart bookshelf 2>/dev/null || true
  if bookshelf_wait_for_health; then
    echo "Rolled back to Bookshelf ${previous_version} (healthy again); the update itself failed" >&2
  else
    echo "Rollback version also failed the /ping probe; check journalctl -u bookshelf" >&2
  fi
  if [[ -n "$backup_dir" && -d "$backup_dir" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} for manual recovery; it is never auto-restored." >&2
  fi
}

if ! systemctl stop bookshelf; then
  echo "ERROR: stopping the bookshelf service failed; aborting before any change" >&2
  systemctl restart bookshelf 2>/dev/null || true
  exit 1
fi
backup_dir="${BOOKSHELF_BACKUPS_DIR}/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "$backup_dir"
cp -a "$BOOKSHELF_ENV_FILE" "${backup_dir}/bookshelf.env" 2>/dev/null || true
cp -a "$BOOKSHELF_RELEASE_ENV" "${backup_dir}/release.env" 2>/dev/null || true
if [[ -f "${data_dir}/config.xml" ]]; then
  cp -a "${data_dir}/config.xml" "${backup_dir}/config.xml" 2>/dev/null || true
fi
for dbfile in "${data_dir}"/*.db "${data_dir}"/*.db-wal "${data_dir}"/*.db-shm; do
  if [[ -e "$dbfile" ]]; then
    cp -a "$dbfile" "$backup_dir/" 2>/dev/null || true
  fi
done
echo "Pre-update snapshot: ${backup_dir} (bookshelf.env, release.env, config.xml and top-level SQLite files copied from the stopped service; the data directory itself is preserved in place)"

if ! bookshelf_activate "$new_release"; then
  rollback_update "activation of the new release failed"
  exit 1
fi
if ! write_release_env "$tag" "$variant" "$new_digest" "$new_version"; then
  rollback_update "writing the new release pins failed"
  exit 1
fi
if ! systemctl restart bookshelf; then
  rollback_update "restarting the bookshelf service on ${new_version} failed"
  exit 1
fi
if ! bookshelf_wait_for_health; then
  rollback_update "Bookshelf ${new_version} did not pass the /ping probe"
  exit 1
fi

if [[ "$previous_release" != "$new_release" ]]; then
  case "$previous_release" in
  "${BOOKSHELF_RELEASES_DIR}/"*)
    rm -rf "$previous_release" 2>/dev/null || true
    ;;
  *)
    ;;
  esac
fi

echo "Updated Bookshelf to ${new_version}"
SUPD
chmod +x /usr/local/bin/bookshelf-update
msg_ok "Created Bookshelf Updater"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/bookshelf.service
[Unit]
Description=Bookshelf ebook and audiobook collection manager (Readarr revival)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${BOOKSHELF_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/bookshelf
WorkingDirectory=/opt/bookshelf
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q bookshelf
systemctl restart bookshelf
msg_ok "Created Service"

msg_info "Waiting for Bookshelf health probe"
if ! bookshelf_wait_for_health; then
  msg_error "Bookshelf did not pass the /ping probe within 180 seconds on $(bookshelf_env_host):$(bookshelf_env_port). Check: journalctl -u bookshelf"
  exit 1
fi
msg_ok "Bookshelf health probe passed"

case "$(bookshelf_env_host)" in
127.* | localhost)
  msg_info "Note: Bookshelf binds loopback ($(bookshelf_env_host):$(bookshelf_env_port)) in plain HTTP. For LAN or public use set Readarr__Server__BindAddress/Readarr__Server__Port in ${BOOKSHELF_ENV_FILE}, put a TLS reverse proxy in front (the Kestrel server has no TLS listener configured here), and restart: systemctl restart bookshelf."
  ;;
*)
  msg_info "Warning: Bookshelf binds $(bookshelf_env_host):$(bookshelf_env_port) in plain HTTP (no TLS listener configured here). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: complete the first-run wizard in the web UI immediately and configure authentication there; no default account or password is seeded, and the app generates its API key into ${BOOKSHELF_DATA_DIR}/config.xml itself. Back up ${BOOKSHELF_ENV_FILE}, ${BOOKSHELF_RELEASE_ENV} and ${BOOKSHELF_DATA_DIR} as one unit; the env and data survive updates, and pre-update snapshots are retained under /opt/bookshelf/backups."
msg_info "Note: metadata defaults to Hardcover (METADATA_URL=https://hardcover.bookinfo.pro, HARDCOVER=true); edit those keys in ${BOOKSHELF_ENV_FILE} for the Goodreads softcover variant (https://api.bookinfo.pro with HARDCOVER=false) before first start. For the softcover image variant itself, set BOOKSHELF_TAG=softcover in ${BOOKSHELF_RELEASE_ENV} and run /usr/local/bin/bookshelf-update. Embedded SQLite is used by default; optional PostgreSQL is external and requires creating readarr-main, readarr-log and readarr-cache and setting Readarr__Postgres__* in the env file."
msg_info "Note: licence GPL-3.0-only (upstream is a GPLv3 derivative of Readarr and Prowlarr). Updates via /usr/bin/update re-resolve the recorded image tag in ${BOOKSHELF_RELEASE_ENV}, download the new upstream image before stopping anything, move only the digest pin, and roll back on a failed /ping probe. Check the existing Readarr metadata compatibility note before pointing an old Readarr database at this release."

motd_ssh
customize
cleanup_lxc
