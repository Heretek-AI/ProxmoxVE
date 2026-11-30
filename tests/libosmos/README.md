# libosmos behavioral contract

This directory is the Heretek-owned, stdlib-only contract for
`ct/libosmos.sh`, `install/libosmos-install.sh`, and
`install/libosmos-update.sh`. Historical checkpoint: the contract was
intentionally red while production integration was absent
(**Do not weaken an absent-production assertion to make the baseline green.**
Implement the contract, then run the same commands again).
Production scripts now exist, so full test discovery is expected to be green;
only real-host Strix Halo + Proxmox E2E remains outside this gate (see
`TEST_READY.md` requirement below). Keep the separate real-host evidence
requirement for `TEST_READY.md`.

The independent `review/libosmos` checkout is not a runtime input. Fixtures use
recorded pins and temporary paths only; runtime scripts must never contain the
workstation checkout path.

## Exact checks

From the repository root:

```sh
python3 -B -m py_compile tests/libosmos/*.py
# Historical single-invocation form (only checked the first file):
# bash -n tests/libosmos/*.sh tests/libosmos/fakes/*.sh
for f in tests/libosmos/*.sh tests/libosmos/fakes/*.sh; do bash -n "$f" || exit 1; done
shellcheck --severity=warning --exclude=SC1090 tests/libosmos/*.sh tests/libosmos/fakes/*.sh
python3 -B -m unittest discover -s tests/libosmos -p 'test_harness.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_fake_flows.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v
```

Focused production-contract modules:

```sh
python3 -B -m unittest discover -s tests/libosmos -p 'test_host.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_install.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_update.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_network.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_validation.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_metadata.py' -v
```

The full discovery command is the regression gate. Production scripts now exist,
so the full suite is expected to be green. Historical checkpoint (when production
integration was absent): `test_harness.py` and `test_fake_flows.py` were required
green with zero errors and every remaining failure naming only an absent
production file: `ct/libosmos.sh`, `install/libosmos-install.sh`,
`install/libosmos-update.sh`, `frontend/public/json/libosmos.json`, or
`docs/guides/libosmos.md`.

## Bubblewrap containment and command classes

`support.py` creates a fresh `TemporaryDirectory` per test. Production-facing
host/install/update wrappers and direct harness probes execute through
`MockSandbox.sandbox_run()`, which uses Bubblewrap mount, PID, user, and network
isolation. `/usr/bin`, `/usr/sbin`, and `/usr/local` start as empty tmpfs mounts;
only the reviewed local primitives and Python are bound back. Absolute host
`/usr/bin/systemctl` and `/usr/bin/curl` are therefore unavailable. PATH-only
shadowing is not the containment boundary.

The exact `LOCAL_PRIMITIVES` tuple is independently asserted by
`test_harness.py`:

```text
bash sh env cp mkdir mktemp flock realpath ln mv rm chmod chown cmp install
tee cat sed awk grep head tail cut tr sort uniq wc date stat readlink find
xargs basename dirname nproc numfmt true false test
```

These names are disjoint from `PRIVILEGED_NETWORK_COMMANDS`. Proxmox, package,
service, download, Git, build, Python, pip/hf, checksum, architecture, capacity,
and other dispatcher commands resolve to `_libosmos_mock.py`; unconfigured
privileged/network commands fail with `mock refusal`. `sha256sum` deliberately
remains a dispatcher mock so checksum failures and stdin can be observed.

The loopback HTTP fixture is the sole documented network-namespace exception:
its persistent Bubblewrap driver keeps host loopback available only while a
stdlib responder answers `/health` and `/v1/models`, then shuts it down. No
external endpoint is contacted. Private-netns isolation with in-namespace
loopback requires CAP_NET_ADMIN to bring `lo` up and cannot be verified
without root, so it remains a follow-up.

## Checksum stdin contract

The default mock implements `sha256sum --check` as a stdin parser. Each line must
have the real `64-hex [space/star]filename` shape. Empty input, malformed lines,
missing files, and digest mismatches fail nonzero. Direct `sha256sum <file>`
computes the file digest. `MOCK_CHECKSUM_RESULTS` maps a pinned expected digest
to `ok` or `failed`, allowing tiny fixture archives to stand in for pinned release
bytes without weakening the command contract.

Checksum failure tests start with the complete `install_fixture()` and append a
narrow `stdin_contains=[PIN]` failure rule. They assert the pin and `--check` (or
`-c`) in the recorded stdin/argv and prove no build, pack install, symlink, or
service mutation follows. Checksum pins are not argv-only fixtures.

