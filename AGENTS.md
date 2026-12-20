# Heretek-AI/ProxmoxVE — Agent Guide

Read this file first. It is the canonical guide for every agent working in
this repository. `CLAUDE.md` and `GEMINI.md` are thin pointers to it; change
rules here, not there.

## Repository status (independent fork)

`Heretek-AI/ProxmoxVE` is **detached from `community-scripts/ProxmoxVE`**.
Daily upstream merges are retired; you may freely edit any file in this
repository (including root `README.md`, workflows, and inherited scripts)
without an upstream-file ownership lockout.

We still interact with `community-scripts` in two deliberate ways:

1. **Runtime engine (`community-scripts/core`)**: `ct/<app>.sh` and
   `vm/<app>-vm.sh` still load `core/build.func` and `pve/vm-app.func`
   from `community-scripts/core` while setting `COMMUNITY_SCRIPTS_URL` to
   `Heretek-AI/ProxmoxVE`.
2. **Importing rejected/unanswered requests**:
   `heretek/scripts/sync_discussions.py` polls `community-scripts/ProxmoxVE`
   `request-script` discussions and mirrors qualifying rejected or
   unanswered requests into local Issues here.

Never include machine-local paths (home directories, `/tmp` scratch paths,
or personal workspace directories) in committed files.

## Two-repo architecture (`ProxmoxVE` ↔ `homebrew-tap`)

`Heretek-AI/ProxmoxVE` and `Heretek-AI/homebrew-tap` operate as a paired
system so Proxmox users never have to compile heavy source-only projects
inside LXCs:

```text
Heretek-AI/homebrew-tap                         Heretek-AI/ProxmoxVE
───────────────────────                         ────────────────────
Formula/<pkg>.rb                                ct/<app>.sh
pkg/packages.json                               install/<app>-install.sh
  │                                               │
  ├─► Homebrew bottle (GHCR, for `brew install`)  │ sources heretek/lib/tap-pkg.func
  └─► Standalone .tar.zst + SHA256SUMS +          │
      manifest.json (schema v1)                   │
        └─► GitHub Releases:                      │
            <pkg>-<version> ─────────────────────┴─► tap_pkg_install <pkg>
                                                      /opt/<pkg>/versions/<ver>-<arch>
                                                      /opt/<pkg>/current (atomic symlink)
```

> **Terminology note:** In Homebrew, CLI/server packages are **Formulae**
> (`Formula/<pkg>.rb`), not Casks (Casks are macOS GUI `.app` bundles).
> `homebrew-tap` builds Formulae into both **Homebrew bottles** (for `brew`
> users) and **standalone `.tar.zst` tarballs** (for root consumption inside
> Proxmox LXCs).

### When to use `homebrew-tap` vs. direct install in `ProxmoxVE`

`Heretek-AI/homebrew-tap` is a Linux `x86_64`-only build factory for genuinely
compiled projects and AMD ROCm / Strix Halo (`gfx1151`) / XDNA 2 AI stacks.
Its CI gate (`tests/test_standalone_pkg.py::test_no_unallowlisted_script_only_packages`)
rejects new `script_only: true` entries outside the explicit allowlist
(`artlite`, `kyojin`, `keila`).

- **Use `Heretek-AI/homebrew-tap` (`tap_pkg_install`)** only when the
  upstream project:
  - has no official prebuilt Linux `x86_64` binary/deb/tarball and genuinely
    requires compiling C/C++, Rust, Go, or Elixir, OR
  - requires AMD ROCm / Strix Halo (`gfx1151`) / XDNA 2 runtime packaging
    (the retained AI/ROCm formulae such as `gufo`, `libosmos`, `crucible`,
    `artlite`, `kyojin`, and `rocm-runtime`).
- **Install directly in `install/<app>-install.sh`** for interpreted, web,
  and wrapper apps — Node.js/pnpm/Next.js, Python/`uv`, PHP, Perl, Java,
  Ruby, Docker Compose stacks, and shell wrappers — and whenever upstream
  ships clean official Debian packages, APT repositories, or static Linux
  binaries/tarballs with checksums. Use the standard ProxmoxVE helpers
  (`setup_uv`, `setup_nodejs`, `setup_php`, `fetch_and_deploy_gh_release`,
  `apt-get`, `setup_docker`, systemd units, and native `/usr/bin/update`
  backup/restore rollback) instead of routing `script_only` packages through
  `homebrew-tap`. Compiled Elixir apps that meet the tap criteria (for
  example `keila` with staged OpenSSL/ncurses/zlib-ng-compat libs) remain in
  `homebrew-tap`; the compiled-project rule takes precedence over the
  interpreted-app rule.

