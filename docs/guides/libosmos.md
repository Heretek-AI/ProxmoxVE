# libosmos LXC on Strix Halo

Operator guide for the Heretek `ct/libosmos.sh` installer and the
`install/libosmos-install.sh` / `install/libosmos-update.sh` in-container
flows. No `TEST_READY.md` exists until real Proxmox + Strix Halo E2E evidence
is recorded; do not fabricate readiness.

## Prerequisites

- Proxmox VE host (amd64) with `pveversion`, `pvesm`, and `dpkg` available.
- Exactly one AMD Strix Halo gfx1151 device (`1002:1586`), no additional AMD
  DRM nodes.
- `/dev/kfd` and exactly one AMD render node (`/dev/dri/renderD*`).
- Rootdir storage `dir` or `btrfs` with a resolvable `path` in
  `/etc/pve/storage.cfg`, proven `O_DIRECT` support, and sufficient free
  space for the selected pack plus headroom.
- Ubuntu 24.04 template available to the selected storage; CTID free.
- Outbound HTTPS for TheRock ROCm and libosmos release archives (pinned SHA-256).

## Install

```sh
# On the Proxmox host, from the Heretek checkout:
bash ct/libosmos.sh
```

Defaults: `APP=libosmos`, 8 CPU, 65536 MiB RAM, 64 GiB disk, Ubuntu 24.04,
unprivileged `1`, GPU `yes`, storage `fast`, loopback `127.0.0.1:8091`.

What the installer does:

1. Validates `LIBOSMOS_VERSION` (`v0.20.1`), `LIBOSMOS_PACK` (`osmos1.7b`),
   bind, port, CPU, RAM, disk, and storage tokens before any mutation.
2. Preflights Proxmox, architecture, gfx1151 count, KFD, render node, and
   `O_DIRECT` on the selected storage path; refuses LVM-thin, ZFS, and
   network storage before probing.
3. Checks capacity from the release `tools/install/packs.json` schema plus
   ROCm, source, build, and safety headroom; unknown packs refuse.
4. Installs `python3`, `python3-venv`, build tools, `git`, `cmake`, and
   `huggingface_hub` before any download or build.
5. Fetches and SHA-256 verifies TheRock gfx1151 ROCm 7.14.1 and
   `osmos-0.20.1.tar.gz` (trust anchor
   `7bb8724359159b5f09332bbf4eafea24316d5c88d777cf5280d7924d0303655c`),
   extracts bundled `libevt` (`32988ad4...`), builds
   `lib/libosmos.a`, `lib/libosmos_hip.a`, `serve`, and `api` with
   `ROCM=/opt/rocm-7.14.1` and `HIP_ARCH=gfx1151`.
6. Requires both `osmos-api --version` and `osmos-serve --version` to print
   `osmos 0.20.1`, runs `tools/install/osmos_install.py --no-build`, writes
   `/opt/libosmos/libosmos.env`, installs a standalone systemd unit, and
   atomically activates `current`.

## Configuration

`/opt/libosmos/libosmos.env`:

```sh
LIBOSMOS_VERSION=v0.20.1
LIBOSMOS_PACK=osmos1.7b
LIBOSMOS_BIND=127.0.0.1
LIBOSMOS_PORT=8091
LIBOSMOS_RESOURCES=cpu=8 ram=65536 disk=256
```

- Loopback is the default. LAN binds require explicit
  `LIBOSMOS_ALLOW_LAN=yes` and emit a visible unauthenticated-API warning
  (no API key, without authentication; CORS is not authentication).
- The unit uses `EnvironmentFile=/opt/libosmos/libosmos.env`,
  `ExecStart=/opt/libosmos/current/bin/osmos-api --config
  /opt/libosmos/current/configs/osmos1.7b.json --host 127.0.0.1 --port 8091`,
  `KillMode=mixed`, `TimeoutStopSec=300`, `LimitNOFILE=65535`,
  `LimitMEMLOCK=infinity`, `Restart=on-failure`, `WantedBy=multi-user.target`.
- Never use target `--serve` or `--upgrade` as the service lifecycle.

Useful commands (inside the LXC unless noted):

```sh
pct exec <CTID> -- bash -c 'cat /opt/libosmos/libosmos.env'
systemctl status libosmos
journalctl -fu libosmos
curl -fsSL http://127.0.0.1:8091/health
curl -fsSL http://127.0.0.1:8091/v1/models
```

Authentication: there is none by default. Keep the API on loopback or a
trusted network; a LAN bind is unauthenticated.

## Update

Inside the LXC, run `/usr/local/bin/libosmos-update` (installed by the
installer with mode 0755). `update_script()` in `ct/libosmos.sh` invokes the
same helper directly inside the LXC (no `pct exec`, no second lock).

```sh
# Inside the LXC:
/usr/local/bin/libosmos-update v0.20.1
```

The helper:

- Validates inputs, version pin membership, and capacity before download.
- No-ops when already on the requested version.
- Holds a single non-blocking `flock -n` on `/opt/libosmos/.update.lock`;
  concurrent updates refuse with a lock message.
- Fetches and verifies the release archive, builds side-by-side, verifies
  both binaries, refreshes the pack config, and atomically swaps `current`.
- Restarts with `systemctl restart libosmos` and polls the configured
  `/health` endpoint with a bounded timeout; if health is not confirmed it
  rolls back the previous raw symlink, config, unit, and service and exits
  non-zero.

## Rollback

- `current`, immediate previous, and original known-good releases are
  retained; no failure path deletes the only known-good release.
- Rollback restores the raw `readlink` identity (relative or absolute),
  restores `/opt/libosmos/libosmos.env` from
  `/opt/libosmos/.libosmos.env.previous`, restores the systemd unit from
  `/opt/libosmos/.libosmos.service.previous` when present, and runs
  `systemctl start libosmos`.
- Logs live in `journalctl -fu libosmos`; each refusal prints an `ERROR`
  with an exit code (use `echo $?` / check `exit code`).

## Real-host E2E (Strix Halo + Proxmox)

Run only on a supported host; mocks never count as E2E.

1. Confirm `lspci -nnk` shows exactly one `1002:1586`, `/dev/kfd` exists,
   and one render node exists.
2. Confirm `pvesm status -content rootdir` shows the selected `dir`/`btrfs`
   storage active with enough free space.
3. Run `bash ct/libosmos.sh` with `CTID` set; record the CTID and exit code.
4. After the model download finishes, verify:
   `curl -fsSL http://127.0.0.1:8091/health` and `/v1/models`.
5. Run `/usr/local/bin/libosmos-update` for a second real pinned release
   when available; a second real release is required for update E2E (do not
   fabricate one).
6. Only with all of the above passing, record evidence and then create
   `TEST_READY.md`. This guide alone does not create it.
