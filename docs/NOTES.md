# Greenfield Software Factory — Ground Truth & Milestone Log

> Running log of verified host facts, live discrepancies, spikes, and milestone evidence.
> Never records secret values. All timestamps UTC unless noted.

## M0 — Ground-Truth Spike & Sacred Asset Backup (2026-12-25)

### Host ground truth (captured `2026-12-25T00:38Z`, rechecked `00:41Z`)

```text
$ hostname
evileye
$ pveversion
pve-manager/9.3.1/4cbab754a7da645d (running kernel: 7.0.14-36-pve)
$ free -h
               total        used        free      shared  buff/cache   available
Mem:           123Gi        19Gi        82Gi       3.1Gi        25Gi       104Gi
Swap:          8.0Gi       1.7Gi       6.3Gi
$ pvesm status
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        98497780        29213500        64234732   29.66%
local-lvm     lvmthin     active      3746553856       923525525      2823028330   24.65%
$ pvesh get /cluster/nextid
100
```

Storage pools verified live:

| Pool | Type | Content | Notes |
| --- | --- | --- | --- |
| `local` | dir | ISO, vztmpl, backups, snippets | `/var/lib/vz` |
| `local-lvm` | lvmthin | rootdir, images | thin LVM for LXC rootfs and VM disks |

```text
$ ls -la /var/lib/vz/template/cache/
total 1999320
drwxr-xr-x 2 root root      4096 Dec 23 17:54 .
drwxr-xr-x 4 root root      4096 Oct 23 07:36 ..
-rw-r--r-- 1 root root  83319024 Sep 30  2025 almalinux-10-default_20250930_amd64.tar.xz
-rw-r--r-- 1 root root   3460064 Nov  5 05:03 alpine-3.24-default_20261105_amd64.tar.xz
-rw-r--r-- 1 root root 145902106 Apr 20  2026 archlinux-base_20260420-1_amd64.tar.zst
-rw-r--r-- 1 root root  86540368 Jul 12 23:11 centos-10-stream-default_20260713_amd64.tar.xz
-rw-r--r-- 1 root root 343736320 Dec 12 16:32 debian-13-genericcloud-amd64.qcow2
-rw-r--r-- 1 root root 407306240 Oct 24 16:27 debian-13-nocloud-amd64.qcow2
-rw-r--r-- 1 root root 129954319 Jul 14 10:37 debian-13-standard_13.6-1_amd64.tar.zst
-rw-r--r-- 1 root root 115968289 Sep 11  2024 devuan-5.0-standard_5.0_amd64.tar.gz
-rw-r--r-- 1 root root  96761508 Jan 15  2026 fedora-43-default_20260115_amd64.tar.xz
-rw-r--r-- 1 root root 246514916 May  8  2025 gentoo-current-openrc_20250508_amd64.tar.xz
-rw-r--r-- 1 root root 120295052 May  7  2025 openeuler-25.03-default_20250507_amd64.tar.xz
-rw-r--r-- 1 root root  41811636 Jan 15  2026 opensuse-16.0-default_20260116_amd64.tar.xz
-rw-r--r-- 1 root root  84067256 Sep 30  2025 rockylinux-10-default_20251001_amd64.tar.xz
-rw-r--r-- 1 root root 141589318 May  7  2024 ubuntu-24.04-standard_24.04-2_amd64.tar.zst

$ ls -la /var/lib/vz/template/iso/
total 3532500
drwxr-xr-x 2 root root       4096 Dec 23 09:04 .
drwxr-xr-x 4 root root       4096 Oct 23 07:36 ..
-rw-r--r-- 1 root root 1809186816 Dec 23 09:04 proxmox-ve_9.3-1-auto.iso
-rw-r--r-- 1 root root 1808074752 Dec 23 09:00 proxmox-ve_9.3-1.iso

$ ls -la /srv/pve-cache/vztmpl
# 13 system templates, including the only Debian 12 template on the host:
#   debian-12-standard_12.12-1_amd64.tar.zst (123731847 bytes)
#   debian-13-standard_13.6-1_amd64.tar.zst (129954319 bytes)
#   ubuntu-24.04-standard_24.04-2_amd64.tar.zst (141589318 bytes)
#   alpine-3.24-default_20261105_amd64.tar.xz (3460064 bytes) + 9 others

$ pct list
VMID       Status     Lock         Name
102        running                 identity
104        running                 ai-gateway
106        running                 ops-soc
115        running                 vintagestory
116        running                 vpn-egress
120        running                 dns
121        running                 caddy
122        running                 gitea
123        running                 patchmon
124        stopped                 factory-control
125        running                 mcphub
126        stopped                 factory
136        running                 headscale

$ qm list
      VMID NAME                 STATUS     MEM(MiB)   BOOTDISK(GiB) PID
       110 k3s-obot             stopped    16384             64.00 0
       141 factory-pve          stopped    16384            100.00 0
       142 factory-pve-2        stopped    16384            100.00 0
       143 factory-pve-3        stopped    16384            100.00 0
       144 factory-pve-4        stopped    16384            100.00 0
       145 factory-pve-5        stopped    16384            100.00 0
       146 factory-pve-6        stopped    16384            100.00 0
       147 factory-pve-7        stopped    16384            100.00 0
       148 factory-pve-8        stopped    16384            100.00 0
```

