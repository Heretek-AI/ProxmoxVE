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

> Legacy pre-greenfield notes from `0a1fe673` are preserved verbatim in `docs/NOTES-archive-v1.md`.

## M0 Open Questions — Resolved by Spikes

- OMK/OpenCode facts: `/tmp/factory-spike/research-omk/REPORT.md` (OMK v3.1.6, OpenCode v2.6.7; npm OMK under Node 26 required for working runtime fetch).
- Hatchet facts: `/tmp/factory-spike/research-hatchet/REPORT.md` (Lite v0.123.4, HTTP/UI 8888, gRPC 7077, health 8733; `hatchet-sdk` 2.3.0, not 1.x).
- Upstream vs legacy & tap structure: `/tmp/factory-spike/repo-analysis.md` (upstream `98941eed`: 751 `ct/*.sh`, 737 `install/*-install.sh`, 17 OS base templates; tap has 39 formulae, 32 assessment docs).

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

## M2 — Greenfield 4-Node Stack (2026-12-25T01:10Z)

### Provisioned guests (explicit VMIDs)

| VMID | Type | Hostname | IP / MAC | Resources | Notes |
| --- | --- | --- | --- | --- | --- |
| 150 | LXC | `factory-core` | `192.168.31.150`, `BC:24:11:50:00:50` (vmbr0); Tailnet `100.64.0.20` (`tag:monitoring`) | 2 vCPU / 4 GiB / 40 GiB / swap 1 GiB | Debian 13.6 unprivileged, `nesting=1,keyctl=1`, TUN passthrough, onboot 1 |
| 151 | LXC | `factory-agent` | `10.99.0.151`, `BC:24:11:50:00:51` (vmbr2 only) | 4 vCPU / 8 GiB / 60 GiB / swap 2 GiB | Debian 13.6 unprivileged, `nesting=1,keyctl=1`, onboot 1; strict egress |
| 152 | VM | `pve-test-fast` | `10.99.0.152`, `BC:24:11:50:00:52` (vmbr2 only) | 10 vCPU / 24 GiB / 200 GiB thin | Nested Proxmox VE 9.3.1, kernel `7.0.14-30-pve`, `cpu: host`, onboot 1 |
| 153 | VM | `pve-test-slow` | `10.99.0.153`, `BC:24:11:50:00:53` (vmbr2 only) | 6 vCPU / 16 GiB / 200 GiB thin | Nested Proxmox VE 9.3.1, kernel `7.0.14-30-pve`, `cpu: host`, onboot 1 |

- `pvesh get /cluster/nextid` returned `100`; every create used an explicit VMID.
- `vmbr2` DHCP reservations for `10.99.0.151–153` were added to `/etc/dnsmasq.d/vmbr2-sandbox.conf` (backup in `greenfield-backup/dnsmasq-vmbr2-sandbox.conf.pre-greenfield`); stale `.141–148` reservations removed; `dnsmasq` restarted.
- LXC 150 has no automatic route to `10.99.0.0/24`. Installed `/usr/local/sbin/vmbr2-route.sh` + `/etc/systemd/system/vmbr2-route.service` (`ip route replace 10.99.0.0/24 via 192.168.31.147 dev eth0`); verified route present after restart.
- `/etc/update-lxcs.conf` updated to `EXCLUDE=100,102,108,123,150,151` (backup saved) so blind nightly updates do not touch the factory stack.

### Tooling installed

LXC 150 (`factory-core`):

```text
Docker version 29.10.2, build 57d3ebd
Docker Compose version v5.8.1
uv 0.14.0 (x86_64-unknown-linux-gnu)
Python 3.13.5
```

Installed from official Docker apt repo (signed keyring); `uv` via official installer to `/usr/local/bin`. Tailscale `1.106.6` static binaries from `pkgs.tailscale.com` (tarball SHA-256 verified `c5913f5e...`) with `tailscaled.service`; joined Headscale at `https://hs.heretek.one` as `factory-core` (`100.64.0.20`, `tag:monitoring`, `accept-dns=false`). Note: `tailscale up` with both a tagged Headscale preauth key and explicit `--advertise-tags=tag:monitoring` was rejected (`requested tags ... invalid or not permitted`); re-running with `--reset` and omitting `--advertise-tags` (tags come from the key) succeeded. Preauth key was passed via a root-only temp file (`--auth-key=file:...`) then deleted; no key logged.

LXC 151 (`factory-agent`) — egress locked, so artifacts were downloaded and checksum-verified on the host, then pushed:

```text
node v26.15.1        (official linux-x64 tarball, SHASUMS256 OK; npm 11.21.3)
bun 1.5.0            (GitHub release zip SHA-256 OK)
opencode v2.6.7      (anomalyco/opencode release tarball SHA-256 OK, /usr/local/bin/opencode)
omk 3.1.6            (open-multi-agent-kit npm dist installed under Node v26; /usr/local/bin/omk wrapper)
Python 3.13.5, git 2.47.3, bubblewrap 0.12.0, openssh-server
```

System user `factory` created (`/home/factory`, `/srv/factory/worktrees`). `bwrap --die-with-parent --new-session --unshare-all --ro-bind / / --proc /proc --dev /dev ...` succeeds as `factory`.

Verified model endpoint and headless tools as `factory` (secrets never printed):

- Scoped OmniRoute key `factory-vm141-canvas` seeded to `/etc/factory-ai/omniroute.env` (`root:factory`, `0640`) as `OMNIROUTE_API_KEY` (backed-up env value; key metadata restricted to combo `factory`).
- OpenCode config `/home/factory/.config/opencode/opencode.json` uses native V2 `providers.omniroute` with `settings.baseURL = http://127.0.0.1:20128/v1` and `{env:OMNIROUTE_API_KEY}`.
- OMK config `/home/factory/.omk/agent/models.json` uses `baseUrl = http://127.0.0.1:20128/v1`, `api = openai-completions`, `apiKey = $OMNIROUTE_API_KEY`, model `factory`; settings default `omniroute/factory`.
- Loopback proxy `omniroute-local-proxy.service` (`/usr/local/lib/factory/omniroute_proxy.py`, stdlib asyncio, runs as `factory`, listens `127.0.0.1:20128` -> `192.168.31.64:20128`). Reason: OMK provider origin policy rejects `http://` non-loopback and private IPs (`url-scheme-unsupported` / `address-policy-blocked`), while sandbox_iso permits the agent only to reach OmniRoute on 104.
- Spikes:
  - `omk provider doctor omniroute --model factory --probe-model factory` → `ok` (HTTP 200 model probe).
  - OMK standalone binary `3.1.6` runtime prompts failed with OpenAI SDK `Connection error.` (24ms/1ms) with no TCP connection observed even through loopback; switched to npm distribution `open-multi-agent-kit@3.1.6` executed by Node `v26.15.1`. `omk -p --no-tools --provider omniroute --model factory "Reply with exactly OK..."` → `OK`, rc `0`; `omk doctor --json` → `ok: true` (tools warn: `fd`, `rg` missing).
  - `opencode run --standalone --auto --archived --format json --model omniroute/factory "Reply with exactly OK..."` → final text `OK`, rc `0`; `opencode --standalone models` lists `omniroute/factory`.
  - Required minimal env for factory: `HOME=/home/factory` and cwd `/home/factory`; inherited root XDG/cwd caused standalone spawn EACCES in early test.

### Sandbox networking / firewall changes (host `evileye`)