### Mandatory cross-repo order of operations

This procedure applies **only to apps selected for installation through
`homebrew-tap`** (compiled/source-only and AI/ROCm packages). For direct
native installs, skip this section and follow the installer helpers above.

1. **Land and publish in `Heretek-AI/homebrew-tap` first:**
   - Add `Formula/<pkg>.rb`, register `<pkg>` in `pkg/packages.json` (with
     its build/validation flags), and merge to `main`.
   - Merging to `main` automatically triggers `build-standalone.yml`, which
     builds and publishes the immutable `<pkg>-<version>` GitHub Release
     containing `<pkg>-<version>-linux-x86_64.tar.zst`, `SHA256SUMS`, and
     `manifest.json`.
   - Confirm the release actually requested by the installer exists and
     carries all 3 assets before opening or merging the `ProxmoxVE` PR: an
     explicit installer pin needs its `<pkg>-<pin>` release even when it
     differs from the registry version, while installers resolving `latest`
     need the version in `pkg/packages.json`. After a registry version bump
     lands on `main`, wait for `build-standalone.yml` to publish that
     package before running `latest` installs; the short window fails
     closed instead of falling back to a stale release.
2. **Then implement the installer in `Heretek-AI/ProxmoxVE`:**
   - Source `heretek/lib/tap-pkg.func` inside `install/<app>-install.sh`
     (and in the generated `/usr/bin/update` script in `ct/<app>.sh`).
   - Call `tap_pkg_install <pkg> <version> "${TAP_ARCH:-linux-x86_64}"` on
     install and `tap_pkg_update <pkg> <version> "${TAP_ARCH:-linux-x86_64}"`
     on update (with `tap_pkg_rollback <pkg>` on healthcheck failure).
   - Never install Linuxbrew inside an LXC.
   - Reference the companion PR/commit in the PR body as
     `Heretek-AI/homebrew-tap#<pr>` or `Heretek-AI/homebrew-tap@<sha>`.

## Repository layout

| Path | Purpose |
| --- | --- |
| `ct/<app>.sh` | Host-side LXC launcher. First 3 lines set `COMMUNITY_SCRIPTS_URL` to `Heretek-AI/ProxmoxVE` and load `community-scripts/core` (`build.func`). No ASCII banner (core only serves banners for its own catalog). |
| `install/<app>-install.sh` | Guest-side installer run inside the LXC. The `install/<app>-install.sh` exception to the ct bootstrap rule: keeps `COMMUNITY_SCRIPTS_URL` default where present and starts with `source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"` to load the guest contract. Host-side `core/build.func` must not be sourced in the guest, and installers must not load the host-side core files. |
| `vm/<app>-vm.sh` | VM launcher using `community-scripts/core`'s `pve/vm-app.func` (copy `vm/re-agent-vm.sh`). |
| `heretek/lib/tap-pkg.func` | Root-safe standalone package consumer for `Heretek-AI/homebrew-tap` releases (no Linuxbrew). |
| `heretek/scripts/sync_discussions.py` | Polls upstream `community-scripts/ProxmoxVE` `request-script` discussions and mirrors rejected/unanswered requests into Issues. |
| `heretek/scripts/check_tap_manifest.py` | Validates the `homebrew-tap` `manifest.json` contract (schema v1). |
| `heretek/scripts/check_embedded_shell.sh` | Extracts shell heredoc bodies (updaters) from `ct/` + `install/` and ShellChecks them line-aligned. |
| `heretek/scripts/check_sonar_patterns.sh` (+ `.allowlist`) | Local/CI approximations of Sonar S5332/S6506/S131/S7689 + suppression-marker ban (shrink-only allowlist). |
| `heretek/tests/e2e/` | `bootstrap-dockur-pve.sh` + `run-ct-test.sh` unattended E2E harness. |
| `tests/heretek/` | Python unit tests for Heretek scripts, `tap-pkg.func`, contracts, and E2E waivers. |
| `tests/libosmos/` | Fake-flow harness tests; do not break them. |
| `frontend/` | Catalog website (Next.js → GitHub Pages). One JSON per script in `frontend/public/json/<app>.json`. |
| `.agents/skills/` | Canonical agent skills (`.claude/skills`, `.opencode/skills`, `.github/skills` symlink here). |

