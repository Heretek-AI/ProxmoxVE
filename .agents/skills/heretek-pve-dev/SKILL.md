---
name: heretek-pve-dev
description: Development workflow for Heretek-AI/ProxmoxVE — independent fork rules, two-repo ProxmoxVE <-> homebrew-tap packaging flow, adding LXC/VM scripts, tap-pkg.func, sync_discussions.py, dockurr/proxmox E2E harness, and agent:ready guard. Use whenever editing, reviewing, or verifying work in Heretek-AI/ProxmoxVE.
license: MIT
compatibility: opencode claude codex copilot
metadata:
  audience: maintainers-and-agents
  workflow: heretek-pve-dev
  opencode/slash: "true"
---

# Heretek PVE Development

Canonical detail lives in `AGENTS.md`. This skill is the operational
checklist; `AGENTS.md` wins on any conflict.

## 1. Repository posture

- `Heretek-AI/ProxmoxVE` is **independent** of `community-scripts/ProxmoxVE`
  (no daily upstream sync, no upstream-file edit ban).
- Still imports rejected/unanswered upstream script requests via
  `heretek/scripts/sync_discussions.py`.
- Never commit machine-local paths (home/scratch directories).

## 2. Decide: `homebrew-tap` package vs. direct install

`Heretek-AI/homebrew-tap` is a Linux `x86_64`-only build factory for genuinely
compiled projects and AMD ROCm / Strix Halo (`gfx1151`) / XDNA 2 AI stacks.
Its CI gate (`test_no_unallowlisted_script_only_packages`) rejects new
`script_only: true` entries outside the explicit legacy allowlist
(`artlite`, `kyojin`, `keila`).

Before writing `install/<app>-install.sh`, decide how the app is installed:

- **Use `Heretek-AI/homebrew-tap` (`tap_pkg_install`)** only when upstream has
  no official prebuilt Linux `x86_64` binary/deb/tarball and genuinely
  requires compiling C/C++, Rust, Go, or Elixir, OR requires AMD ROCm /
  Strix Halo (`gfx1151`) / XDNA 2 runtime packaging (the retained AI/ROCm
  formulae such as `gufo`, `libosmos`, `crucible`, `artlite`, `kyojin`, and
  `rocm-runtime`).
  - **Order of operations:** Land `Formula/<pkg>.rb` + `pkg/packages.json`
    in `Heretek-AI/homebrew-tap` **first**, wait for `build-standalone.yml`
    on `main` to publish the immutable `<pkg>-<version>` GitHub Release
    requested by the installer (`manifest.json`, `SHA256SUMS`,
    `<pkg>-<version>-linux-x86_64.tar.zst`) for the registered version or an
    explicit pin, **then** open the `ProxmoxVE` PR.
  - Use `cross-repo-contract-check` to verify the release assets and
    package name match before merging.
- **Install directly in `install/<app>-install.sh`** for interpreted, web,
  and wrapper apps — Node.js/pnpm/Next.js, Python/`uv`, PHP, Perl, Java,
  Ruby, Docker Compose stacks, and shell wrappers — and whenever upstream
  ships clean official `.deb`/APT packages or checksummed static Linux
  binaries/tarballs. Use the standard ProxmoxVE helpers (`setup_uv`,
  `setup_nodejs`, `setup_php`, `fetch_and_deploy_gh_release`, `apt-get`,
  `setup_docker`, systemd units, and native `/usr/bin/update`
  backup/restore rollback). Compiled Elixir apps that meet the tap criteria
  (for example `keila` with staged OpenSSL/ncurses/zlib-ng-compat libs)
  remain in `homebrew-tap`; the compiled-project rule takes precedence over
  the interpreted-app rule.

## 3. Adding or updating a script

1. Copy a clean Heretek pair (e.g., `ct/ztnet.sh` + `install/ztnet-install.sh`,
   or a `tap-pkg.func`-backed pair; for VMs copy `vm/re-agent-vm.sh`).
2. `ct/<app>.sh`: keep the first 3 lines fixed (`COMMUNITY_SCRIPTS_URL`
   defaulting to `Heretek-AI/ProxmoxVE`, then the two `community-scripts/core`
   loads). No ASCII banner.
3. `install/<app>-install.sh`: runs inside the guest via
   `source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"`. Never source host-side
   `core/build.func`.
4. Add `frontend/public/json/<app>.json` (VM: `<app>-vm.json`, `type: "vm"`).
5. If using `tap-pkg.func`:
   - Never install Linuxbrew inside the LXC.
   - Use `tap_pkg_install <pkg>`, `tap_pkg_update <pkg>`, and
     `tap_pkg_rollback <pkg>`.
   - Verify package name matches `pkg/packages.json` in `homebrew-tap`.

## 4. `sync_discussions.py` rules

- Stdlib only; untrusted text via JSON only (never interpolated into shell).
- Match strictly by `<!-- upstream-discussion:<n> -->`, never by title.
- Mirrors only qualifying rejected or unanswered upstream requests; retains
  closed mirrors' markers (`state=all`) so landed scripts are never
  re-mirrored.
- Cap generated titles at 256 UTF-8 bytes; CLI paths stay inside cwd.
- Never applies `agent:ready`.

## 5. `dockurr/proxmox` E2E harness (4-fix contract)

Keep all four fixes intact:
1. `/etc/pve/storage.cfg` (`dir: local`, `/var/lib/vz`).
2. `/dev/loop0..7` `mknod` (major 7, mode 660).
3. `securityfs` mount with `lxc.apparmor.profile = unconfined` fallback.
4. Unattended env contract: lowercase `mode=default`, `SSH_CLIENT=''`,
   `var_timezone=UTC`, `PHS_SILENT=1`, `TERM=xterm-256color`, `</dev/null`.

- Readiness probe MUST be `systemctl is-active pveproxy` + `pct list`
  (never `pvecm status` — it exits 2 without Corosync — and never
  `pct --version`).
- Never reintroduce `REQUIRE_KVM=N`.

## 6. `agent:ready` guard

`.github/workflows/heretek-label-guard.yml` authorizes only `BillyOutlast`
with immutable sender id `172061051`. Never weaken or bypass it.

## 7. Verify, then commit

```bash
python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v
shellcheck --severity=warning --exclude=SC1090 heretek/lib/tap-pkg.func heretek/tests/e2e/*.sh
bash heretek/scripts/check_embedded_shell.sh ct/<app>.sh install/<app>-install.sh
bash heretek/scripts/check_sonar_patterns.sh ct/<app>.sh install/<app>-install.sh frontend/public/json/<app>.json
git diff --check
```

Fix root causes; never suppress checks. Stage explicit repo-relative paths
on a topic branch and sign off commits (`git commit --signoff`).