- Backed up `/etc/nftables.d/sandbox-iso.nft`; replaced legacy `.141`/`.75` rules with greenfield rules and validated via `nft -c -f`:
  - Inbound to sandbox: only `192.168.31.150 -> 10.99.0.151/152/153:22` (plus established); all other routed traffic to `10.99.0.0/24` dropped.
  - Sandbox -> Hatchet on core: `10.99.0.0/24 -> 192.168.31.150` TCP `{7077,8888}` allowed.
  - LXC 151 strict allowlist: OmniRoute `192.168.31.64:20128` (SNAT to host `192.168.31.147` in postrouting so LXC 104 can reply without a vmbr2 route), GitHub HTTPS (`github_egress_v4` interval set of 158 IPv4 CIDRs from live `https://api.github.com/meta` `git+api+web+hooks`, snapshot 2026-12-25), plus Hatchet/DNS; everything else from `.151` dropped before the generic sandbox rules. `152/153` retain generic internet 80/443 for template/package downloads.
  - Verified from 151: `github.com:443` connects, `example.com:443` and `1.1.1.1:443` time out, `192.168.31.64:20128` HTTP 401 unauthenticated (reachable), `192.168.31.150:8888` connects to a temporary listener.
- Narrow production firewall allow added to `/etc/pve/firewall/104.fw` (backup `104.fw.pre-greenfield`): `IN ACCEPT -source 192.168.31.147 -p tcp -dport 20128` for the SNATed factory-agent path. No LXC 104 service was modified or restarted.
- Created `/etc/pve/firewall/150.fw`: `policy_in DROP`, `policy_out ACCEPT`; allows Caddy `.40 -> 8888`, LAN/Tailnet SSH, sandbox `10.99.0.0/24 -> 7077/8888`, ICMP, UDP 41641. `pve-firewall restart` applied; all production LXCs remained running.

### Nested Proxmox VMs

- Built answer files (`greenfield-backup/nested-pve/*-answer.toml`, `0600`) and auto-install ISOs (`/var/lib/vz/template/iso/proxmox-ve_9.3-1-pve-test-{fast,slow}-auto.iso`) with `proxmox-auto-install-assistant prepare-iso` (answer files validated; temp staging dirs must exist before running). Random nested root passwords stored only in `greenfield-backup/nested-pve-root.env` (`0600`, not logged).
- SSH key `/root/.ssh/id_ed25519_factory` generated on 150 and embedded in both answer files; 150 `/root/.ssh/config` aliases `factory-agent`, `pve-test-fast`, `pve-test-slow`; authorized key added to 151.
- Both nested nodes installed Proxmox VE 9.3.1 and booted; `pct list` shows `0` CTs on each; pre-downloaded templates via `pveam download local` (checksum verified) on both:
  - `debian-12-standard_12.12-1_amd64.tar.zst`
  - `debian-13-standard_13.6-1_amd64.tar.zst`
  - `ubuntu-24.04-standard_24.04-2_amd64.tar.zst`
  - `alpine-3.24-default_20261105_amd64.tar.xz`

### M2 acceptance evidence

```text
$ pct exec 150 -- for h in factory-agent pve-test-fast pve-test-slow; do ssh -o BatchMode=yes $h "echo ssh-ok $(hostname) $(id -un)"; done
ssh-ok factory-agent root
ssh-ok pve-test-fast root
ssh-ok pve-test-slow root

$ ssh pve-test-fast 'pveversion; pct list | tail -n +2 | wc -l; pveam list local | tail -n +2 | wc -l'
pve-manager/9.3.1/4cbab754a7da645d (running kernel: 7.0.14-30-pve)
ct_count=0
templates=4
$ ssh pve-test-slow 'pveversion; pct list | tail -n +2 | wc -l; pveam list local | tail -n +2 | wc -l'
pve-manager/9.3.1/4cbab754a7da645d (running kernel: 7.0.14-30-pve)
ct_count=0
templates=4

$ LXC 151: omk --version / opencode --version
3.1.6
opencode v2.6.7

$ free -h (host after all 4 nodes running)
               total        used        free      shared  buff/cache   available
Mem:           123Gi        29Gi        62Gi       7.0Gi        39Gi        93Gi
```

Open follow-ups for later milestones: Hatchet deployment on 150 (M5); Caddy route `factory.int.heretek.one` (M5); `fd`/`rg` absent on 151 (OMK doctor warning only); provisioning new packages on 151 requires pushed artifacts or a temporary allowlist update because egress is locked.

## M3 — Clean Re-seed & Frontend Preservation (2026-12-25T01:25Z)

- Branch `feat/greenfield-v2` created from `0a1fe673` in `/root/work/greenfield/ProxmoxVE` (M0–M3 commits on top; pushed after M3 commit).
- Clean upstream base: copied `ct/`, `install/`, `misc/`, `vm/` verbatim from `/tmp/factory-spike/upstream-pve` (`community-scripts/ProxmoxVE` `98941eedd1b2df7574825d91a776dcb6191abb4c`).
  - Upstream counts: 751 `ct/*.sh`, 737 `install/*-install.sh`, 1 `misc` image, 24 `vm/*.sh`. After overlay copy: 756 `ct/*.sh`, 742 `install/*-install.sh`.
  - Zero-drift verified with `diff -qr` for `misc/` and `vm/` (identical) and for `ct/`/`install/` after excluding the 13 overlay files (overrides/exclusives/support).
- Preserved frontend/design language restored **verbatim** from `archive/legacy-v1` `0a1fe673`:
  - `frontend/` (Next.js 16.4.6 static export, design tokens/components untouched) and `.github/workflows/heretek-frontend.yml`; `git diff --exit-code 0a1fe673 -- frontend .github/workflows/heretek-frontend.yml` passes.
  - Build acceptance: `cd frontend && npm ci && npm run build` exited `0` (461/461 static pages). Next build auto-rewrote `frontend/next-env.d.ts` and `frontend/tsconfig.json`; both reverted to the archive bytes after the check so the preserved tree stays exact.
- Curated overlays (`heretek/overlays/` -> copied byte-identically into `ct/` + `install/`; sources from `0a1fe673`, `bash -n` and ShellCheck pass):
  - `heretek-override`: `airconnect` (`ct/airconnect.sh`, `install/airconnect-install.sh`; tap-based, replaces upstream).
  - `heretek-exclusive`: `gufo`, `chandra-ocr`, `kyojin`, `libosmos` (+ `install/libosmos-update.sh` support), `strix-inference`.
  - Support helper kept at `heretek/lib/tap-pkg.func` (fetched at runtime by tap-based overlays; outside upstream-synced dirs).
  - Overlay table/rules documented in `heretek/overlays/README.md`.
- `heretek/manifest.json` generated with 756 app entries (every `ct/*.sh`): `750 upstream-tracked`, `1 heretek-override`, `5 heretek-exclusive`; 17 `os-base`; 725 normal `app`; 5 `upstream-tombstone`; 5 `addon-wrapper`; 3 `migration-stub`; 1 `resolved-upstream-alias`.
  - Upstream special cases documented explicitly: tombstones (`booklore,hister,litellm,minio,musicseerr`), addon wrappers (`alpine-komodo,dockge,dokploy,komodo,runtipi`), migration stubs (`jellyseerr,overseerr -> seerr`; `rwmarkable -> jotty`), alias `netvisor -> install/scanopy-install.sh`.
  - `uses_homebrew_tap=true` only for overlays `airconnect`, `chandra-ocr`, `gufo`, `strix-inference`; all 750 `upstream-tracked` entries are `false` and contain no tap references.