## Complete fixtures and precedence

`install_fixture()` is the success baseline for every install scenario. It
creates the real-shaped pack manifest, ROCm/source archive bytes, dependency,
download, extraction, build, pack-installer, and service rules. Tests append
narrow failure rules afterward; last matching rule wins. `InstallContractTests.
install_env()` delegates directly to this fixture rather than constructing an
empty environment.

`update_fixture()` extends the same complete archive/checksum world with an
installed release, side-by-side build rules, direct-helper service rules, and a
test-only version pin map. The checked-in `fakes/libosmos-install.sh` and
`fakes/libosmos-update.sh` are conforming temporary flows, not production
scripts. `test_fake_flows.py` proves installer/updater success plus injected
checksum, build, and activation failures without creating production files.

## Production seams

Environment defaults remain real production paths; these values are test
injections, not a second production implementation.

| Seam | Production meaning / default | Fixture behavior |
|---|---|---|
| `LIBOSMOS_TEST_MODE` | Unset/`0` in production; `1` enables safe contract fixtures | Allows temporary roots and explicit fixture dispatch |
| `LIBOSMOS_HOST_ROOT` | Host filesystem root, `/` | Contains fake PCI sysfs, `dev/kfd`, and AMD render nodes |
| `LIBOSMOS_STORAGE_CFG` | Host storage config, `/etc/pve/storage.cfg` | Injected parser input for the selected rootdir storage |
| `LIBOSMOS_CONTAINER_ROOT` | In-container filesystem root, `/` | Contains fake `/opt/libosmos`, systemd unit, and state |
| `LIBOSMOS_ROOT` | Absolute release root; must equal `$LIBOSMOS_CONTAINER_ROOT/opt/libosmos` | Validated exact root; traversal and alternate roots are rejected |
| `LIBOSMOS_MODEL_DIR` | Must be `$LIBOSMOS_ROOT/models` | Derived outputs and sentinel files live here |
| `LIBOSMOS_RELEASE_DIR` | Must be `$LIBOSMOS_ROOT/releases` | Side-by-side release directories live here |
| `LIBOSMOS_INSTALL_FILES` | Host directory containing the fetched installer payload | Mock core hands `install.sh` to `pct exec <CTID> -- bash -s` |
| `LIBOSMOS_TEST_STUB_FUNCTIONS` | Test-only Bash function definitions sourced before app code | Stubs lifecycle functions without editing production source |
| `LIBOSMOS_SCRIPT_SOURCE` | Test-only source text passed on stdin | Executes production source after line 1; no `sed` rewriting |
| `LIBOSMOS_EXECUTED_SOURCE` | Set by fixture script execution | Identifies the invoked pack installer |
| `COMMUNITY_SCRIPTS_CORE_DIR` | Existing Heretek core override | Fixture `core/build.func` provides mocked lifecycle functions |
| `MOCK_HANDOFF_DIR` | Fixture-only directory | Mock core writes runtime `build.env` and captures installer bytes |
| `LIBOSMOS_TEST_PACKS_MANIFEST` | Test-only preflight manifest path | Points at the real-shaped temporary `packs.json` |
| `LIBOSMOS_TEST_VERSION_PINS` | Test-only version-to-archive-SHA map path | Contains synthetic `v0.20.2`/`v0.20.3`; production uses its checked-in map |
| `MOCK_STAGED_SOURCE` | Fixture staging source tree | Archive extraction creates `tools/install/packs.json` and bundled libevt sources |
| `MOCK_BUILD_TARGET` | Fixture build output directory | Mock `make` creates libraries, binaries, and `build/built` |
| `MOCK_BUILT_VERSION` | Configured `vMAJOR.MINOR.PATCH` for mock binaries | Binaries print real `osmos MAJOR.MINOR.PATCH`; wrong values exercise the gate |
| `MOCK_CHECKSUM_RESULTS` | Fixture digest-result map | Overrides pinned archive digest results |
| `MOCK_ACTIVATION_FAIL` / `MOCK_RESTART_FAIL` | Fixture-only `1` triggers service failure | Exercises rollback without real systemd |
| `ROCM_DIR` / `ROCM_VERSION` | Isolated ROCm prefix/version; production default `/opt/rocm-7.14.1` | Redirected below `$LIBOSMOS_CONTAINER_ROOT` |

The mock core's `build_container()` writes sentinel values and then serializes
the actual runtime `APP`, `CTID`, CPU, RAM, disk, OS, version, unprivileged, GPU,
and storage variables into `build.env`. A self-test overrides those values and
proves the sentinels are replaced.

