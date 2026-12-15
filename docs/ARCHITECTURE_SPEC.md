# Architecture & Cross-Repo Contract Spec: `Heretek-AI/ProxmoxVE` Rebuild

## 1. Goals

1. **Upstream Sync & Compatibility (`community-scripts/ProxmoxVE` + `community-scripts/core`):**
   - Preserve `docs/FORK.md` ("never edit an upstream file").
   - Fix `.github/workflows/heretek-upstream-sync.yml` (`actions/checkout` SHA pin) so daily merges from `community-scripts/ProxmoxVE` run cleanly and drop legacy `misc/`.
2. **Upstream Request-Script Monitor (`heretek-sync-discussions.yml`):**
   - Poll `community-scripts/ProxmoxVE` `request-script` discussions (`categoryId: DIC_kwDONJEens4Cj7x1`) every 6 hours via GitHub GraphQL (`GITHUB_TOKEN`).
   - Import **all open** requests into `Heretek-AI/ProxmoxVE` Issues with deterministic HTML marker `<!-- upstream-discussion:<number> -->` and structured body fields parsed from `.github/DISCUSSION_TEMPLATE/request-script.yml`.
   - Attach status/eligibility labels (`upstream-request`, `upstream-eligible`, `upstream-ineligible`, `upstream-deferred`, `upstream-wontdo`).
   - Auto-close local Issues when `ct/<slug>.sh` or `vm/<slug>-vm.sh` lands on `main`, OR when the upstream discussion is closed/answered.
3. **Standalone Tap Package Consumption (`heretek/lib/tap-pkg.func`):**
   - Consume `Heretek-AI/homebrew-tap` GitHub Release `manifest.json` + `.tar.zst` + `SHA256SUMS` as `root` inside LXCs with SHA256 verification, atomic `/opt/<pkg>/current` swap, `flock` locking, and `tap_pkg_rollback`.
4. **Automated `dockur/proxmox` E2E Testing Suite (`heretek-script-test.yml` + `heretek/tests/e2e/`):**
   - Hybrid runner model:
     - **PRs:** Static gates (`shellcheck`, `shfmt`, JSON schema, cross-repo `manifest.json` check) + lightweight `dockur/proxmox` LXC E2E test (`create -> service/port probe -> /usr/bin/update -> teardown`) on `ubuntu-latest`.
     - **Nightly / `/test` / `self-hosted`:** Heavy/GPU scripts and full matrix.

## 2. Non-Goals

- Modifying any upstream-owned file (`ct/`, `install/`, `vm/`, `.github/workflows/*.yml` not prefixed `heretek-`).
- Mirroring upstream discussion comments into local Issues (title/labels/state only).
- Running `dockur/proxmox` against bare-metal host PVE guests.

## 3. `dockur/proxmox` Unattended Harness Contract (Verified in Spike 2)

To run `community-scripts/core` `ct/*.sh` scripts unattended inside `dockurr/proxmox` without hanging on `whiptail`, `losetup`, `storage.cfg`, or AppArmor:

1. **Container Bootstrap:**
   - `--privileged` with `/dev/kvm` (or `REQUIRE_KVM=N` for LXC-only), `/dev/fuse`.
   - Initialize `/etc/pve/storage.cfg` (`dir: local` -> `/var/lib/vz`, `content images,rootdir,vztmpl,iso,backup`).
   - Ensure `/dev/loop0..7` exist (`mknod -m 660 /dev/loop$i b 7 $i`).
   - Mount `securityfs` at `/sys/kernel/security` (or set `lxc.apparmor.profile = unconfined` if kernel lacks securityfs).
2. **Unattended Env Vars:**
   - `mode=default` (**MUST be lowercase** — `ui/menu.func` reads `${mode:-${1:-}}`)
   - `PHS_SILENT=1`
   - `TERM=xterm-256color` (avoid `dumb` / `tput` failure)
   - `SSH_CLIENT=""` (avoid `set -u` unbound error in `core/core.func:873`)
   - `var_timezone=UTC` (avoid `Etc/*` or empty `timedatectl` failure in `pct_timezone`)
   - `var_cpu`, `var_ram`, `var_disk`, `var_brg=vmbr0`, `var_net=dhcp`, `var_unprivileged=1`, `var_verbose=yes`
   - Redirect stdin `</dev/null`.

## 4. Security Model

- `heretek/scripts/sync-discussions.py` passes all untrusted discussion titles/bodies via JSON/stdin or Python `subprocess.run([...], shell=False)` — **zero shell interpolation**.
- `heretek-sync-discussions.yml` uses only `GITHUB_TOKEN` (`issues: write`, `contents: read`).
- `heretek-script-test.yml` uses `pull_request` (not `pull_request_target` with secrets) for PRs, with zero secrets exposed to PR code.

## 5. Decisions Log

| # | Decision | Choice | Rationale |
| :--- | :--- | :--- | :--- |
| D1 | Upstream sync | Keep `FORK.md` Heretek-owned-files daily merge; fix SHA pin | Zero merge conflicts (verified in Spike 4: 802 files, 0 conflicts) |
| D2 | Discussion scope | Import all open `request-script` discussions with eligibility labels | Captures niche/new AI tools upstream rejects while keeping queue filterable |
| D3 | Discussion cadence & auth | Scheduled every 6h + `workflow_dispatch`, `GITHUB_TOKEN`, title/labels/state only | Zero extra secrets, low noise |
| D4 | Tap consumption | `heretek/lib/tap-pkg.func` consuming `manifest.json` + `.tar.zst` | Root-safe, atomic, zero Linuxbrew inside LXCs |
| D5 | E2E runner model | Hybrid (`ubuntu-latest` for PRs + `self-hosted` for heavy/nightly) | Fast PR feedback without host coupling |
| D6 | PR test depth | Static gates + `dockur/proxmox` create/probe/update/teardown | Catches real install and `update_script()` regressions on every PR |