- Tests: added `heretek/factory/tests/test_manifest.py` (10 tests) verifying 100% ct coverage, manifest shape, installer mapping (with documented upstream specials), no orphan installers, overlay byte-identity/support files, classification set, tap flags, zero tap dependency for upstream-tracked apps, and `bash -n` of overlays.
  - `pytest -q heretek/factory/tests/test_manifest.py` -> `10 passed in 0.09s`.
  - `shellcheck --severity=warning --exclude=SC1090` over all 14 Heretek `.sh`/`.func` files -> exit 0.
  - Pinned typos `v1.53.0` on Heretek-owned files -> clean after adding app name `pyload` to `typos.toml` `extend-words`.
- Repo cleanup / CI: removed legacy scripts/tests/tools/sync workflows and obsolete docs; added greenfield `README.md`; rewrote `.github/workflows/heretek-script-test.yml` (`Static gates`: pytest factory tests + ShellCheck Heretek-owned scripts) and `.github/workflows/heretek-pr-checks.yml` (`ShellCheck PR-changed scripts`, `typos (lefthook, pinned)`: scoped to Heretek-owned paths because upstream-synced trees stay zero-drift). Kept `.github/workflows/heretek-frontend.yml` verbatim. Updated `lefthook-local.yml` to drop removed guard scripts. Required status-check names are preserved.

## M4 — Prune & Decouple `Heretek-AI/homebrew-tap` (2026-12-25T01:35Z)

- Branch `feat/decouple-proxmoxve` created in `/root/work/greenfield/homebrew-tap` from `main` `a37f9f9e0bd907f4732d1cb33639b8114b36ac5c`.
- Pruned all **32** stale `docs/*-assessment.md` files (none were referenced by tests/tooling).
- Pruned all **26** standard PVE app formulae, keeping only **13 active ROCm/AI formulae**:
  `artlite, chandra-ocr, crucible, distributed-llama, gufo, gufo-ds41, hipfire, kyojin, libosmos, lightrag, nib, project-maya, rocm-runtime`.
  Removed: `airconnect, bookshelf, brave-sync-server, crawlab, error-pages, fider, gerbera, hickory-dns, icecast, kanidm, keila, lemmy, mcaptcha, mythtv, notifuse, owntone, pgbackweb, photo-gallery, photoview, prefetcharr, pydio-cells-home, readur, rtorrent, rybbit, stump, yac-reader-library`.
- Metadata synchronized to the 13/9 AI set:
  - `.github/upstream-pins.json` `packages`: 13 (`scripts/pin_sync.py --check` -> `ok: formula_sha256 in sync for 13 package(s)`).
  - `.github/validation-specs.json` `formulas`: 13.
  - `pkg/packages.json`: 31 -> **9** registered standalone AI/ROCm packages (`rocm-runtime, libosmos, gufo, kyojin, lightrag, artlite, crucible, distributed-llama, chandra-ocr`).
  - `scripts/port_registry.json`: 34 -> **9** AI services (`artlite, chandra-ocr, crucible, distributed-llama, gufo, hipfire, kyojin, lightrag, project-maya`); notes for remaining services cleaned of removed-app/ProxmoxVE coupling text.
  - `pkg/migrate_packages_json.py`: `script_only` allowlist now `{artlite, kyojin}`, removed standard package maps; `--check` -> 0 pending entries.