## Sourceable validation helper

`install/libosmos-install.sh` and `install/libosmos-update.sh` must define
`libosmos_validate_inputs`. Tests source the complete script after line 1 with
lifecycle functions stubbed, then call that function directly. It validates all
applicable inputs before dependencies, downloads, build, pack installation,
symlink changes, or service commands; it returns nonzero with an actionable
error rather than exiting the test driver.

`tests/libosmos/helpers.sh` is the side-effect-free strict-grammar reference for
`vMAJOR.MINOR.PATCH`, lowercase pack IDs, dotted IPv4, ports `1..65535`, positive
integer resources, and exact contained roots. It does not replace manifest
membership or capacity checks.

## Inputs and defaults

| Input | Required default / grammar |
|---|---|
| `LIBOSMOS_VERSION` | Initial `v0.20.1`; strict `^v[0-9]+\.[0-9]+\.[0-9]+$` |
| `LIBOSMOS_PACK` | `osmos1.7b`; exact ID in the selected release's `tools/install/packs.json` |
| `LIBOSMOS_BIND` | `127.0.0.1`; dotted IPv4 only; non-loopback requires explicit operator opt-in and a visible warning |
| `LIBOSMOS_PORT` | `8091`; decimal `1..65535` |
| `LIBOSMOS_CPU` | `8`; positive integer |
| `LIBOSMOS_RAM` | `65536` MiB; positive integer |
| `LIBOSMOS_DISK` | Host disk default in GiB; positive integer and sufficient for selected manifest plus headroom |
| `LIBOSMOS_CONTAINER_STORAGE` | Selected active rootdir storage; safe storage token, not a path or shell text |

Reject whitespace/control characters, `..`, absolute paths where IDs are
expected, command substitutions, semicolons, redirections, newlines, IPv6,
hostnames, out-of-range octets/ports, and unknown packs. A refusal must leave
`current`, config, service state, and the sentinel model file unchanged. Input
validation invokes no command seam; host preflight may invoke only reviewed
read-only probes before refusal.

Non-loopback exposure must print a visible warning containing **no API-key** or
**unauthenticated**. CORS is not authentication. Loopback remains the safe
default.

## Recorded pins, archive mode, and real manifest schema

```text
libosmos v0.20.1
libosmos archive SHA-256 7bb8724359159b5f09332bbf4eafea24316d5c88d777cf5280d7924d0303655c
TheRock gfx1151 ROCm 7.14.1
ROCm archive SHA-256 c40e8f2bd6630a7d11557c762b99c6fa8afb04c9bd0e51ed1675ee1ca24afb00
bundled libevt commit 32988ad4a8545b8f8b70874173ea80d137cb7252
```

Version 1 uses the verified release archive
`osmos-0.20.1.tar.gz`. The archive SHA-256 is the trust anchor for both libosmos
and its bundled libevt sources. Tests must not require Git clone, submodule
initialization, or `git rev-parse` in archive mode.

The production script reads the selected release's real
`tools/install/packs.json`. The fixture preserves its `version`, `rig`, `files`,
`aliases`, and `packs` shape. Published inputs use `repo`, `revision`, `path`,
`bytes`, and `sha256`; derived outputs use `derive`, `path`, `bytes`, and
`sha256`; packs reference file IDs through `shards`. For example, the capacity
fixture models a 12-GiB fetched input, a one-byte patch, and a 20-GiB
`gguf_assemble` derived output. It does not invent `fetch_bytes`,
`derived_bytes`, or `disk_bytes` fields.

Capacity includes selected fetch inputs, derived outputs, ROCm, source, build,
and safety headroom. The 40-GiB-refuses / 64-GiB-accepts fixture corresponds to
12 + 20 + 2 + 2 + 4 + 8 GiB (plus the one-byte patch). Larger packs must derive a
larger requirement or require an explicit validated capacity override.

## Expected install order and version output

1. Validate inputs before privileged mutation.
2. Check capacity from the selected real-shaped manifest.
3. Install dependencies with apt, then install `huggingface_hub`/`hf` with pip.
4. Require every pip/huggingface_hub install before any curl download or make.
5. Fetch TheRock gfx1151 `7.14.1`; verify SHA-256 on stdin; extract into its isolated prefix.
6. Fetch `osmos-0.20.1.tar.gz`; verify SHA-256 on stdin; extract bundled libevt.
7. Build explicit `lib/libosmos.a`, `lib/libosmos_hip.a`, `serve`, and `api`
   targets with `ROCM=/opt/rocm-7.14.1` and `HIP_ARCH=gfx1151`.