### Live discrepancies vs prompt / stale notes

- Legacy factory guests (`124`, `126`, `141–148`) were **already stopped** when this run began. PVE task history timestamps the stops to `2026-12-25T00:24:39Z` (before M1 started). They still exist and must be destroyed in M1.
- `/root/.config/heretek-factory/` does not exist on the host. GitHub App material lives at `/root/.config/heretek-admin/factory-github-app.env` and `/root/.config/heretek-admin/factory-github-app.pem`; LXC 124 had a second copy under `/root/.config/heretek-factory/` and `/etc/factory-control/`.
- GitHub App `heretek-factory` is still installed on the org (`app_id=6373613`, installation `196833900`, `repository_selection=selected`).
- LXC 124 is `factory-control` (`192.168.31.75`), LXC 126 is `factory` (`192.168.31.74`) — existing PVE IDs. Greenfield uses `150–153`, currently unallocated; `pvesh get /cluster/nextid` returns 100, so all create commands must pass explicit VMIDs.
- `/var/lib/vz/template/cache/` lacks Debian 12; `/srv/pve-cache/vztmpl/` holds `debian-12-standard_12.12-1_amd64.tar.zst` plus 12 other templates. Existing PVE directory mappings: `vztmpl-cache` -> `/srv/pve-cache/vztmpl`, `tap-pkg-cache` -> `/srv/pve-cache/tap-pkg`.
- A prebuilt `proxmox-ve_9.3-1-auto.iso` already exists, but its embedded answer file is hard-coded for legacy VM 141 (`fqdn=factory-pve`, `10.99.0.141/24`, MAC `bc241153fccc`, host key `root@evileye-factory`). New answer files/ISOs are required for 152 and 153.
- `npm` was not installed on the host. `corepack` 0.24.0 exists; `corepack enable npm` exposed `/usr/bin/npm` (12.2.3; warns it does not officially support Node v20.19.2 but works). Host Node is `v20.19.2`, Python `3.13.5`, `uv` absent.
- Current `sandbox_iso` nftables (`/etc/nftables.d/sandbox-iso.nft`) allows only Caddy `.40` and legacy control `.75` inbound to `.141` and blocks all LAN/Tailnet from `10.99.0.0/24`. M2 must add narrow host-firewall rules for `150 -> 151/152/153:22`, `151 -> 150` Hatchet, `151 -> 104:20128`, workers on `152/153 -> 150` Hatchet, and per-host egress lockdown for `151`; otherwise the M2 acceptance checks cannot pass.
- Auto-install ISO inspection (password hash redacted) confirmed `proxmox-auto-install-assistant` works and ISO fetch mode is embedded `iso`.

### Preserved frontend

Copied from `0a1fe67328bddad223b8a80440a1a4728b6e195b` into `/tmp/factory-spike/preserved-frontend/`:

- `frontend/` (Next.js `16.4.6`, App Router static export, `output: "export"`, `basePath: "/ProxmoxVE"`, `trailingSlash: true`, React `19.2.3`, Tailwind `3.4.17`)
- `.github/workflows/heretek-frontend.yml` (JSON validation, Bun install `--frozen-lockfile`, `bun run build`, Pages deploy of `frontend/out`)

Exact verified build command and result in `/tmp/factory-spike/preserved-frontend/frontend`:

```text
$ npm --version
12.2.3
$ npm ci && npm run build
... exit=0
✓ Generating static pages using 20 workers (461/461) in 2.5s
```

(Initial run used `corepack npm ci` / `corepack npm run build`; after `corepack enable npm`, the exact `npm ci && npm run build` sequence was rerun and exited `0`.)

Verified data loading paths:

- `frontend/src/lib/catalog.ts`: `const jsonDir = path.resolve("public/json")`; loads `metadata.json`, `github-versions.json`, and every other `public/json/*.json` as a `Script` at **build time**; skip set is `metadata.json`, `version.json`, `versions.json`, `github-versions.json` (so `status.json` must be added to `skipFiles` or it will be parsed as an app).
- `frontend/src/lib/script-meta.ts`: metadata links point to `frontend/public/json/<slug>.json`.
- Static copy / API routes read `public/json` at build (`src/app/api/{categories,versions,github-versions}/route.ts`).
- New `frontend/public/json/status.json` therefore has to be read explicitly by UI code and excluded from the generic catalog scan.

### Upstream + working repos