## `tap-pkg.func` contract

`heretek/lib/tap-pkg.func` consumes `Heretek-AI/homebrew-tap` standalone
release packages (`manifest.json` + `<pkg>-<version>-<arch>.tar.zst` +
`SHA256SUMS`) as root inside an LXC:

- API: `tap_pkg_install <pkg> [version] [arch]`,
  `tap_pkg_update <pkg> [version] [arch]`, `tap_pkg_rollback <pkg>`.
- `[version]` defaults to `latest`, resolved from the manifest. Defaults:
  `TAP_RELEASE_BASE` resolves `<pkg>`'s current version from
  `https://raw.githubusercontent.com/Heretek-AI/homebrew-tap/main/pkg/packages.json`
  and fetches its immutable `<pkg>-<version>` release. Legacy per-package
  bases (`https://github.com/Heretek-AI/homebrew-tap/releases/download/<pkg>-latest`
  or the unset repository default) are translated the same way; custom bases
  (including explicit versioned bases) are used unchanged. The base is
  resolved when install/update runs, so callers may set it after sourcing
  `tap-pkg.func`. Other defaults: `TAP_ROOT` (`/opt`),
  `TAP_CACHE_DIR` (`/var/cache/heretek-tap`), `TAP_ARCH` (mapped from
  `uname -m`; on x86_64 this is `x86_64`, not the published artifact arch
  `linux-x86_64`). Callers must pass `"${TAP_ARCH:-linux-x86_64}"` (or set
  `TAP_ARCH=linux-x86_64` before the call) so manifest lookups and tarball
  names match the published `linux-x86_64` assets.
- Layout: `$TAP_ROOT/<pkg>/versions/<version>-<arch>/`, atomic `current`
  symlink, `.previous` for rollback, `.update.lock` via `flock(2)`.
- Strict allowlist on name/version/arch (`^[a-z0-9][a-z0-9._-]{0,63}$`,
  no `..`, no leading dot). Verifies `SHA256SUMS` first and cross-checks
  against `manifest.json`; mismatch or missing checksum aborts.
- Manifest schema v1 is enforced by `heretek/scripts/check_tap_manifest.py`
  (`schema == 1` is required — there is no `schema_version` alias — plus a
  non-empty `packages` list (`artifacts` accepted as an alias), 64-hex
  lowercase `sha256`, and `file == <name>-<version>-<arch>.tar.zst`
  (`filename` accepted as an alias for `file`)). `tap-pkg.func` also reads
  the per-package versioned shape (`schema_version: 1`, `package`, `latest`,
  `releases[<version>][<arch>]` with `sha256`/`filename`) published on
  immutable `<pkg>-<version>` releases (legacy per-package manifests share
  this shape) for `latest` resolution and the checksum cross-check.
  `check_tap_manifest.py` validates only the repository-wide flat v1
  manifest; per-package versioned manifests are covered by `tap-pkg.func`
  and its tests. `tap-pkg.func` verifies
  `SHA256SUMS` first and cross-checks the manifest `sha256` only when present:
  a valid `SHA256SUMS` entry is accepted even when the manifest has no
  matching checksum; it refuses only when neither source provides one.

## `sync_discussions.py` rules

Polls `community-scripts/ProxmoxVE` `request-script` discussions
(`DIC_kwDONJEens4Cj7x1`) via GraphQL and mirrors **only qualifying rejected
or unanswered** requests into local Issues:

- Stdlib only (`urllib.request`, `json`, `re`); no shell-outs, no pip.
- Match local issues strictly by HTML marker
  (`<!-- upstream-discussion:<number> -->`), never by title.
- Retain closed mirrors' markers (`state=all`) so completed requests are
  never re-mirrored; a landed `ct/<slug>.sh` or `vm/<slug>-vm.sh`
  suppresses creation independently of mirror state.