- README regenerated from live metadata using the official `ghcr.io/homebrew/brew:main` container on LXC 150 (`brew info --json=v2` for the 13 formulae + generator `scripts/generate_readme.py --write --tap-path ...` inside Homebrew's Taps dir); verified `scripts/generate_readme.py --check` -> `README is up to date.` Manual README prose updated to 13 AI/ROCm formulae and optional AI-overlay consumption.
- Tests:
  - Deleted runtime tests for pruned apps (`test_airconnect_runtime.py, test_bookshelf_runtime.py, test_brave_sync_server_runtime.py, test_crawlab_service.py, test_keila_runtime.py, test_readur_runtime.py, test_rybbit_runtime.py`) and pruned-app assertions in `test_standalone_pkg.py` / hickory-dns-specific validator tests.
  - Updated workflow dispatch expectations to the 9 registered AI packages, allowlist to `{artlite, kyojin}`, and shadow-build fallback `stump` -> `distributed-llama` (workflows + tests).
  - Host baseline initially failed only `test_manifest_commit_follows_source_archive_url` because `ruby` was missing; installed `ruby 3.3.14` on the host (test requirement).
  - `python3 -m pytest -q tests` -> `348 passed, 7 skipped in 14.22s` (exit 0).
  - `python3 -m unittest discover -s tests` -> exit 0.
  - `shellcheck .github/scripts/*.sh scripts/*.sh pkg/build-standalone.sh`, `jq empty` on all four JSON metadata files, YAML parse of `.github/**/*.yml` -> all clean.
- Decoupling:
  - Removed `.agents/skills/cross-repo-contract-check/` (and `.github/skills` copy; `.claude/skills`/`.opencode/skills` symlink to `.agents/skills`).
  - Updated `AGENTS.md`, `README.md`, `CONTRIBUTING.md`, `docs/ARCHITECTURE_SPEC.md`, `.agents/skills/standalone-pkg-pipeline/SKILL.md` to make ProxmoxVE consumption optional for Heretek AI overlays only; standard ProxmoxVE apps never depend on the tap.
  - No homebrew-tap workflow triggers on/dispatches to `Heretek-AI/ProxmoxVE`; removed `stump` references from `build-standalone.yml`/`lab-e2e.yml`; `build-standalone.yml` comment now describes optional AI consumption.
  - Cross-repo acceptance confirmed by M3 manifest test: all 750 `upstream-tracked` ProxmoxVE apps have `uses_homebrew_tap=false` and contain zero tap references; only overlays `airconnect`, `chandra-ocr`, `gufo`, `strix-inference` use the tap.

## M5 — Deploy Hatchet Control Plane (`factory-core` LXC 150) (2026-12-25T01:40Z)

- **Stack:** Hatchet Lite `ghcr.io/hatchet-dev/hatchet/hatchet-lite:v0.123.4` + `postgres:17-alpine` via committed `heretek/factory/docker-compose.yml`, deployed to `/opt/factory/` on LXC 150 (`docker compose --env-file .env -f docker-compose.yml up -d`).
  - Ports bind only `192.168.31.150:8888` (dashboard + HTTP API) and `192.168.31.150:7077` (insecure gRPC for sandbox workers); Postgres is internal-only.
  - Compose limits: Postgres `1g` (`max_connections=100`, `shared_buffers=128MB`, UTC), Hatchet Lite `2560m` (`DATABASE_MAX_CONNS=20`); steady usage ~216 MiB total (`docker stats` 124 MiB Postgres + 92 MiB Hatchet), LXC 150 3.6 GiB available.
  - Secrets generated on host into `/root/.config/heretek-admin/greenfield-backup/hatchet-lite.env` (`0600`) and pushed to `/opt/factory/.env` (`0600`) without printing: Postgres password, cookie secrets, admin email `admin@heretek.one` + generated password. Security settings: `SERVER_ALLOW_SIGNUP=false`, `SERVER_AUTH_SET_EMAIL_VERIFIED=false`, `SERVER_AUTH_COOKIE_DOMAIN=factory.int.heretek.one`, `SERVER_AUTH_COOKIE_INSECURE=false`, `SERVER_URL=http://192.168.31.150:8888`, `SERVER_GRPC_BROADCAST_ADDRESS=192.168.31.150:7077`.
  - **Spike correction:** first compose start crash-looped with `could not create session store: failed to validate SERVER_AUTH_COOKIE_SECRETS, secrets must be 16/24/32 bytes ... invalid key size 64` because two 64-hex-character values are 64 bytes each. Replaced with two random 32-character alphanumeric values (32 bytes each); stack then stayed healthy (`Up`, UI `http://192.168.31.150:8888/` -> HTTP 200).
- **Tokens:** created via `docker compose exec -T hatchet-lite /hatchet-admin token create --config /config --name <name> --capabilities worker --expiresIn 8760h` (verified `--help` first):
  - `factory-orchestrator` -> stored `/etc/factory/hatchet.env` on 150 (`0600`) and backup `greenfield-backup/hatchet-orchestrator.env`; `factory-worker` -> backup `greenfield-backup/hatchet-worker.env` for shard workers.
  - Decoded claims verified: `sub=707d0855-80ab-4e1f-a156-f1c4546cbf52`, `server_url=http://192.168.31.150:8888`, `grpc_broadcast_address=192.168.31.150:7077`; tokens are 525-char JWTs; values never printed.
- **Python SDK project:** added `heretek/factory/pyproject.toml` (`requires-python >=3.11`, `hatchet-sdk==2.3.0`, `pydantic>=2.14,<3`, `httpx>=0.29,<1`, dev `pytest>=8.3,<10`, `[tool.uv] package=false`). Installed on 150 with `uv sync --project /opt/factory --extra dev` into `/opt/factory/.venv`: **hatchet-sdk 2.3.0**, pydantic 2.14.4, httpx 0.29.0, pytest 9.2.0.
  - Live `hatchet-sdk` is **2.3.0** (not 1.x as the prompt assumed). Verified decorator/API syntax: `hatchet = Hatchet()`, `wf = hatchet.workflow(name=..., input_validator=..., task_defaults=TaskDefaults(execution_timeout=...))`, `@wf.task(name="ping", retries=1)` -> `@wf.task(name="pong", parents=[ping])` with `ctx.task_output(ping)`, `hatchet.worker(name, slots=4, workflows=[wf]).start()`, and `await wf.aio_run(Input(...), return_workflow_run_id=True)` -> `await hatchet.runs.aio_get_status(run_id)` / `hatchet.runs.get_details(run_id)`.
- **Spike:** added `heretek/factory/spike_ping_pong.py` (DAG `spike-ping-pong`: `ping` -> `pong`; mock-validated first, then live on 150):
  - Worker registered and ran; trigger result:
    `{"run_id":"2c38ed27-47eb-4565-ac0c-bed34f69c1f8","status":"COMPLETED","result":{"ping":{"reply":"ping:hello"},"pong":{"reply":"pong<-ping:hello"}}}`
  - `hatchet.runs.get_status` and `get_details` both report `COMPLETED`, Hatchet v0.123.4's successful terminal run state (SDK enum has no `SUCCEEDED` value; UI static assets include both `COMPLETED`/`Completed` and `SUCCEEDED`/`Succeeded` labels). Workflow execution persisted in Hatchet's Postgres database; worker stopped cleanly after verification.
- **Caddy/Tailnet exposure (LXC 121):**
  - Backed up `/etc/caddy/Caddyfile` to `/etc/caddy/Caddyfile.bak-pre-hatchet-20261225` and host `greenfield-backup/Caddyfile.pre-hatchet-20261225` (`0600`).
  - Replaced the legacy `factory.int.heretek.one` VM141/126 routing block and removed stale `factory-api.int.heretek.one` block with:
    `@factory host factory.int.heretek.one` -> `/vscode*` 403; otherwise `import authentik_forward_auth` + `reverse_proxy 192.168.31.150:8888 { flush_interval -1 }`.
  - Validated as `caddy` user with `/etc/caddy/cloudflare.env` loaded (`caddy validate` -> `Valid configuration`; direct root validate fails only because CF token env is absent, not a config error); `systemctl reload caddy` -> `active`; Tailscale still `active`; Caddy source IP reaches Hatchet (`curl` from LXC 121 to `http://192.168.31.150:8888/` -> 200).
  - Tailnet probe via `100.64.0.1`: `https://factory.int.heretek.one/` -> **302** to `https://id.heretek.one/application/o/authorize/...` (existing Authentik proxy provider `Factory`, app bound `ops-admins`), and `/api/v1/tenant` also 302 to Authentik. Dashboard is therefore Tailnet-only and gated by Authentik; Lite ports are bound to the LAN address and `150.fw` allows only Caddy `.40` plus sandbox `10.99.0.0/24` for worker/API traffic.

## M6 — Non-Interactive E2E Harness & Shard Workers (2026-12-25T02:10Z)

### Harness implementation

- `heretek/factory/harness/noninteractive_shim.sh`: exports `DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_MODE=a`, `APT_LISTCHANGES_FRONTEND=none`, `PHS_SILENT=1`, `mode/default`/`MODE=default`, standard `var_*` defaults (`var_unprivileged=1`, `var_verbose=yes`, `var_brg=vmbr0`, `var_net=dhcp`, `var_timezone=UTC`, `var_caddy_xcaddy=N`, storage values), creates a non-blocking `whiptail`/`dialog` shim in `$FACTORY_SHIM_DIR` and prepends it to `PATH`, and seeds `/usr/local/community-scripts/{default.vars,diagnostics}` (`DIAGNOSTICS=no`) so storage/telemetry dialogs never open (#1404 prevention).
  - Shim behavior: `--yesno` -> exit 1 (No), `--msgbox`/`--infobox` -> 0, `--menu`/`--radiolist` -> `--default-item` or first tag on stderr, `--inputbox`/`--passwordbox` -> supplied default on stderr; every call logged to `FACTORY_SHIM_LOG`.
- `heretek/factory/harness/classify_failure.py`: pure stdlib classifier (`classify_failure(log_text="", exit_code=0, timed_out=False, probe_failed=False) -> str`; `analyze_failure` metadata dataclass; CLI `--log/--exit-code/--timed-out/--probe-failed/--json`). Categories exactly `PASS | FAIL_STDIN | FAIL_404 | FAIL_TIMEOUT | FAIL_PROBE | FAIL_OTHER`; precedence timeout -> probe -> pass -> 404 -> stdin -> other.
- `heretek/factory/tests/test_classifier.py`: 22 tests covering every category, precedence, 404/stdin signatures, metadata, CLI plain/JSON (`22 passed`).
- `heretek/factory/harness/run_ct_test.sh`:
  - CLI `--commit <40-hex> --app <slug> --slot <1..8> --timeout <sec>` (+ optional `--probe-port/--probe-cmd/--result-json/--repo-dir`); refuses to run outside nested `pve-test-*` hosts unless `FACTORY_NESTED_OK=1`; verifies repo `HEAD` equals `--commit`.
  - Deterministic `VMID=900N` from `--slot N` (fast 1..6 -> 9001..9006 on `pve-test-fast`; slow 7..8 -> 9007..9008 on `pve-test-slow`); calls core with `var_ctid=$VMID`; never uses `pvesh nextid`.
  - `trap cleanup EXIT` destroys `VMID=900N` with `--purge`, frees orphan `local-lvm:vm-${VMID}-disk-0`, and prunes `/var/lib/vz/dump/vzdump-lxc-${VMID}-*` on every exit.
  - Resource sizing parsed from ct script `var_cpu/var_ram/var_disk` defaults and clamped by lane caps (`fast 4 vCPU / 3072 MB / 16 GB`, `slow 6 / 7168 / 32`).
  - Phase 1: fresh install using the candidate checkout (`COMMUNITY_SCRIPTS_ROOT=$REPO_DIR`), local core `/srv/factory/core` (`079776e8192b01544181d2673f008746c26c68bb`) when present, shim env, stdin `/dev/null`, `timeout`.
  - Phase 2: probe resolves port from `--probe-port`, else `frontend/public/json/<app>.json` `interface_port`, else `caddy=80`; checks `127.0.0.1:<port>` via `/dev/tcp` up to 10 attempts AND `systemctl --failed` count == 0; generic fallback finds non-SSH TCP listener or custom running service.
  - Phase 3: copies candidate `ct/`, `install/`, `heretek/lib`, `noninteractive_shim.sh` into CT `/root/factory-repo`, sources shim inside CT with the CT's `var_cpu/var_ram/var_disk`, runs candidate `ct/<app>.sh` update path with `PHS_SILENT=1` under the remaining time budget, then re-probes port/units.
  - Writes structured result JSON (`app, commit_sha, slot, vmid, lane, status/classification, install_rc, update_rc, probe_rc, probe_port, duration_seconds, timed_out, probe_failed, log_path, started_at, finished_at`) and exits 0 only on PASS.
  - Live debugging fixes during first caddy runs: (1) tar-to-CT pipe had `</dev/null` overriding stdin -> removed (update rc 127); (2) CT update inherited shim's default `var_ram=1024` while CT was sized 512 -> pass actual `var_cpu/var_ram/var_disk` into CT update command (update rc 113 -> 0).
- Shared contracts in `heretek/factory/models.py` (`RunCtInput`, `ShardRunResult`, `MatrixInput`, `MatrixResult`).
- `heretek/factory/worker_shard.py`: Hatchet shard worker (workflow `run-ct-app`, task `run_ct_app`) using `WorkerLabel(key="lane", value=<fast|slow>)`; prepares a per-slot git worktree at the requested commit (serialized git fetch/worktree add, shared repo `/srv/factory/repo`, HTTPS origin, auto-fetch origin branches if commit absent), invokes `harness/run_ct_test.sh`, writes logs/results to `/srv/factory/results/<sha12>/`, removes worktree in `finally`.
- `heretek/factory/worker_orchestrator.py`: Hatchet orchestrator worker + CLI. Workflow `matrix_run` accepts `MatrixInput`; maintains fast slots 1..6 and slow slots 7..8, triggers child `run-ct-app` runs with `DesiredWorkerLabel(key="lane", value=..., required=True)` via `aio_run(..., wait_for_result=False)` and `WorkflowRunRef.aio_result()`, frees slots on completion, records run ids, counts classifications, returns `MatrixResult`. Trigger CLI: `worker_orchestrator.py trigger --commit <sha> --apps ... [--apps-file] [--probe-ports JSON] [--lanes JSON]`.
- Live SDK API confirmed: `Hatchet().workflow(name=..., input_validator=..., task_defaults=TaskDefaults(execution_timeout=..., schedule_timeout=...))`, `@wf.task(name=..., retries=0, execution_timeout=...)`, `hatchet.worker(name, slots=N, labels=[WorkerLabel(...)], workflows=[wf]).start()`, `DesiredWorkerLabel`, `child.aio_run(input, wait_for_result=False, desired_worker_labels=[...])` -> `WorkflowRunRef.aio_result()`.

### Smoke baseline discrepancy + overlay restoration

The prompt's 8-app baseline (`caddy, hickory-dns, node64, prometheus-pushgateway, ferron, tinyproxy, znc, atuin`) was verified on legacy `main`; after the clean M3 re-seed from `community-scripts/ProxmoxVE@98941eed`, **only `caddy` exists upstream** — the other 7 slugs are absent there. To satisfy M6's named baseline without reverting the clean re-seed, those 7 verified legacy scripts were restored from `0a1fe673` as `heretek-exclusive` overlays (`heretek/overlays/{ct,install}/` and copied into `ct/` + `install/`), and `heretek/manifest.json` regenerated: **763 apps** = 750 `upstream-tracked`, 1 `heretek-override` (`airconnect`), 12 `heretek-exclusive` (6 prior AI/override + 7 baseline). `hickory-dns` uses the last immutable historical tap release, pinned in its overlay (`HICKORY_DNS_VERSION=0.26.4_1`, `TAP_RELEASE_BASE=https://github.com/Heretek-AI/homebrew-tap/releases/download/hickory-dns-0.26.4_1`); all other 6 are self-contained legacy installers. No `upstream-tracked` app depends on homebrew-tap (`uses_homebrew_tap=true` now: `airconnect, chandra-ocr, gufo, hickory-dns, strix-inference`). `test_manifest.py` updated and still passes 10/10; overlay table updated.

### Node deployment

- Nested PVE apt cleanup: `enterprise.proxmox.com` repos return 401 without subscription; disabled `ceph.sources` and `pve-enterprise.sources` on 152/153 (`*.disabled`), installed `git 2.47.3` + `jq 1.7`.
- Copied `/opt/factory/.venv` (hatchet-sdk 2.3.0, pydantic 2.14.4, httpx 0.29.0) from 150 to 152/153; cloned `community-scripts/core` at `079776e8192b01544181d2673f008746c26c68bb` to `/srv/factory/core` on both; app code deployed to `/srv/factory/app/` (workers) and `/opt/factory/src/` (orchestrator).
- Secrets: worker token written to `/etc/factory/hatchet.env` (`0600`) on 152/153 from `greenfield-backup/hatchet-worker.env` (never printed); orchestrator uses `/etc/factory/hatchet.env` on 150.
- Systemd units enabled/active:
  - 152: `factory-worker.service` (`FACTORY_LANE=fast`, `FACTORY_SLOTS=6`, `FACTORY_SLOT_IDS=1..6`, `FACTORY_TIMEOUT=1800`, caps 4/3072/16, repo `/srv/factory/repo`, core `/srv/factory/core`, results `/srv/factory/results`).
  - 153: `factory-worker.service` (`FACTORY_LANE=slow`, `FACTORY_SLOTS=2`, `FACTORY_SLOT_IDS=7,8`, `FACTORY_TIMEOUT=3600`, caps 6/7168/32).
  - 150: `factory-orchestrator.service` (`/opt/factory/.venv/bin/python /opt/factory/src/worker_orchestrator.py worker`).
  - Journals show `'factory-shard-fast' started, waiting for tasks...`, `'factory-shard-slow' started...`, `'factory-orchestrator' started...`.

### M6 acceptance evidence

- Local tests: `pytest heretek/factory/tests/test_manifest.py heretek/factory/tests/test_classifier.py` -> `32 passed`; harness ShellCheck + `bash -n` clean; py_compile clean.
- Triggered `matrix_run` in Hatchet for the exact 8-app baseline at code tree commit `22d2d3907ea28b41970c3da13a43cc3878d1348f` (identical working tree to the milestone commit; orchestrator run id `4504c802-5261-4c8d-a4cd-746c0c1c3f2e`):
  - `total 8 passed 8 failed 0 counts {'PASS': 8}`.
  - fast lane: `caddy` slot1, `hickory-dns` slot2, `node64` slot3, `prometheus-pushgateway` slot4, `ferron` slot5, `tinyproxy` slot6 — all PASS (89-119s each).
  - slow lane: `znc` slot7, `atuin` slot8 — both PASS (108s/89s).
  - All 8 were queued concurrently (fast 6 + slow 2); wall time ~117s vs sum ~903s; Hatchet logs show `vzstart` 9001..9006 and 9007/9008 overlapping at 16:01Z and cleanup at 16:03Z.
  - Post-run: `pct list` count `0` on both 152 and 153, `local-lvm` used `0 KiB` on both, `/var/lib/vz/dump` empty, worker services still `active`.

## M7 — Heretek-Only Scope Pivot & Baseline Matrix (in progress)

- Operator direction (2026-12-25): this repository is for projects upstream
  (`community-scripts/ProxmoxVE`) opted not to take on; do **not** mirror or
  maintain the upstream catalogue. Keep the 13 Heretek-maintained overlays:
  `airconnect, atuin, chandra-ocr, ferron, gufo, hickory-dns, kyojin, libosmos,
  node64, prometheus-pushgateway, strix-inference, tinyproxy, znc`.
- The initial 763-app full-catalogue matrix at `0b364f16154f42afbdf9b14df735223d0e9b1fc2`
  was stopped mid-run by operator request after 322/763 completed (268 PASS /
  54 FAIL: 27 FAIL_STDIN, 11 FAIL_OTHER, 9 FAIL_TIMEOUT, 6 FAIL_PROBE, 1 FAIL_404).
  Partial results stayed in shard `/srv/factory/results/0b364f16154f/` and were
  not published; `factory-orchestrator.service` stopped, shard workers restarted
  clean with 0 CTs and 0 `local-lvm` volumes.
- Scope prune for the Heretek-only repo:
  - `ct/` now holds only the 13 overlay scripts; `install/` holds the 13
    installers + `libosmos-update.sh`; removed 751 `ct/` files (750 upstream
    scripts + `ct/headers/shoko`), 736 `install/` files, upstream `vm/` (24
    scripts), `misc/`, and 430 non-Heretek frontend catalogue JSON files.
  - `heretek/manifest.json` regenerated with `schema_version: 1` and only the 13
    apps (`1 heretek-override` + `12 heretek-exclusive`, no `upstream` block).
  - `frontend/public/json/` pruned to the 13 app JSON files plus
    `metadata.json` (only the 8 categories used), `github-versions.json` and
    `versions.json`; preserved frontend components/styles untouched.
  - `heretek/factory/tests/test_manifest.py` rewritten for the Heretek-only
    contract (coverage, installer pairing, overlay byte-identity, tap flags,
    frontend catalogue consistency, `bash -n`); `pytest heretek/factory/tests/`
    -> `36 passed`.
  - CI workflows now lint/spell-check `ct/` + `install/` alongside `heretek/`
    (previously skipped as upstream-synced); `shellcheck --severity=warning
    --exclude=SC1090` on all 57 Heretek `.sh`/`.func` files clean;
    pinned typos `v1.53.0` clean.
  - `cd frontend && npm ci && npm run build` -> exit `0`, 13 app pages
    prerendered; Next auto-rewrites reverted to archive bytes.
  - `upstream_sync` (old M8) is dropped: there is no upstream catalogue to
    sync. On-demand `agent_fix` (old M9) remains for Heretek apps.
- Next: commit/push this scope pivot, run the exact-HEAD 13-app matrix, then
  generate `docs/STATUS.md` + `frontend/public/json/status.json`.

## R1 — Recover 100% of Heretek-Exclusive Scripts (2026-12-25, recovery pivot)

Resume point: operator pivoted scope back — the 13-app prune above was
over-pruned. Definition applied exactly as instructed: a Heretek-exclusive
script is every `ct/<app>.sh` present in `archive/legacy-v1`
(`0a1fe67328bddad223b8a80440a1a4728b6e195b`) and absent from
`community-scripts/ProxmoxVE` at the pinned spike clone
`/tmp/factory-spike/upstream-pve@98941eedd1b2df7574825d91a776dcb6191abb4c`
(751 upstream `ct/*.sh`). M0–M6 infrastructure (`factory-core` 150,
`factory-agent` 151, `pve-test-fast` 152, `pve-test-slow` 153) was not
touched, recreated or reconfigured in R1.

Exact counts (verified by script against both trees, not by sampling):

- Legacy-only `ct/*.sh`: **408**. Of those, **407** have a matching
  `install/<app>-install.sh` and were restored; **1 orphan removed: `coolify`**
  (no `install/coolify-install.sh` in legacy — its ct only references an
  upstream addon script — so it was not restored, per R1 orphan rule).
- Restored byte-identically into `ct/`, `install/`, `heretek/overlays/ct/`
  and `heretek/overlays/install/`: **395 new apps** (the other 12 of the
  prior 13 already matched legacy byte-for-byte except `hickory-dns`, below).
- Factory-owned total in `heretek/manifest.json`: **408 apps** = 407
  `heretek-exclusive` + 1 `heretek-override` (`airconnect`, present upstream
  but the Heretek legacy version differs from upstream and is the version
  already carried here). Assumption recorded: `airconnect` keeps
  `classification: heretek-override` for provenance but `scope:
  heretek-exclusive` (factory-owned, never `upstream-ignored`) because it is
  a Heretek-maintained script slated for detapping, not an upstream script
  kept for catalogue reference. No upstream-maintained scripts are kept.
- `ct/headers/<app>` restored for 14 apps: `agregarr, drop, kali, llamacpp,
  localrecall, mcphub, openclaw, pentagi, ragflow, skillserver, swarmui,
  unsloth-studio, yao, ztnet` (legacy `ct/headers/shoko` excluded: `shoko`
  is upstream-tracked, not in the recovered set).
- Frontend catalogue: legacy JSON restored for 404 of the 407; the 3 without
  one in legacy (`readarr`, `yao`, `ztnet`) got new catalogue entries derived
  from their ct vars (ports 8787/5099/3000) explicitly flagged as R1-created.
  `metadata.json` rebuilt from the legacy category list filtered to the
  25 categories actually used (legacy-only category 2 dropped);
  `github-versions.json` filtered to manifest slugs (5 kept). Frontend
  components/styles/design untouched.
- Legacy VM-only scripts were **not** restored (ct scope only): `vm/`
  legacy-only `archiveteam-warrior, gns3-server, openvoiceos,
  packetfence-vm, raspberrymatic-vm, re-agent-vm` and their installers.
- `hickory-dns` exception: the current overlay (M6 pinned immutable tap
  release `0.26.4_1`) differs from legacy by those pin lines only and was
  kept as-is rather than regressing to the legacy `latest` bytes.
- `heretek/manifest.json` rebuilt at `schema_version: 2` with
  `upstream_ref`, `scope_values`, `classification_values`, and per app:
  `classification`, `scope: heretek-exclusive`, `needs_detap` (mirrored to
  legacy `uses_homebrew_tap`), `status`, `kind`, `ct_script`,
  `install_script`, `overlay{ct,install}`, optional `header`/`support_files`.
- **Guilty-until-proven-passing:** all **408** entries start
  `status: UNTESTED` (verified: `Counter({'UNTESTED': 408})`). The prior
  M6 8-app smoke PASS was at an older tree and does not carry over.
- `needs_detap: true`: **42** apps — `airconnect, artlite, bookshelf,
  brave-sync-server, chandra-ocr, crawlab, crucible, distributed-llama,
  docusaurus, enshrouded, error-pages, ever-gauzy, fider, fog-project,
  gerbera, gufo, hickory-dns, icecast, isc-kea-dhcp-stork, keila, lemmy,
  lightrag, mcaptcha, memtly, mythtv, notifuse, openclaw, opsi, overleaf,
  owntone, perplexica, pgbackweb, prefetcharr, pydio-cells-home,
  readur, robosats, rybbit, saleor, steve, strix-inference, supabase,
  yac-reader` (detection: `homebrew-tap|linuxbrew|heretek-tap|\bbrew\s|
  Heretek-AI/homebrew-tap|tap_pkg_|tap-pkg.func`, case-insensitive, over
  `ct/<app>.sh` + `install/<app>-install.sh` + support files; the
  `tap_pkg_`/`tap-pkg.func` terms changed nothing — prompt-only regex gives
  the identical 42).
- `needs_detap: false`: **366** apps (408 − 42).
- ShellCheck pre-check on the restored set (repo `.shellcheckrc` disables
  applied): exactly **1** warning — `install/opencve-install.sh` SC2120
  (`fetch_opencve` references `$1` with a default, never passed). Left
  byte-identical in R1; it is a known static-gates finding for R3/agent_fix,
  not a PASS claim.
- Tests: `test_manifest.py` rewritten for the v2 contract (9 tests:
  header/counts, 100% ct coverage, entry shape incl. scope/status/needs_detap
  invariants, installer pairing + support registration, header registration,
  overlay byte-identity, tap-flag recomputation against the exact 42,
  frontend catalogue consistency, per-file `bash -n`).
  `pytest heretek/factory/tests/test_manifest.py` -> `9 passed`;
  `pytest heretek/factory/tests/` -> `36 passed` (pre-R2 status generator,
  re-verified at R5).

## R2 — Scope Hatchet Strictly to `heretek-exclusive` (2026-12-25)

- New pure-stdlib `heretek/factory/scope.py`: `load_manifest` (repo and
  deployed layouts, `FACTORY_MANIFEST_PATH` override), `partition_requested`,
  `select_apps` (exclusive-only, optional detap exclusion), CLI dry-run.
  No `hatchet_sdk`/`pydantic` needed to print a selection.
- `worker_orchestrator.py`: `matrix_run` task now filters its input through
  the manifest scope guard (drops `upstream-ignored`/unknown, logs them;
  respects new `MatrixInput.include_detap`, default `True`). Trigger CLI:
  no `--apps` now defaults to all `heretek-exclusive`; `--dry-run` prints
  the selection without Hatchet; `--exclude-detap` and `--manifest` added.
  SDK/pydantic imports are lazy so `--dry-run` works on bare hosts.
- Dry-run evidence (exact commands on this host):
  `worker_orchestrator.py trigger --dry-run` -> **408** lines;
  `--dry-run --exclude-detap` -> **366** lines; `--dry-run --apps caddy,ferron`
  -> only `ferron` (`caddy` is not in the Heretek manifest). Zero
  upstream-maintained scripts can be queued.
- `heretek/dashboard/generate_status.py` rewritten for the R2 contract:
  tracks **only** `heretek-exclusive`; per-app fields `status`
  (`UNTESTED`|`PASS`|`FAIL_*`), `classification`, `needs_detap`,
  `commit_sha`, `tested_at`, `lane`. Partial matrix results are allowed
  (missing apps stay UNTESTED); extra/unknown/duplicate results and
  per-app SHA mismatches still fail closed. `--all-untested` renders the
  initial dashboard with no matrix.
- Generated the initial `docs/STATUS.md` + `frontend/public/json/status.json`:
  408 tracked, 0 tested, 0 PASS, 0 FAIL, **408 UNTESTED**, exact commit
  `none yet`. No script is marked passing without an exact-SHA run.
- Frontend (design preserved, badge logic only): `AppTestStatus` type gains
  `classification`/`needs_detap` and nullable `commit_sha`/`tested_at`/`lane`;
  `TestStatusTag` now renders `Untested` (neutral) for UNTESTED or missing
  status, `Verified PASS` only for PASS, `Failing` otherwise.
- Restored `.github/workflows/heretek-sync-discussions.yml` byte-identically
  from `archive/legacy-v1` plus its `heretek/scripts/sync_discussions.py`
  (1174 lines, `py_compile` clean), so deferred upstream `request-script`
  discussions keep importing as Heretek issues. Left intact otherwise.
- Tests: new `test_scope.py` (6 tests incl. orchestrator subprocess dry-run
  without SDK) and rewritten `test_status_generator.py` (7 tests: partial
  matrix shape, all-UNTESTED, upstream/unknown fail-closed, duplicate,
  SHA mismatches, CLI). `pytest heretek/factory/tests/` -> `44 passed`.
- Frontend acceptance: `cd frontend && npm run build` -> exit `0`
  (408 `/scripts/[slug]` pages prerendered; build log tail verified).
  Built `out/scripts/ferron/index.html` contains `Untested` x1 and
  `Verified PASS` x0. Next.js auto-rewrites to `next-env.d.ts`/`tsconfig.json`
  reverted, per M3 practice.

## R3 — Baseline Proxmox Verification Run (2026-12-25)

- Stack brought up in place (no recreate/rebuild): Hatchet Lite on 150
  (`docker compose up -d`, healthy on LAN `:8888`), VMs 152/153 started,
  scoped orchestrator deployed to `/opt/factory/src/` (+ `scope.py`,
  `models.py`, `/opt/factory/manifest.json`), shard workers restarted with
  the same code on 152/153. Smoke first: `ferron` at R2 commit passed.
- Full baseline triggered on LXC 150:
  `worker_orchestrator.py trigger --commit 2f3250b84cb0c7cb3a6355f2a3d8aa088cc7dde6 --exclude-detap --result-file /opt/factory/r3-results.json`
  — Hatchet run `9c362835-20c8-4b7f-81ab-2bf0b9fed967`, started 07:09:35Z,
  `matrix_run done` 11:45:41Z (~4h36m). A `--commit` short-SHA attempt
  before this (harness requires full 40-hex) failed closed as designed and
  is excluded from results.
- **Result: 366/366 `needs_detap == false` apps have an exact-SHA result —
  208 PASS / 158 FAIL** (`FAIL_404` 120, `FAIL_PROBE` 22, `FAIL_TIMEOUT` 8,
  `FAIL_STDIN` 5, `FAIL_OTHER` 3). Lanes: fast 265, slow 101.
- Post-run cleanliness: `pct list` = **0 CTs on 152 and 153**;
  `local-lvm` used `0 KiB` on both. Zero leaked CTs.
- `docs/STATUS.md` + `frontend/public/json/status.json` regenerated from the
  exact-SHA matrix (tested_at `2026-12-25T11:45:36Z`); manifest statuses
  flipped for the 366 tested apps (`PASS`/`FAIL_*`). The 42 `needs_detap`
  apps remain `UNTESTED` in both files until R4. Full result JSON kept at
  `/opt/factory/r3-results.json` on 150 (run `9c362835-…`).
- Operator decision recorded: offered a mid-run parallel-slot increase
  (~18/366 in); operator chose **let it run** on 8 slots — no harness,
  worker, or VM changes were made during the baseline.

## R4/R5 Code — `detap_rebuild` + `agent_fix` Workflows (2026-12-25)

- New `heretek/factory/fix_agent.py` (pure stdlib): detap/fix goal prompts
  (detap goal verbatim per spec), tap-reference scanner, manifest
  detap-flip (`needs_detap`/`uses_homebrew_tap` → false, `status` → PASS),
  retry/report engine (sync + async twins; attempt passes only on exact
  `PASS`, exhaustion → `FAIL_DETAP` for detap / prior classification for fix).
- `worker_orchestrator.py`: Hatchet workflows `detap_rebuild`
  (`DetapRebuildInput`: apps, base SHA, batch_size default 5, max_retries,
  lane) and `agent_fix` (`AgentFixInput`: one app). Each attempt: prepare an
  isolated worktree on `factory-agent` (151) from the base commit, dispatch
  OMK/OpenCode headlessly as user `factory` with `/etc/factory-ai/omniroute.env`
  sourced, commit the agent's changes in the worktree, bundle the candidate
  branch to factory-core, transport it to the lane shard's repo, gate it via
  child `run-ct-app` on an exact slot (slot pool held only during the gate,
  so concurrent attempts never share a VMID). Detap attempts additionally
  fail `FAIL_DETAP` if any tap reference remains in `ct/<app>.sh` /
  `install/<app>-install.sh`. On gate PASS: detap candidates get the manifest
  flip + re-bundle; PR opening is attempted with `gh` when present and is
  otherwise reported as an explicit blocker with the bundled branch (never
  faked). Every attempt writes `.omk/runs/<kind>-<app>-<sha>-a<N>/agent.log`
  and a JSON report; failures never open a PR. `worker` command now serves
  all three workflows. CLIs: `detap --dry-run|--apps …`, `agent-fix --dry-run`.
- Parallel-slot bug found and fixed in review: gate slots were hard-coded
  to slot 1/7 (concurrent detap gates would collide on VMID 9001); replaced
  with the lane slot pool described above. Agent dispatch must keep tools
  enabled (regression test asserts no `--no-tools` in `AGENT_CMD`); dispatch
  env now sources the OmniRoute key file (probe on 151 without it failed
  `provider.auth`; with it, a scratch hello.txt task passed and was cleaned
  up). R4 pilot batch chosen by size/tap-mechanism: `icecast`, `gerbera`,
  `error-pages` (apt/static-native rebuilds, smallest tap-pkg.func users).
- Tests: `test_fix_agent.py` (11 tests: goals, tap scan, manifest flip,
  retry pass/exhaustion/exceptions/async, CLI dry-runs, tools-enabled
  regression). Full suite: `pytest heretek/factory/tests/` -> `55 passed`.
  Live pilot execution follows deployment of this R4/R5 commit.

### R4 pilot execution (2026-12-25, base `143087a8d`, lane fast)

Pilot batch `icecast, gerbera, error-pages` (batch-size 2, max-retries 2)
ran repeatedly while transport/session bugs were found and fixed in the
dispatch layer (commits `044206ddd` quoted `su -c` for SSH; `1bc49408b`
scoped `safe.directory`; `7f8b201ea` `fetch -f`; `ff883f4e5` per-attempt
isolated clones; `6ff54cc2d` unique stamps + per-attempt OMK
`--session-dir` + bundle-by-HEAD via `refs/candidates/…`). Early pilots
failed cleanly as `FAIL_DETAP` with no PRs and no leaked CTs; two
concurrently-running triggers with identical stamps collided on
`factory-agent` (worktree exists / OMK session `EACCES`) and were killed;
the orchestrator was stopped once to drain queued duplicate Hatchet runs
(shards verified 0 CTs afterwards). Final verified pilot outcomes:

- **`error-pages` — PASS.** Candidate `d83e8bd15af2129b1ad7e7f879ecd738d7d130b3`
  gated on `pve-test-fast` slot 6: `PASS`, install/update/probe rc 0,
  port 18043, 106s, finished `2026-12-25T12:54:56Z`
  (`/srv/factory/results/d83e8bd15af2/error-pages-slot6.json`, Hatchet run
  `5184fd04-1a2c-4862-944a-c98f9ecdf555`). Manifest flip committed on top as
  `95f2721ea539f797ca39553881b290a3d3f81e20` (`needs_detap`/`uses_homebrew_tap`
  false, `status` PASS). Independent grep of the candidate clone:
  `homebrew-tap|linuxbrew|heretek-tap|\bbrew |tap_pkg_|tap-pkg.func` -> **zero**
  hits in `ct/error-pages.sh` + `install/error-pages-install.sh`. PR not
  opened: `gh`/push credentials are unavailable on factory-core, recorded
  as `pr_blocker` with the final bundle path (candidate branch
  `factory/detap-…`, bundle under `.omk/runs/…-final.bundle` on 150).
- **`icecast` — FAIL_DETAP** (3 gated attempts, all `FAIL_404`): candidate
  installs Debian `icecast2` but config seeding leaves placeholder
  passwords and the installer refuses to enable a credential-broken
  service (install rc 1). Zero tap references; no PR opened.
- **`gerbera` — FAIL_DETAP** (3 gated attempts, all `FAIL_404`): candidate
  builds upstream Gerbera but seeded `/opt/gerbera/config.xml` does not
  receive `127.0.0.1:18107` (install rc 1). Zero tap references; no PR.
- Post-pilot: `pct list` = **0 CTs on 152 and 153**; orchestrator restarted
  `active`, Hatchet shows only terminal/cancelled runs (no queued dupes).
  Remaining detap queue: 41 apps (`needs_detap` count goes 42 -> 41 once
  the error-pages candidate merges; trigger for the rest:
  `worker_orchestrator.py detap --commit <sha> --batch-size 5` on 150).

### R5 — `agent_fix` smoke (2026-12-25)

- `agent_fix` verified scoped to one `FAIL_*` heretek-exclusive app from
  `docs/STATUS.md` (refuses non-exclusive apps), dispatches OMK+OpenCode on
  151 with the shard log excerpt, gates on exact-SHA PASS in lane slot pool,
  writes `.omk/runs/` report, opens PR only via `gh` (else explicit
  `pr_blocker`). Smoke executed end-to-end on **`atuin`** (R3 `FAIL_STDIN`):
  `agent-fix --commit 143087a8d… --app atuin --classification FAIL_STDIN`
  (Hatchet run `b042b755-052a-…`, report `.omk/runs/atuin-agent_fix-20261225130618.json`).
  Attempt 1: candidate `9f5cf029b5b89394fde178026d61a3548346b5b3` gated
  `pve-test-fast` slot 1 -> **PASS** (install/update/probe rc 0, port 8888);
  `pr_blocker` recorded (no `gh`/push creds on 150; bundle path in report).
  Post-run: 0 CTs on 152/153. `agent_fix` works end-to-end.
- Final verification for the `feat/greenfield-v2` PR: full unit suite +
  frontend build re-run after all R4 fixes (results in the R5 commit/PR
  body); zero upstream-maintained scripts are queueable (R2 scope guard +
  manifest `upstream_ref`, dry-run 408/366); zero PASS without exact-SHA
  shard logs (R3 finalizer + gate reports). Guest descriptions on
  150/151/152/153 restyled to the house format (`####` + bold bullets)
  during R3.