- `community-scripts/ProxmoxVE` cloned to `/tmp/factory-spike/upstream-pve`; live `main` at clone time: `98941eedd1b2df7574825d91a776dcb6191abb4c`.
- Working repo: `/root/work/greenfield/ProxmoxVE` (branch `feat/greenfield-v2` from `0a1fe673`).
- Local + remote archive branch `archive/legacy-v1`:

```text
$ git rev-parse archive/legacy-v1
0a1fe67328bddad223b8a80440a1a4728b6e195b
$ git rev-parse HEAD
0a1fe67328bddad223b8a80440a1a4728b6e195b
```

- Working repo for tap: `/root/work/greenfield/homebrew-tap` (main `a37f9f9e0bd907f4732d1cb33639b8114b36ac5c`; `feat/decouple-proxmoxve` created in M4).

### Sacred asset backups

Created `/root/.config/heretek-admin/greenfield-backup/` (`0700` dir, `0600` files; contents not logged):

- `factory-github-app.env`, `factory-github-app.pem` (host GitHub App credentials)
- `factory-vm141-canvas.env`, `factory-vm141-omniroute.env` (scoped OmniRoute key env; values never printed)
- `lxc124/root-config/heretek-factory/{app.env,app.pem}` and `lxc124/etc-factory-control/{automation.env,runner.env,server.env}` — copied from mounted LXC 124 rootfs before destroy, then unmounted.
- `omniroute-factory-key-metadata.json` — non-secret metadata read-only from LXC 104 `/opt/ai-gateway/data/storage.sqlite` (`api_keys` table, secret columns excluded):
  - `factory-vm141` id `0337e921-832a-4c3c-85ea-3740784c713a`: active, `model_access_mode=restricted`, `allowed_models=[]`, `allowed_combos=["factory"]`, `scopes=["self:usage"]`.
  - `factory-vm141-canvas` id `fd0f232b-da4d-408f-a8bc-565d370e8996`: active, restricted to combo `factory`, `allow_auto_combos=1`.

### Open questions / next verification

- Verify `omk` install/flags and OpenCode v2 availability (research spike running under `/tmp/factory-spike/research-omk/`).
- Verify Hatchet Lite compose, ports, auth, and `hatchet-sdk` v1 API syntax (research spike running under `/tmp/factory-spike/research-hatchet/`).
- Verify upstream vs legacy deltas and tap structure (analysis under `/tmp/factory-spike/repo-analysis.md`).

## M1 — Decommission Legacy Factory Nodes (2026-12-25T00:45Z)

All legacy factory guests were stopped before M1 (PVE task history `2026-12-25T00:24:39Z`); M1 destroyed them with `--purge` after saving configs to `greenfield-backup/legacy-configs/`.

Executed:

- `pct destroy 124 --purge` (removed `vm-124-disk-0`), `pct destroy 126 --purge` (removed `vm-126-disk-0`).
- `qm destroy 141 --purge` through `qm destroy 148 --purge` (removed `vm-141-disk-0` + snapshot `snap_vm-141-disk-0_clean`, and `vm-142`..`vm-148` disks).
- Deleted legacy OpenCode automation `aut_2a9e173b6001jj4FPrhFaBkQr2` (`Factory Soak Monitor`, was active); `automation.list` now returns `[]`.
- Removed `/etc/cron.d/factory-control-backup`; archived `/usr/local/bin/backup-factory-control.sh*` under `greenfield-backup/`. No references remain in `/etc/cron*`, `/etc/systemd/system`, or `/usr/local/bin`.
- Removed stale per-guest firewall files `124.fw`, `126.fw` and their backups.
- Did **not** touch VM 110 (`k3s-obot`, stopped, non-factory) or any production LXC.

Post-M1 verification:

```text
$ pct list
102 identity running; 104 ai-gateway running; 106 ops-soc running; 115 vintagestory running;
116 vpn-egress running; 120 dns running; 121 caddy running; 122 gitea running; 123 patchmon running;
125 mcphub running; 136 headscale running

$ qm list
      VMID NAME                 STATUS     MEM(MiB)   BOOTDISK(GiB) PID
       110 k3s-obot             stopped    16384             64.00 0

$ free -h
               total        used        free      shared  buff/cache   available
Mem:           123Gi        22Gi        78Gi       6.0Gi        29Gi       101Gi
Swap:          8.0Gi       1.7Gi       6.3Gi

$ pvesm status
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        98497780        29587756        63860476   30.04%
local-lvm     lvmthin     active      3746553856       471316475      3275237380   12.58%
```

Memory note: because legacy nodes were already stopped before M1, their guest RAM had already been returned by the time of M0 (`104Gi` available). M1's direct reclaim is disk: thin-LVM allocation fell from `923525525 KiB` to `471316475 KiB` (~452.2 GB / 431 GiB allocated), and `local-lvm` utilization dropped `24.65% -> 12.58%`. Available RAM after M1 is `101Gi`; production LXCs all remain `running`.

> Legacy pre-greenfield notes from `0a1fe673` are preserved verbatim in `docs/NOTES-archive-v1.md`.