8. Execute both new `bin/osmos-api --version` and `bin/osmos-serve --version`;
   require real output `osmos 0.20.1`, not `v0.20.1`.
9. Validate pack membership again against the acquired release, then invoke
   `tools/install/osmos_install.py --no-build --models ... <pack>`.
10. Generate `/opt/libosmos/libosmos.env`, install a standalone unit, enable/start it.

Checksum, build, version, pack, or capacity failure leaves no active release and
no started service. Never use target foreground `--serve` or `--upgrade` as the
systemd lifecycle.

## Service and config contract

Production path: `/opt/libosmos/current/bin/osmos-api` with the selected
`/opt/libosmos/current/configs/<pack>.json`. The unit must use
`EnvironmentFile=/opt/libosmos/libosmos.env`, `TimeoutStopSec=300`, bounded
`LimitNOFILE=65535`, `Restart=on-failure`, and `WantedBy=multi-user.target`.
The environment file contains:

```sh
LIBOSMOS_VERSION=v0.20.1
LIBOSMOS_PACK=osmos1.7b
LIBOSMOS_BIND=127.0.0.1
LIBOSMOS_PORT=8091
LIBOSMOS_RESOURCES=<validated resource description>
```

The unit or its wrapper passes `--host "$LIBOSMOS_BIND"` and
`--port "$LIBOSMOS_PORT"`. It must not pass `--serve` or `--upgrade`.

## Host creation and read-only preflight

Line 0 is the shebang. The next three Heretek bootstrap lines are the fork URL on
line 1, core path on line 2, and source command on line 3. The CT script uses
`APP="libosmos"`, tags `ai;llm;inference;rocm`, 8 CPU, 65536 MiB RAM, Ubuntu
24.04, unprivileged, and GPU enabled.

Before core `build_container` mutation, preflight refuses a missing Proxmox
host, non-amd64 architecture, anything other than exactly one PCI `1002:1586`,
additional AMD DRM nodes, missing `/dev/kfd`, missing AMD render node,
insufficient rootfs capacity, or storage without `O_DIRECT`. PCI/dev paths are
resolved below `LIBOSMOS_HOST_ROOT`.

Storage tests inject a real `storage.cfg` stanza through `LIBOSMOS_STORAGE_CFG`.
Production parses the selected rootdir `dir`/`btrfs` path; it must not call
`pvesm path <storage-id>`. Read-only `pveversion`, architecture, PCI, capacity,
and supported-storage `O_DIRECT` probes may run before refusal. LVM-thin, ZFS,
network, creation, and mutation commands may not. A real Python
`os.open(..., O_DIRECT)` probe runs only inside Bubblewrap against the temporary
storage path.

The mock core records actual runtime variables in `build.env` and uses the
established `pct exec <CTID> -- bash -s` install seam. No real Proxmox, package,
service, or network command is invoked.

## Update and rollback contract

`/usr/bin/update` reaches `update_script()`, which invokes
`/usr/local/bin/libosmos-update` directly inside the LXC. It does not use
`pct exec` and does not hold a second lock. `install/libosmos-update.sh` is the
single `flock -n` owner on `/opt/libosmos/.update.lock`.

The helper validates inputs, version pin membership, and capacity; unknown and
already-installed versions refuse/no-op before download or build. Synthetic
future versions appear only in `LIBOSMOS_TEST_VERSION_PINS`. It fetches and
verifies the archive on stdin, builds beside the active release, verifies both
real binary versions, refreshes the selected pack/config, and atomically swaps
`current`. `release_target()` resolves relative links from the link parent,
never process CWD; rollback snapshots retain raw `readlink` identity.

Before swap, unavailable release, checksum, build, version, pack, or disk failure
leaves `current`, config, service, and sentinel untouched. After swap, failed
restart/health restores the previous raw symlink and config and starts the
previous service again. Current, immediate previous, and original known-good
releases are retained; no failure path deletes the only known-good release.

## Metadata, documentation, and readiness honesty

`frontend/public/json/libosmos.json` must satisfy the checked-in frontend schema
shape: category `[20]`, `type: ct`, unprivileged, updateable, port `8091`, config
`/opt/libosmos/libosmos.env`, resources matching CT defaults, and
`install_methods[0].script = ct/libosmos.sh` pointing to a real file. Notes must
describe gfx1151/Strix Halo, storage, build time, and the unauthenticated API.
`docs/guides/libosmos.md` must include operator and real-host E2E procedures.

This contract task creates neither production file. No worker may create
`TEST_READY.md` without recorded real Proxmox + Strix Halo E2E evidence.
