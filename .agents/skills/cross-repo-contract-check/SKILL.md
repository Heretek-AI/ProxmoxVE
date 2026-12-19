---
name: cross-repo-contract-check
description: Verify the standalone package contract between Heretek-AI/homebrew-tap (producer) and Heretek-AI/ProxmoxVE (consumer) before merging installer or packaging changes. Use whenever adding, renaming, updating, or reviewing a tap_pkg_install / tap_pkg_update package or touching pkg/packages.json, manifest.json, or tap-pkg.func.
license: MIT
compatibility: opencode claude codex copilot
metadata:
  audience: maintainers-and-agents
  workflow: cross-repo
  opencode/slash: "true"
---

# Cross-Repository Contract Verification (`homebrew-tap` ↔ `ProxmoxVE`)

`Heretek-AI/homebrew-tap` (producer) and `Heretek-AI/ProxmoxVE` (consumer)
integrate strictly over versioned GitHub Release artifacts — never by
installing Linuxbrew inside LXCs and never by importing files across repos.

## Producer → Consumer Contract (Schema v1)

| Contract Element | Producer (`Heretek-AI/homebrew-tap`) | Consumer (`Heretek-AI/ProxmoxVE`) |
| --- | --- | --- |
| **Package identity** | Key in `pkg/packages.json` (`^[a-z0-9][a-z0-9-]*$`) backed by `Formula/<formula>.rb` | First arg to `tap_pkg_install <pkg>` / `tap_pkg_update <pkg>` |
| **Release tags** | Immutable `<pkg>-<version>` GitHub Releases | `TAP_RELEASE_BASE` resolves `<pkg>`'s current version from `https://raw.githubusercontent.com/Heretek-AI/homebrew-tap/main/pkg/packages.json` and fetches `<pkg>-<version>` at install/update time. Legacy per-package `<pkg>-latest` bases and the unset repository default are translated to that versioned release; custom and explicit versioned bases are used unchanged |
| **Release assets** | `<pkg>-<version>-linux-x86_64.tar.zst`, `SHA256SUMS`, `manifest.json` | Verified by `heretek/lib/tap-pkg.func`; the repository-wide flat v1 `manifest.json` is also checked by `heretek/scripts/check_tap_manifest.py` |
| **Manifest schema** | Repository-wide: `schema: 1` (required; no `schema_version` alias), `packages` list (`artifacts` alias accepted), 64-hex lowercase `sha256`, safe basename `file` (`filename` alias accepted). Per-package versioned release: `schema_version: 1`, `package`, `latest`, `releases[version][arch]` with `sha256` and safe basename `filename` (legacy per-package manifests share this shape) | Rejects invalid names/paths and missing checksums; `tap-pkg.func` reads both the repository-wide flat manifest and the per-package versioned `releases` shape for `latest` resolution and checksum cross-checks. `check_tap_manifest.py` validates only the repository-wide flat v1 shape; per-package versioned manifests are covered by `tap-pkg.func` and `tests/heretek/test_tap_pkg.py`. It verifies `SHA256SUMS` first and cross-checks the manifest `sha256` only when present — a valid `SHA256SUMS` entry is accepted even when the manifest has no matching checksum (it refuses only when neither source provides one) |
| **Relocatability** | `$ORIGIN/../lib` (`bin/`), `$ORIGIN` (`lib/`), zero `/home/linuxbrew` paths | Extracts into `/opt/<pkg>/versions/<ver>-<arch>` and swaps `/opt/<pkg>/current` |

## Verification Checklist

1. **Producer readiness (`Heretek-AI/homebrew-tap`):**
   - `Formula/<formula>.rb` exists and passes `brew audit --strict` + `pin_sync.py --check`.
   - `<pkg>` is registered in `pkg/packages.json` with accurate `script_only`, `rocm_coinstall`, `stage_brew_libs`, and `validator_brew_deps` metadata.
   - `build-standalone.yml` has completed on `main` and published the release the installer requests — `<pkg>-<version>` for the registered/`latest` version or `<pkg>-<pin>` for an explicit pin — with all 3 assets (`manifest.json`, `SHA256SUMS`, `.tar.zst`). After a `pkg/packages.json` version bump, wait for that package's publish job before running `latest` installs; the short publish window fails closed rather than using a stale release.
2. **Consumer alignment (`Heretek-AI/ProxmoxVE`):**
   - `install/<app>-install.sh` and `ct/<app>.sh` pass the **exact** `pkg/packages.json` key to `tap_pkg_install` / `tap_pkg_update`, and pass `"${TAP_ARCH:-linux-x86_64}"` (or set `TAP_ARCH=linux-x86_64` before the call) so the manifest lookup matches the published `linux-x86_64` artifact. `TAP_ARCH` is not auto-set to `linux-x86_64`: unset it maps `x86_64` from `uname -m`.
   - Any host runtime dependencies not bundled in the tarball (e.g., `nginx`, `python3`, `libvips42`, `nodejs`) are installed via `apt-get` in `install/<app>-install.sh` before invoking the binary.
   - For a repository-wide flat v1 `manifest.json`, `heretek/scripts/check_tap_manifest.py` passes. Per-package versioned release manifests use the `schema_version`/`releases` shape and are covered by `tap-pkg.func` and `tests/heretek/test_tap_pkg.py`.
3. **PR traceability:**
   - Apply the `cross-repo` label when both repos change.
   - Reference companion PRs/commits explicitly: `Heretek-AI/homebrew-tap#<pr>` or `Heretek-AI/homebrew-tap@<sha>` (and vice versa).

## Gotchas

- **Never merge a `ProxmoxVE` installer calling `tap_pkg_install <pkg>` before `<pkg>` is registered in `pkg/packages.json` and the exact release it requests (`<pkg>-<version>` for `latest`, `<pkg>-<pin>` for a pinned installer) carries all 3 assets.** Otherwise the LXC installer will 404 immediately for users.
- Breaking changes to the repository-wide flat manifest v1 are forbidden; introduce schema v2 and update `check_tap_manifest.py` + `tap-pkg.func` in lockstep. Per-package versioned release manifests use the separate `schema_version`/`releases` shape consumed by `tap-pkg.func`.