- Untrusted discussion text flows through JSON only — never into a shell.
- CLI paths (`--fixture`) must resolve inside the working directory.
- Titles are capped at 256 UTF-8 bytes; malformed values degrade safely.
- Never applies `agent:ready` (BillyOutlast-only via `heretek-label-guard.yml`).

## `dockurr/proxmox` unattended E2E harness (4-fix contract)

`heretek/tests/e2e/bootstrap-dockur-pve.sh` and `run-ct-test.sh` enforce
four fixes so scripts run unattended inside a fresh `dockurr/proxmox` guest.
Never remove one without replacing its effect:

1. **`/etc/pve/storage.cfg`**: create `dir: local` (`path /var/lib/vz`,
   `content images,rootdir,vztmpl,iso,backup`).
2. **Loop devices**: `mknod` missing `/dev/loop0..7` (major 7, mode 660).
3. **`securityfs`**: mount at `/sys/kernel/security`, falling back to
   `lxc.apparmor.profile = unconfined` in `/usr/share/lxc/config/common.conf`.
4. **Unattended env contract**: lowercase `mode=default`, `SSH_CLIENT=''`,
   `var_timezone=UTC`, `PHS_SILENT=1`, `TERM=xterm-256color`, `</dev/null`.

- **Readiness probe**: `systemctl is-active pveproxy` + `pct list`. Never
  use `pvecm status` (exits 2 without Corosync on a standalone guest) or
  `pct --version` (invalid command).
- **KVM**: `ubuntu-latest` provides `/dev/kvm` + `/dev/fuse`; preflight
  fails fast if unusable. Never reintroduce `REQUIRE_KVM=N` (TCG emulation
  times out). Self-hosted runner `stx-halo` is offline unless explicitly
  confirmed otherwise.
- **E2E waivers**: `tests/heretek/e2e_waivers.json` is the machine-readable
  source of truth, enforced by `tests/heretek/test_e2e_waivers.py`.

## `agent:ready` guard

`.github/workflows/heretek-label-guard.yml` strips `agent:ready` from any
issue unless `sender.login == "BillyOutlast"` **and**
`sender.id == 172061051`. Never weaken, broaden, or bypass this guard.

## Active workflows

| Workflow | Trigger | Purpose |
| --- | --- | --- |
| `heretek-pr-checks.yml` | PRs to `main` | ShellCheck on PR-touched scripts + pinned `typos` / `lefthook`. |
| `heretek-script-test.yml` | PRs, nightly, manual | Static gates (`tests/heretek`, hermetic rerun, shift-left guards, ShellCheck) + `dockurr/proxmox` E2E. |
| `heretek-frontend.yml` | Push/PR on `frontend/**` | JSON validation + Next.js build + GitHub Pages deploy. |
| `heretek-sync-discussions.yml` | 6-hourly, manual | Mirrors rejected/unanswered upstream script requests into Issues. |
| `heretek-close-discussion.yml` | Push to `main` | Marks referenced discussion answered on PR merge. |
| `heretek-label-guard.yml` | Issue labeled | Enforces BillyOutlast (`172061051`)-only `agent:ready`. |
| `main-health.yml` | Hourly, manual | Runs `tests/heretek` on `main`; opens/closes tracking issue on red/green. |
| `heretek-upstream-sync.yml` | Manual only | Retired daily sync; manual-only fallback if cherry-picking upstream is ever needed. |
| `heretek-sync-standalone.yml` | Manual only | Optional mirror to `Heretek-AI/Heretek-ProxmoxVE` (skips cleanly if `PAT_STANDALONE` is unset). |

## Verification before committing

Run all checks, quote output, and mark anything not run as `not verified`:

```bash
python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v
shellcheck --severity=warning --exclude=SC1090 heretek/lib/tap-pkg.func heretek/tests/e2e/*.sh
git diff --check
```

Never suppress failing checks (no hook bypasses, lint-ignore directives,
skipped tests). Stage explicit repo-relative paths (never `git add .`),
work on a topic branch, and sign off commits (`git commit --signoff`).

## Skills

Canonical skills live in `.agents/skills/<name>/SKILL.md`:
- `heretek-pve-dev` — PVE script development, `tap-pkg.func`, and E2E workflow
- `cross-repo-contract-check` — `ProxmoxVE` ↔ `homebrew-tap` contract verification
- `evidence-pr`, `security-review`, `hygiene-and-workflow-audit`, `ocr-thread-resolution`
