"""Shared fixtures for the stdlib-only libosmos behavioral contracts.

No fixture executes a real Proxmox, package, service, or network command.  The
small Python dispatch stub is copied into every temporary mock bin directory;
its behavior is controlled only by JSON files in that test's temporary root.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from functools import lru_cache

REPO_ROOT = Path(__file__).resolve().parents[2]
HOST_SCRIPT = REPO_ROOT / "ct" / "libosmos.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "libosmos-install.sh"
UPDATE_SCRIPT = REPO_ROOT / "install" / "libosmos-update.sh"
CONTRACT_README = Path(__file__).with_name("README.md")
CATALOG_PATH = REPO_ROOT / "frontend" / "public" / "json" / "libosmos.json"

LIBOSMOS_VERSION = "v0.20.1"
LIBOSMOS_SHA256 = "7bb8724359159b5f09332bbf4eafea24316d5c88d777cf5280d7924d0303655c"
ROCM_VERSION = "7.14.1"
ROCM_SHA256 = "c40e8f2bd6630a7d11557c762b99c6fa8afb04c9bd0e51ed1675ee1ca24afb00"
LIBEVT_COMMIT = "32988ad4a8545b8f8b70874173ea80d137cb7252"
PROTECTED_BASENAME = "sabotage-if-mutated"
# Synthetic future releases exist only in this test-owned pin map.  Production
# updates must use their checked-in version -> archive SHA-256 map.
TEST_VERSION_PINS = {
    "v0.20.1": LIBOSMOS_SHA256,
    "v0.20.2": LIBOSMOS_SHA256,
    "v0.20.3": LIBOSMOS_SHA256,
}
DEFAULT_SCRIPT = """#!/usr/bin/env bash
printf '%s\\0' "$@" >"${MOCK_ARGV_OUT:?}"
printf '%s\\0' "${@: -1}" >"${MOCK_LAST_OUT:?}"
exit "${MOCK_EXIT_CODE:-0}"
"""

# These are the only host executables exposed inside the Bubblewrap root.
# sha256sum and python3 deliberately remain dispatcher mocks so fixture rules
# can inject checksum failures and observe installer subprocesses.
LOCAL_PRIMITIVES = (
    "bash",
    "sh",
    "env",
    "cp",
    "mkdir",
    "mktemp",
    "flock",
    "realpath",
    "ln",
    "mv",
    "rm",
    "chmod",
    "chown",
    "cmp",
    "install",
    "tee",
    "cat",
    "sed",
    "awk",
    "grep",
    "head",
    "tail",
    "cut",
    "tr",
    "sort",
    "uniq",
    "wc",
    "date",
    "stat",
    "readlink",
    "find",
    "xargs",
    "basename",
    "dirname",
    "nproc",
    "numfmt",
    "true",
    "false",
    "test",
)
PRIVILEGED_NETWORK_COMMANDS = (
    "pct",
    "pvesh",
    "pveversion",
    "pvesm",
    "lxc-attach",
    "apt",
    "apt-get",
    "systemctl",
    "networkctl",
    "curl",
    "wget",
    "git",
    "make",
    "cmake",
    "ninja",
    "python3",
    "pip",
    "pip3",
    "hf",
    "huggingface-cli",
    "tar",
    "sha256sum",
    "dpkg",
    "dpkg-query",
    "lspci",
    "uname",
    "hostname",
    "id",
    "getent",
    "groupadd",
    "useradd",
    "usermod",
    "df",
    "findmnt",
    "systemd-analyze",
    "sleep",
    "ping",
    "ip",
)
ABSOLUTE_COMMAND_RE = re.compile(
    r"(?:^|[;&|]\s*|\$\()\s*/(?:usr/)?s?bin/(?:pct|pvesh|lxc-attach|apt|apt-get|systemctl|curl|wget)\b"
)

# Read-only probes may run before a preflight refusal.  Everything else in the
# dispatcher command classes is mutation, execution, or network activity and
# must remain absent on a refused path.
READ_ONLY_PREFLIGHT_COMMANDS = {
    "pveversion",
    "dpkg",
    "lspci",
    "uname",
    "hostname",
    "pvesm",
    "df",
    "python3",
}


class CompletedProcess(subprocess.CompletedProcess):
    """CompletedProcess with the harness's concise combined-output accessor."""

    def output(self) -> str:
        return (self.stdout or "") + (self.stderr or "")


def execute_script_source(path: Path) -> str:
    """Read Bash source without executing it or its first-line interpreter."""
    return path.read_text(encoding="utf-8").split("\n", 1)[1]


def atomic_swap(link: Path, target: Path) -> None:
    """Atomically point *link* at *target* using a link-parent-relative target."""
    temporary = link.with_name(f".{link.name}.{os.getpid()}.new")
    relative = Path(os.path.relpath(target, start=link.parent))
    temporary.symlink_to(relative, target_is_directory=True)
    os.replace(temporary, link)


def release_target(link: Path) -> Path:
    """Resolve a current-symlink target relative to the link, never the CWD."""
    raw = Path(os.readlink(link))
    return raw if raw.is_absolute() else link.parent / raw


@lru_cache(maxsize=1)
def bubblewrap_available() -> bool:
    binary = shutil.which("bwrap", path="/usr/bin:/bin")
    if not binary:
        return False
    try:
        result = subprocess.run(
            [
                binary,
                "--unshare-all",
                "--die-with-parent",
                "--ro-bind",
                "/",
                "/",
                "/bin/true",
            ],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0


class ContractAssertions(unittest.TestCase):
    def assertBefore(self, before: str, after: str, transcript: object = None) -> None:
        self.assertIn(
            before, transcript if transcript is not None else self.command_names()
        )
        self.assertIn(
            after, transcript if transcript is not None else self.command_names()
        )
        self.assertLess(
            (transcript if transcript is not None else self.command_names()).index(
                before
            ),
            (transcript if transcript is not None else self.command_names()).index(
                after
            ),
            f"expected {before!r} before {after!r}",
        )

    def assertAllBefore(self, before: str, after: str) -> None:
        names = self.command_names()
        self.assertIn(before, names)
        self.assertIn(after, names)
        self.assertLess(
            max(i for i, name in enumerate(names) if name == before),
            min(i for i, name in enumerate(names) if name == after),
        )

    def assertRefusedBeforeMutation(
        self, result: subprocess.CompletedProcess[str], output: str
    ) -> None:
        self.assertNotEqual(
            result.returncode, 0, "invalid/refused input unexpectedly succeeded"
        )
        self.assertTrue(output), "refusal must be visible"
        for event in self.events():
            command = event["command"]
            argv = event["argv"]
            read_only = command in READ_ONLY_PREFLIGHT_COMMANDS and (
                command in {"pveversion", "lspci", "uname", "hostname"}
                or (command == "dpkg" and argv == ["--print-architecture"])
                or (command == "pvesm" and "status" in argv)
                or command == "df"
                or (
                    command == "python3"
                    and any("O_DIRECT" in argument for argument in argv)
                )
            )
            self.assertTrue(
                read_only,
                f"refused operation invoked non-read-only command: {command} {argv}",
            )
        self.assertFalse(
            (self.sandbox / "state" / "created").exists(),
            "container was created on refusal",
        )
        self.assertFalse(
            (self.sandbox / "container" / "created").exists(),
            "container was created on refusal",
        )

    def command_names(self) -> list[str]:
        return [event["command"] for event in self.events()]

    def calls(self, command: str) -> list[dict]:
        return [event for event in self.events() if event["command"] == command]

    def output(self, result=None) -> str:
        if result is None:
            return self.stdout + self.stderr
        return result.stdout + result.stderr

    def events(self) -> list[dict]:
        path = self.sandbox / "commands.jsonl"
        if not path.exists():
            return []
        return [
            json.loads(line)
            for line in path.read_text(encoding="utf-8").splitlines()
            if line
        ]


class MockSandbox(unittest.TestCase):
    """One isolated filesystem/process world per test method."""

    def setUp(self) -> None:
        self._temporary = tempfile.TemporaryDirectory(prefix="libosmos-contract-")
        self.addCleanup(self._temporary.cleanup)
        self.root = Path(self._temporary.name)
        self.sandbox = self.root / "sandbox"
        self.mock_bin = self.root / "bin"
        self.mock_bin.mkdir()
        self.sandbox.mkdir()
        (self.sandbox / "commands.jsonl").write_text("", encoding="utf-8")
        self.state: dict = {
            "rules": [],
            "default": {"exit": 0, "stdout": "", "stderr": ""},
        }
        self.state_path = self.sandbox / "state.json"
        self._save_state()
        self._write_stub()
        self.script = ""
        self.argv_file = self.sandbox / "default.argv"
        self.last_file = self.sandbox / "default.last"
        self.argv_file.write_bytes(b"")
        self.last_file.write_bytes(b"")
        self.install_files = self.sandbox / "install-files"
        self.install_files.mkdir()
        (self.sandbox / "home").mkdir()
        (self.sandbox / "tmp").mkdir()
        self.base_env = self.environment()

    def environment(self, **extra: str | None) -> dict[str, str]:
        env = {
            "PATH": str(self.mock_bin),
            "HOME": str(self.sandbox / "home"),
            "TMPDIR": str(self.sandbox / "tmp"),
            "LC_ALL": "C",
            "PYTHONDONTWRITEBYTECODE": "1",
            "MOCK_BIN": str(self.mock_bin),
            "MOCK_SANDBOX": str(self.sandbox),
            "MOCK_STATE": str(self.state_path),
            "MOCK_LOG": str(self.sandbox / "commands.jsonl"),
            "MOCK_ARGV_OUT": str(self.argv_file),
            "MOCK_LAST_OUT": str(self.last_file),
            "MOCK_CALL_FILE": str(self.sandbox / "call.json"),
            "MOCK_HANDOFF_DIR": str(self.sandbox / "handoff"),
            "LIBOSMOS_HOST_ROOT": str(self.sandbox / "host"),
            "LIBOSMOS_STORAGE_CFG": str(
                self.sandbox / "host" / "etc" / "pve" / "storage.cfg"
            ),
            "LIBOSMOS_CONTAINER_ROOT": str(self.sandbox / "container"),
            "LIBOSMOS_INSTALL_FILES": str(self.install_files),
            "LIBOSMOS_PYTHON": str(self.mock_bin / "python3"),
            "ROCM_DIR": str(self.sandbox / "container" / "opt" / "rocm-7.14.1"),
            "LIBOSMOS_TEST_MODE": "1",
            "LIBOSMOS_TEST_ALLOW_FIXTURE_PATHS": "1",
        }
        env.update({key: value for key, value in extra.items() if value is not None})
        return env

    def _save_state(self) -> None:
        self.state_path.write_text(json.dumps(self.state, indent=2), encoding="utf-8")

    def _write_stub(self) -> None:
        stub = self.mock_bin / "_libosmos_mock.py"
        stub.write_text(MOCK_STUB, encoding="utf-8")
        stub.chmod(0o755)
        for command in MOCK_COMMANDS:
            path = self.mock_bin / command
            if not path.exists() and not path.is_symlink():
                path.symlink_to(stub.name)
        for command in LOCAL_PRIMITIVES:
            target = shutil.which(command, path="/usr/bin:/bin")
            if command in {"bash", "sh"}:
                target = "/bin/bash" if command == "bash" else "/bin/sh"
            if not target:
                continue
            path = self.mock_bin / command
            if path.is_symlink():
                path.unlink()
            path.symlink_to(target)

    def rule(
        self,
        command: str,
        *,
        argv: list[str] | None = None,
        contains: list[str] | None = None,
        stdin_contains: list[str] | None = None,
        exit: int = 0,
        stdout: str = "",
        stderr: str = "",
        env: dict[str, str] | None = None,
        action: str | None = None,
        repeat: bool = False,
        cwd_contains: str | None = None,
    ) -> None:
        self.state["rules"].append(
            {
                "command": command,
                "argv": argv,
                "contains": contains,
                "stdin_contains": stdin_contains,
                "exit": exit,
                "stdout": stdout,
                "stderr": stderr,
                "env": env or {},
                "action": action,
                "repeat": repeat,
                "cwd_contains": cwd_contains,
            }
        )
        self._save_state()

    def host_fixture(
        self,
        *,
        pveversion: bool = True,
        architecture: str = "amd64",
        gpu: bool = True,
        extra_gfx1151: bool = False,
        extra_amd_drm: bool = False,
        kfd: bool = True,
        render: bool = True,
        storage_type: str = "dir",
        direct: bool = True,
        free_gib: int = 4096,
        storage: str = "fast",
    ) -> None:
        if not pveversion:
            (self.mock_bin / "pveversion").unlink()
        if architecture != "amd64":
            self.rule(
                "dpkg",
                argv=["--print-architecture"],
                stdout=architecture + "\n",
                repeat=True,
            )
            self.rule(
                "uname",
                argv=["-m"],
                stdout=architecture + "\n",
                repeat=True,
            )
        sysfs = self.sandbox / "host" / "sys" / "bus" / "pci" / "devices"
        sysfs.mkdir(parents=True)
        pci_lines = []
        if gpu:
            device = sysfs / "0000:84:00.0"
            device.mkdir()
            (device / "vendor").write_text("0x1002\n", encoding="utf-8")
            (device / "device").write_text("0x1586\n", encoding="utf-8")
            (device / "class").write_text("0x030000\n", encoding="utf-8")
            pci_lines.append(
                "84:00.0 VGA compatible controller [0300]: Advanced Micro Devices, Inc. [AMD/ATI] gfx1151 [1002:1586] (rev 00)\n"
            )
            audio = sysfs / "0000:84:00.2"
            audio.mkdir(exist_ok=True)
            (audio / "vendor").write_text("0x1002\n", encoding="utf-8")
            (audio / "device").write_text("0x1640\n", encoding="utf-8")
            (audio / "class").write_text("0x040300\n", encoding="utf-8")
            pci_lines.append(
                "84:00.2 Audio device [0403]: Advanced Micro Devices, Inc. [AMD/ATI] Device [1002:1640] (rev 00)\n"
            )
        if extra_gfx1151:
            device = sysfs / "0000:84:00.1"
            device.mkdir()
            (device / "vendor").write_text("0x1002\n", encoding="utf-8")
            (device / "device").write_text("0x1586\n", encoding="utf-8")
            (device / "class").write_text("0x030000\n", encoding="utf-8")
            pci_lines.append(
                "84:00.1 VGA compatible controller [0300]: Advanced Micro Devices, Inc. [AMD/ATI] gfx1151 [1002:1586] (rev 00)\n"
            )
        if extra_amd_drm:
            device = sysfs / "0000:85:00.0"
            device.mkdir()
            (device / "vendor").write_text("0x1002\n", encoding="utf-8")
            (device / "device").write_text("0x164e\n", encoding="utf-8")
            (device / "class").write_text("0x038000\n", encoding="utf-8")
            pci_lines.append(
                "85:00.0 Display controller [0380]: Advanced Micro Devices, Inc. [AMD/ATI] Device [1002:164e]\n"
            )
        dev = self.sandbox / "host" / "dev"
        (dev / "dri").mkdir(parents=True)
        if kfd:
            (dev / "kfd").touch()
        if render:
            (dev / "dri" / "renderD128").touch()
        if extra_amd_drm:
            (dev / "dri" / "renderD129").touch()
        storage_path = self.sandbox / "host" / "storage"
        storage_path.mkdir()
        storage_cfg = Path(self.base_env["LIBOSMOS_STORAGE_CFG"])
        storage_cfg.parent.mkdir(parents=True, exist_ok=True)
        if storage_type in {"dir", "btrfs"}:
            storage_detail = f"    path {storage_path}\n"
        elif storage_type == "nfs":
            storage_detail = "    server 192.0.2.1\n    export /fixture\n"
        elif storage_type == "lvmthin":
            storage_detail = "    vgname fixture-vg\n    thinpool fixture-pool\n"
        elif storage_type == "zfs":
            storage_detail = "    pool fixture-pool\n"
        else:
            storage_detail = ""
        storage_cfg.write_text(
            f"{storage_type}: {storage}\n"
            f"{storage_detail}"
            "    content rootdir\n"
            "    maxfiles 0\n",
            encoding="utf-8",
        )
        self.rule(
            "pvesm",
            contains=["status"],
            stdout=self.storage_table(storage_type, free_gib, storage),
            repeat=True,
        )
        self.rule(
            "lspci",
            contains=["-nnk"],
            stdout="".join(pci_lines),
            repeat=True,
        )
        self.rule(
            "lspci",
            contains=["1002:1586"],
            stdout="".join(pci_lines),
            repeat=True,
        )

    def storage_table(
        self, kind: str = "dir", free_gib: int = 4096, storage: str = "fast"
    ) -> str:
        return (
            "Name             Type     Status           Total            Used             Available        %\n"
            f"{storage:<16} {kind:<8} active            {free_gib * 1048576:<16} 0                {free_gib * 1048576:<16} 0.00%\n"
        )

    def storage_fixture(self, *, direct: bool = True) -> None:
        self.rule(
            "python3",
            contains=["O_DIRECT"],
            action="odirect-probe",
            stdout="O_DIRECT probe succeeded\n" if direct else "",
            exit=0 if direct else 95,
            stderr="" if direct else "[Errno 95] Operation not supported\n",
            repeat=True,
        )

    def pack_manifest(
        self,
        *,
        available_gib: int = 2048,
        large: bool = False,
        pack: str = "osmos1.7b",
        unknown: bool = False,
    ) -> Path:
        """Write a minimal manifest with libosmos's real files/packs schema.

        Capacity is derived from published input ``bytes`` and derived output
        ``bytes``; the invented fetch_bytes/derived_bytes/disk_bytes fields are
        deliberately absent.
        """
        sizes = {
            "osmos1.7b": (12 * 1024**3, 20 * 1024**3),
            "osmos7b": (40 * 1024**3, 120 * 1024**3),
        }
        if large:
            sizes["osmos70b"] = (140 * 1024**3, 500 * 1024**3)
        files = {}
        packs = {}
        for name, (fetch_bytes, derived_bytes) in sizes.items():
            fetched = f"{name}-q8_0"
            derived = f"{name}-derived"
            patch = f"{name}-patch"
            files[fetched] = {
                "repo": "fixture/models",
                "revision": "a" * 40,
                "path": f"{fetched}.gguf",
                "bytes": fetch_bytes,
                "sha256": hashlib.sha256(fetched.encode()).hexdigest(),
            }
            files[patch] = {
                "repo": "fixture/models",
                "revision": "b" * 40,
                "path": f"{patch}.gguf",
                "bytes": 1,
                "sha256": hashlib.sha256(patch.encode()).hexdigest(),
            }
            files[derived] = {
                "derive": {
                    "with": "gguf_assemble",
                    "base": [fetched],
                    "delta": patch,
                    "shard": 1,
                },
                "path": f"{derived}.gguf",
                "bytes": derived_bytes,
                "sha256": hashlib.sha256(derived.encode()).hexdigest(),
            }
            packs[name] = {
                "title": f"{name} fixture",
                "shards": [derived],
                "gpu_gib": 7,
                "table": None,
                "picks": None,
                "drafter": [],
                "overlay": None,
                "rig": {
                    "id": name,
                    "max_tokens": 1024,
                    "reserve": 1024,
                    "efforts": ["high"],
                    "effort": "high",
                    "aliases": [name],
                },
                "settings": {"max_context": 4096, "max_tokens": 1024},
            }
        if unknown:
            packs.pop(pack, None)
        manifest = self.sandbox / "packs.json"
        manifest.write_text(
            json.dumps(
                {
                    "version": 1,
                    "rig": {
                        "repo": "fixture/rig",
                        "version": "v0.0.1",
                        "install_sha256": "c" * 64,
                    },
                    "files": files,
                    "aliases": {},
                    "packs": packs,
                },
                indent=2,
            ),
            encoding="utf-8",
        )
        self.rule(
            "df",
            contains=[str(self.sandbox / "container")],
            stdout=f"Filesystem 1K-blocks Used Available Use% Mounted on\nfixture {available_gib * 1048576} 0 {available_gib * 1048576} 0% {self.sandbox / 'container'}\n",
            repeat=True,
        )
        return manifest

    def install_environment(self, **extra: str) -> dict[str, str]:
        pin_map = self.sandbox / "version-pins.json"
        pin_map.write_text(json.dumps(TEST_VERSION_PINS, indent=2), encoding="utf-8")
        values = {
            "LIBOSMOS_PACK": "osmos1.7b",
            "LIBOSMOS_VERSION": LIBOSMOS_VERSION,
            "ROCM_VERSION": ROCM_VERSION,
            "ROCM_SHA256": ROCM_SHA256,
            "LIBOSMOS_SHA256": LIBOSMOS_SHA256,
            "LIBEVT_COMMIT": LIBEVT_COMMIT,
            "ROCM_TARBALL_URL": "https://fixture.invalid/therock-dist-linux-gfx1151-7.14.1.tar.gz",
            "LIBOSMOS_ARCHIVE_URL": "https://fixture.invalid/osmos-0.20.1.tar.gz",
            "MOCK_BUILD_TARGET": str(self.sandbox / "build-target"),
            "MOCK_STAGED_SOURCE": str(self.sandbox / "staging"),
            "MOCK_BUILT_VERSION": LIBOSMOS_VERSION,
            "MOCK_SOURCE_SHA256": LIBOSMOS_SHA256,
            "MOCK_ARCHIVED_LIBEVT_COMMIT": LIBEVT_COMMIT,
            "LIBOSMOS_TEST_PACKS_MANIFEST": str(self.sandbox / "packs.json"),
            "LIBOSMOS_TEST_VERSION_PINS": str(pin_map),
            "LIBOSMOS_TEST_UPDATE_SCRIPT": str(UPDATE_SCRIPT),
            "MOCK_CHECKSUM_RESULTS": json.dumps(
                {
                    ROCM_SHA256: "ok",
                    LIBOSMOS_SHA256: "ok",
                },
                sort_keys=True,
            ),
        }
        values.update(extra)
        return self.environment(**values)

    def install_fixture(self, **extra: str) -> dict[str, str]:
        """Complete, runnable success world for a conforming installer."""
        self.pack_manifest(available_gib=2048)
        fixtures = self.sandbox / "fixtures"
        fixtures.mkdir(exist_ok=True)
        (fixtures / "rocm.tar.gz").write_bytes(b"pinned gfx1151 ROCm fixture bytes\n")
        (fixtures / "libosmos.tar.gz").write_bytes(b"libosmos source fixture bytes\n")
        for command in (
            "apt",
            "apt-get",
            "pip",
            "pip3",
            "hf",
            "huggingface-cli",
        ):
            self.rule(command, stdout="", repeat=True)
        self.rule("curl", contains=["-o"], action="copy-download", repeat=True)
        self.rule("tar", contains=["-xzf"], action="extract-archive", repeat=True)
        self.rule("make", contains=["-j"], action="build", repeat=True)
        self.rule("python3", action="execute-last", repeat=True)
        self.rule("python3", contains=["-m", "venv"], action="create-venv", repeat=True)
        self.rule("curl", contains=["/health"], stdout='{"status":"ok"}', repeat=True)
        self.rule("systemctl", stdout="", repeat=True)
        return self.install_environment(**extra)

    def core_handoff(self, *, ctid: str = "901") -> None:
        handoff = Path(self.base_env["MOCK_HANDOFF_DIR"])
        handoff.mkdir(parents=True, exist_ok=True)
        install = self.install_files / "install.sh"
        install.write_text(
            INSTALL_SCRIPT.read_text(encoding="utf-8")
            if INSTALL_SCRIPT.is_file()
            else "#!/usr/bin/env bash\nprintf 'missing production libosmos installer fixture\\n' >&2\nexit 126\n",
            encoding="utf-8",
        )
        # bash -s receives the installer on stdin, not in argv. The dispatcher
        # captures those bytes and verifies the expected installer metadata.
        self.rule(
            "pct",
            argv=["exec", ctid, "--", "bash", "-s"],
            stdin_contains=["libosmos"],
            action="capture-stdin",
            repeat=True,
        )

    def core_fixture(self, *, ctid: str = "901") -> Path:
        """Install the mock core seam and its runtime build.env serializer."""
        self.core_handoff(ctid=ctid)
        core = self.sandbox / "core" / "core"
        core.mkdir(parents=True)
        (core / "build.func").write_text(
            "#!/usr/bin/env bash\n"
            "function header_info() { :; }\n"
            "function variables() { :; }\n"
            "function color() { :; }\n"
            "function catch_errors() { :; }\n"
            "function start() { :; }\n"
            "function build_container() {\n"
            '  mkdir -p "$LIBOSMOS_CONTAINER_ROOT"\n'
            "  printf 'create\\n' >\"$LIBOSMOS_CONTAINER_ROOT/created\"\n"
            '  local build_env="$MOCK_HANDOFF_DIR/build.env"\n'
            "  printf 'var_cpu=sentinel-cpu\\nvar_ram=sentinel-ram\\nAPP=sentinel-app\\n' >\"$build_env\"\n"
            "  local name\n"
            "  {\n"
            "    for name in APP CTID var_tags var_cpu var_ram var_disk var_os var_version var_unprivileged var_gpu var_container_storage; do\n"
            '      printf \'%s=%s\\n\' "$name" "${!name-}"\n'
            "    done\n"
            '  } >"$build_env"\n'
            '  local source="${LIBOSMOS_INSTALL_FILES}/install.sh"\n'
            '  pct exec "${CTID:-901}" -- bash -s <"$source"\n'
            "}\n"
            "function description() { :; }\n"
            "function msg_info() { printf '%s\\n' \"$*\"; }\n"
            "function msg_ok() { printf '%s\\n' \"$*\"; }\n"
            "function msg_warn() { printf 'WARNING: %s\\n' \"$*\" >&2; }\n"
            "function msg_error() { printf 'ERROR: %s\\n' \"$*\" >&2; return 1; }\n"
            "function check_container_storage() { :; }\n"
            "function check_container_resources() { :; }\n"
            "function update_os() { :; }\n",
            encoding="utf-8",
        )
        return core

    def function_environment(
        self, *functions: str, **extra: str | None
    ) -> dict[str, str]:
        env = self.environment(**extra)
        definitions = "\n".join(f"function {name}() {{ :; }}\n" for name in functions)
        env["LIBOSMOS_TEST_STUB_FUNCTIONS"] = definitions
        return env

    def _containment_command(
        self, argv: list[str], cwd: Path, *, allow_loopback: bool = False
    ) -> list[str]:
        if not bubblewrap_available():
            raise RuntimeError(
                "Bubblewrap containment is unavailable; refusing to execute contract scripts"
            )
        bwrap = shutil.which("bwrap", path="/usr/bin:/bin")
        isolation = (
            ["--unshare-user", "--unshare-pid", "--unshare-uts", "--unshare-ipc"]
            if allow_loopback
            else ["--unshare-all"]
        )
        command = [
            bwrap,
            *isolation,
            "--die-with-parent",
            "--new-session",
            "--proc",
            "/proc",
            "--dev",
            "/dev",
            "--tmpfs",
            "/usr/bin",
            "--tmpfs",
            "/usr/sbin",
            "--tmpfs",
            "/usr/local",
            "--ro-bind-try",
            "/usr/lib",
            "/usr/lib",
            "--ro-bind-try",
            "/usr/lib64",
            "/usr/lib64",
            "--symlink",
            "usr/bin",
            "/bin",
            "--symlink",
            "usr/sbin",
            "/sbin",
            "--symlink",
            "usr/lib",
            "/lib",
            "--symlink",
            "usr/lib64",
            "/lib64",
            "--dir",
            "/etc",
            "--dir",
            "/tmp",
            "--dir",
            "/home",
            "--dir",
            "/root",
            "--bind",
            str(self.root),
            str(self.root),
            "--ro-bind",
            str(REPO_ROOT),
            str(REPO_ROOT),
            "--chdir",
            str(cwd),
        ]
        for name in ("python3", *LOCAL_PRIMITIVES):
            target = shutil.which(name, path="/usr/bin:/bin")
            if name in {"bash", "sh"}:
                target = "/bin/bash" if name == "bash" else "/bin/sh"
            if not target:
                raise RuntimeError(f"required contained primitive is missing: {name}")
            resolved = Path(target).resolve()
            command.extend(["--ro-bind", str(resolved), f"/usr/bin/{name}"])
        command.extend(["--", *argv])
        return command

    def sandbox_run(
        self,
        argv: list[str],
        *,
        env: dict[str, str] | None = None,
        cwd: Path | None = None,
        timeout: int = 30,
        input_text: str | None = None,
        allow_loopback: bool = False,
    ) -> CompletedProcess:
        working = cwd or self.sandbox
        result = subprocess.run(
            self._containment_command(argv, working, allow_loopback=allow_loopback),
            env=env or self.base_env,
            cwd=working,
            input=input_text,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return CompletedProcess(
            result.args, result.returncode, result.stdout, result.stderr
        )

    def source(
        self,
        path: Path,
        *,
        functions: tuple[str, ...] = (),
        call: str = "",
        extra_env: dict[str, str | None] | None = None,
        cwd: Path | None = None,
        timeout: int = 30,
    ) -> subprocess.CompletedProcess[str]:
        self.script = execute_script_source(path)
        env = self.function_environment(*functions, **(extra_env or {}))
        driver = self.sandbox / "source-driver.sh"
        driver.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'if [[ -n "${LIBOSMOS_TEST_STUB_FUNCTIONS:-}" ]]; then\n'
            '  builtin source /dev/stdin <<<"$LIBOSMOS_TEST_STUB_FUNCTIONS"\n'
            "fi\n"
            'builtin source /dev/stdin <<<"$LIBOSMOS_SCRIPT_SOURCE"\n'
            f"{call}\n",
            encoding="utf-8",
        )
        driver.chmod(0o755)
        env["LIBOSMOS_SCRIPT_SOURCE"] = self.script
        return self.sandbox_run(
            ["/bin/bash", str(driver)],
            env=env,
            cwd=cwd or self.sandbox,
            timeout=timeout,
        )

    def run_script(
        self,
        path: Path,
        *,
        args: tuple[str, ...] = (),
        extra_env: dict[str, str | None] | None = None,
        cwd: Path | None = None,
        timeout: int = 30,
    ) -> subprocess.CompletedProcess[str]:
        env = self.function_environment(**(extra_env or {}))
        return self.sandbox_run(
            ["/bin/bash", str(path), *args],
            env=env,
            cwd=cwd or self.sandbox,
            timeout=timeout,
        )

    def release(self, version: str = "v0.20.1") -> Path:
        base = self.sandbox / "container" / "opt" / "libosmos"
        release = base / "releases" / version
        (release / "bin").mkdir(parents=True, exist_ok=True)
        (release / "configs").mkdir()
        api = release / "bin" / "osmos-api"
        binary_version = version.removeprefix("v")
        api.write_text(
            "#!/usr/bin/env bash\n"
            f'if [[ "${{1:-}}" == "--version" ]]; then printf "%s\\n" "osmos {binary_version}"; exit 0; fi\n'
            'printf "unexpected api invocation\\n" >&2\nexit 97\n',
            encoding="utf-8",
        )
        api.chmod(0o755)
        serve = release / "bin" / "osmos-serve"
        serve.write_text(
            "#!/usr/bin/env bash\n"
            f'if [[ "${{1:-}}" == "--version" ]]; then printf "%s\\n" "osmos {binary_version}"; exit 0; fi\n'
            "exit 0\n",
            encoding="utf-8",
        )
        serve.chmod(0o755)
        (release / "lib").mkdir()
        (release / "lib" / "libosmos.a").write_bytes(b"fixture library")
        (release / "lib" / "libosmos_hip.a").write_bytes(b"fixture HIP library")
        config = release / "configs" / "osmos1.7b.json"
        config.write_text(
            json.dumps({"model": "osmos1.7b", "max_tokens": 4096}), encoding="utf-8"
        )
        (base / "models").mkdir(parents=True, exist_ok=True)
        (base / "models" / PROTECTED_BASENAME).write_text(
            "known good\n", encoding="utf-8"
        )
        (base / "libosmos.env").write_text(
            "LIBOSMOS_PACK=osmos1.7b\nLIBOSMOS_VERSION=v0.20.1\nLIBOSMOS_BIND=127.0.0.1\nLIBOSMOS_PORT=8091\nLIBOSMOS_RESOURCES=fixture\n",
            encoding="utf-8",
        )
        unit = (
            self.sandbox
            / "container"
            / "etc"
            / "systemd"
            / "system"
            / "libosmos.service"
        )
        unit.parent.mkdir(parents=True, exist_ok=True)
        unit.write_text(
            "[Unit]\nDescription=libosmos inference (gfx1151)\nAfter=network-online.target\n"
            "[Service]\nType=simple\nEnvironmentFile=/opt/libosmos/libosmos.env\n"
            "ExecStart=/opt/libosmos/current/bin/osmos-api --config /opt/libosmos/current/configs/${LIBOSMOS_PACK}.json --host ${LIBOSMOS_BIND} --port ${LIBOSMOS_PORT}\n"
            "KillMode=mixed\nTimeoutStopSec=300\nLimitNOFILE=65535\nLimitMEMLOCK=infinity\nRestart=on-failure\n"
            "[Install]\nWantedBy=multi-user.target\n",
            encoding="utf-8",
        )
        venv_bin = base / ".venv" / "bin"
        venv_bin.mkdir(parents=True, exist_ok=True)
        stub = self.mock_bin / "_libosmos_mock.py"
        for exe in ("pip", "pip3", "python", "python3"):
            link = venv_bin / exe
            try:
                if link.is_symlink() or link.exists():
                    link.unlink()
            except FileNotFoundError:
                pass
            try:
                link.symlink_to(stub)
            except FileExistsError:
                pass
        if not (base / "current").exists():
            atomic_swap(base / "current", release)
        self.rule(
            "systemctl",
            contains=["is-active", "libosmos.service"],
            stdout="active\n",
            repeat=True,
        )
        return release

    def update_fixture(self, *, version: str = "v0.20.2") -> None:
        """Complete archive-mode update world with a test-only version pin map."""
        env = self.install_fixture()
        self.previous = self.release("v0.20.1")
        self.target_version = version
        self.base = self.sandbox / "container" / "opt" / "libosmos"
        self.current = self.base / "current"
        for argv in (
            ["stop", "libosmos.service"],
            ["start", "libosmos.service"],
            ["restart", "libosmos.service"],
            ["daemon-reload"],
            ["is-active", "libosmos.service"],
        ):
            self.rule(
                "systemctl",
                argv=argv,
                stdout="active\n" if argv[0] == "is-active" else "",
                repeat=True,
            )
        self.rule("make", contains=["-j"], action="build-in-place", repeat=True)
        self.rule("curl", contains=["-o"], action="copy-download", repeat=True)
        self.rule("tar", contains=["-xzf"], action="extract-archive", repeat=True)
        self.rule("python3", contains=["-c"], action="read-pin-map", repeat=True)
        env.pop("MOCK_BUILD_TARGET", None)
        env.update(
            {
                "LIBOSMOS_VERSION": version,
                "LIBOSMOS_PACK": "osmos1.7b",
                "LIBOSMOS_BIND": "127.0.0.1",
                "LIBOSMOS_PORT": "8091",
                "LIBOSMOS_ARCHIVE_URL": (
                    f"https://fixture.invalid/osmos-{version.removeprefix('v')}.tar.gz"
                ),
                "MOCK_STAGED_SOURCE": str(self.sandbox / "staging"),
                "MOCK_BUILT_VERSION": version,
                "MOCK_SOURCE_SHA256": TEST_VERSION_PINS[version],
            }
        )
        self.env = env


class ContractCase(ContractAssertions, MockSandbox):
    """Convenience base used by the test modules."""


MOCK_COMMANDS = tuple(dict.fromkeys((*PRIVILEGED_NETWORK_COMMANDS, *LOCAL_PRIMITIVES)))

# The stub intentionally supports only local filesystem operations.  Any command
# without a fixture rule is a test failure, never permission to touch the host.
MOCK_STUB = r"""#!/usr/bin/python3
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time

sandbox = Path(os.environ["MOCK_SANDBOX"])
state_path = Path(os.environ["MOCK_STATE"])
log_path = Path(os.environ["MOCK_LOG"])
argv = sys.argv[1:]
name = Path(sys.argv[0]).name
cwd = Path.cwd()
state = json.loads(state_path.read_text(encoding="utf-8"))
stdin_cache = None
def read_stdin():
    global stdin_cache
    if stdin_cache is None:
        stdin_cache = sys.stdin.buffer.read()
    return stdin_cache
needs_stdin = name in {"sha256sum", "pct"} or any(
    candidate.get("command") == name and candidate.get("stdin_contains")
    for candidate in state.get("rules", [])
)
stdin_data = read_stdin() if needs_stdin and not sys.stdin.isatty() else b""
stdin_text = stdin_data.decode("utf-8", "replace")
entry = {
    "command": name, "argv": argv, "cwd": str(cwd), "env": dict(os.environ),
    "pid": os.getpid(), "stdin_bytes": len(stdin_data),
    "stdin_sha256": hashlib.sha256(stdin_data).hexdigest(),
    "stdin_preview": stdin_text[:8192],
}
if name == "systemctl" and "start" in argv:
    try:
        container_root = os.environ.get("LIBOSMOS_CONTAINER_ROOT", "")
        if container_root:
            cur = Path(container_root) / "opt" / "libosmos" / "current"
            if cur.is_symlink():
                entry["current_target"] = os.readlink(cur)
    except OSError:
        pass
with log_path.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(entry, sort_keys=True) + "\n")
(sandbox / "call.json").write_text(json.dumps(entry, indent=2), encoding="utf-8")
Path(os.environ["MOCK_ARGV_OUT"]).write_bytes(b"\0".join(os.fsencode(a) for a in argv))
Path(os.environ["MOCK_LAST_OUT"]).write_bytes(os.fsencode(argv[-1] if argv else ""))
counts_path = sandbox / "counts.json"
counts = json.loads(counts_path.read_text(encoding="utf-8")) if counts_path.exists() else {}
rule = None
# Last matching rule wins. This lets a test append a narrow failure after a
# broad repeat=True success rule without mutating or special-casing production.
for candidate in reversed(state.get("rules", [])):
    if candidate["command"] != name:
        continue
    if candidate.get("argv") is not None and candidate["argv"] != argv:
        continue
    if candidate.get("contains") is not None and not all(
        any(part in argument for argument in argv) for part in candidate["contains"]
    ):
        continue
    if candidate.get("stdin_contains") is not None and not all(part in stdin_text for part in candidate["stdin_contains"]):
        continue
    if candidate.get("cwd_contains") is not None and candidate["cwd_contains"] not in str(cwd):
        continue
    if any(os.environ.get(key) != value for key, value in candidate.get("env", {}).items()):
        continue
    key = hashlib.sha256(json.dumps(candidate, sort_keys=True).encode()).hexdigest()
    count = counts.get(key, 0)
    if count and not candidate.get("repeat"):
        continue
    counts[key] = count + 1
    rule = candidate
    break
counts_path.write_text(json.dumps(counts), encoding="utf-8")
if rule is None:
    rule = state.get("default", {})
stdout = rule.get("stdout", "")
stderr = rule.get("stderr", "")
exit_code = int(rule.get("exit", 0))
action = rule.get("action")
if action == "execute-last":
    target_index = next(
        (
            index
            for index, argument in enumerate(argv)
            if argument.endswith((".py", ".sh")) and Path(argument).is_file()
        ),
        len(argv) - 1 if argv else -1,
    )
    target = Path(argv[target_index]) if target_index >= 0 else Path("")
    if exit_code == 0 and target.is_file():
        env = dict(os.environ)
        env["LIBOSMOS_EXECUTED_SOURCE"] = str(target)
        interpreter = "/usr/bin/python3" if target.suffix == ".py" else "/bin/bash"
        forwarded = argv[:target_index] + argv[target_index + 1 :]
        result = subprocess.run([interpreter, str(target), *forwarded], env=env, cwd=cwd)
        raise SystemExit(result.returncode)
elif action == "read-pin-map":
    result = subprocess.run(["/usr/bin/python3", *argv], env=dict(os.environ), cwd=cwd)
    raise SystemExit(result.returncode)
elif action == "capture-stdin":
    handoff = Path(os.environ["MOCK_HANDOFF_DIR"])
    handoff.mkdir(parents=True, exist_ok=True)
    (handoff / "install.sh").write_bytes(stdin_data)
    (handoff / "pct.argv").write_text(json.dumps(argv), encoding="utf-8")
elif action in {"build", "build-in-place"}:
    target = (
        Path(argv[argv.index("-C") + 1])
        if action == "build-in-place" and "-C" in argv
        else cwd
        if action == "build-in-place"
        else Path(os.environ.get("MOCK_BUILD_TARGET", sandbox / "build-target"))
    )
    if exit_code == 0:
        target.mkdir(parents=True, exist_ok=True)
        for artifact in ("libosmos.a", "libosmos_hip.a"):
            path = target / "lib" / artifact
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture")
        built_version = os.environ.get("MOCK_BUILT_VERSION", "v0.20.1")
        if built_version.startswith("v"):
            built_version = built_version[1:]
        for binary in ("osmos-serve", "osmos-api"):
            path = target / "bin" / binary
            path.parent.mkdir(parents=True, exist_ok=True)
            logger = (
                "import json,os,sys\n"
                "from pathlib import Path\n"
                "entry={'command':Path(sys.argv[1]).name,'argv':sys.argv[2:],"
                "'cwd':str(Path.cwd()),'env':dict(os.environ),'pid':os.getpid()}\n"
                "with (Path(os.environ['MOCK_SANDBOX'])/'commands.jsonl').open('a') as handle:\n"
                "    handle.write(json.dumps(entry,sort_keys=True)+'\\n')\n"
            )
            path.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f"if [[ \"${{1:-}}\" == \"--version\" ]]; then\n"
                f"  /usr/bin/python3 -c {shlex.quote(logger)} \"$0\" \"$@\"\n"
                f"  printf '%s\\n' \"osmos {built_version}\"\n"
                "  exit 0\nfi\nexit 0\n"
            )
            path.chmod(0o755)
        (target / "build").mkdir(exist_ok=True)
        (target / "build" / "built").write_text("yes\n")
elif action == "copy-download":
    if exit_code == 0:
        destination = Path(argv[argv.index("-o") + 1])
        destination.parent.mkdir(parents=True, exist_ok=True)
        url = next((arg for arg in argv if arg.startswith("https://") or arg.startswith("http://")), "")
        fixtures = sandbox / "fixtures"
        if "therock" in url:
            source = fixtures / "rocm.tar.gz"
            destination.write_bytes(source.read_bytes())
        elif "libosmos-update.sh" in url:
            update_src = Path(os.environ.get("LIBOSMOS_TEST_UPDATE_SCRIPT", ""))
            if update_src.is_file():
                destination.write_bytes(update_src.read_bytes())
            else:
                sys.stderr.write("mock copy-download: missing LIBOSMOS_TEST_UPDATE_SCRIPT for updater URL\n")
                raise SystemExit(1)
        else:
            source = fixtures / "libosmos.tar.gz"
            destination.write_bytes(source.read_bytes())
elif action == "extract-archive":
    if exit_code == 0:
        destination = Path(argv[argv.index("-C") + 1]) if "-C" in argv else cwd
        destination.mkdir(parents=True, exist_ok=True)
        if destination.resolve() == Path(os.environ.get("ROCM_DIR", "")).resolve():
            (destination / ".fixture-version").write_text(os.environ.get("ROCM_VERSION", "7.14.1"))
        else:
            staging = destination
            staging.mkdir(parents=True, exist_ok=True)
            libevt = staging / "third_party" / "libevt"
            (libevt / "src").mkdir(parents=True, exist_ok=True)
            (libevt / "include").mkdir(exist_ok=True)
            (libevt / "src" / "fixture.c").write_text("/* bundled libevt fixture */\n")
            (libevt / ".fixture-commit").write_text(
                os.environ.get("MOCK_ARCHIVED_LIBEVT_COMMIT", "32988ad4a8545b8f8b70874173ea80d137cb7252") + "\n"
            )
            (staging / "tools" / "install").mkdir(parents=True, exist_ok=True)
            (staging / "tools" / "install" / "packs.json").write_bytes((sandbox / "packs.json").read_bytes())
            (staging / "tools" / "install" / "osmos_install.py").write_text(
                "#!/usr/bin/python3\n"
                "import os,sys\n"
                "from pathlib import Path\n"
                "Path(os.environ['MOCK_SANDBOX'],'pack-installed').write_text(' '.join(sys.argv[1:]))\n"
            )
            (staging / "Makefile").write_text(
                "lib/libosmos.a lib/libosmos_hip.a serve api:\n\t@echo fixture\n"
            )
elif action == "extract-rocm":
    target = Path(os.environ.get("ROCM_DIR", "/opt/rocm-7.14.1"))
    target.mkdir(parents=True, exist_ok=True)
    (target / ".fixture-version").write_text(os.environ.get("ROCM_VERSION", "7.14.1"))
elif action == "start-server":
    port = int(os.environ.get("MOCK_SERVER_PORT", argv[-1] if argv and argv[-1].isdigit() else "8091"))
    log = sandbox / "server.json"
    log.write_text(json.dumps({"bind": argv[-3] if len(argv) >= 3 else "127.0.0.1", "port": port, "pid": os.getpid()}))
    # A child process proves the mocked service really became reachable.  The
    # stdlib server is local-only even if a malicious bind reaches this branch.
    code = '''import http.server,json,os,socket,time
from pathlib import Path
p=Path(os.environ['MOCK_SANDBOX'])/'server.json'
d=json.loads(p.read_text())
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ('/health','/v1/models'):
            self.send_error(404)
            return
        body=json.dumps({"status": "ok"} if self.path=="/health" else {"data": []}).encode()
        self.send_response(200)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self,*args):
        pass
s=http.server.HTTPServer((d['bind'],d['port']),H)
(p.parent/'server.ready').write_text('ready')
s.serve_forever()
'''
    child = subprocess.Popen(["/usr/bin/python3", "-c", code], env=dict(os.environ),
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    log.write_text(json.dumps({"bind": argv[-3] if len(argv) >= 3 else "127.0.0.1", "port": port, "pid": child.pid}))
    (sandbox / "server.pid").write_text(str(child.pid))
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        if (sandbox / "server.ready").exists():
            break
        if child.poll() is not None:
            detail = child.stderr.read().strip()
            stderr = "mock HTTP fixture failed to start: " + detail + "\n"
            exit_code = exit_code or 1
            break
        time.sleep(0.02)
    else:
        child.terminate()
        stderr = "mock HTTP fixture readiness timed out\n"
        exit_code = exit_code or 1
elif action == "stop-server":
    pid_file = sandbox / "server.pid"
    if pid_file.exists():
        try:
            os.kill(int(pid_file.read_text()), 15)
        except ProcessLookupError:
            pass
elif action == "check-lock":
    if os.environ.get("MOCK_LOCK_HELD") == "1":
        stderr = stderr or "another update is running\n"
        exit_code = exit_code or 1
elif action == "service-state":
    path = sandbox / "service.state"
    path.write_text((argv[-2] if len(argv) >= 2 else "start") + "\n")
elif action == "noop":
    pass
elif action == "odirect-probe":
    # Run the real probe only inside Bubblewrap and only against fixture paths.
    if exit_code == 0:
        result = subprocess.run(["/usr/bin/python3", *argv], env=dict(os.environ), cwd=cwd)
        raise SystemExit(result.returncode)
elif action == "create-venv":
    venv_candidates = [a for a in argv if not a.startswith("-") and a not in {"-m", "venv"}]
    if venv_candidates:
        venv_dir = Path(venv_candidates[-1])
        if not venv_dir.is_absolute():
            venv_dir = cwd / venv_dir
        bin_dir = venv_dir / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        mock_bin_dir = Path(os.environ.get("MOCK_BIN", ""))
        stub = mock_bin_dir / "_libosmos_mock.py"
        for exe in ("pip", "pip3", "python", "python3"):
            link = bin_dir / exe
            try:
                if link.is_symlink() or link.exists():
                    link.unlink()
            except FileNotFoundError:
                pass
            try:
                if stub.is_file():
                    link.symlink_to(stub)
                else:
                    link.write_text("#!/usr/bin/env bash\nexit 0\n")
                    link.chmod(0o755)
            except FileExistsError:
                pass

if name in {"pct", "pvesh", "pvesm", "lxc-attach", "apt", "apt-get", "systemctl", "curl", "wget", "git", "pip", "pip3", "hf", "huggingface-cli", "make", "cmake", "ninja", "ip", "ping"} and rule is state.get("default", {}):
    # An absent rule is not consent to run a privileged/network command or a
    # successful no-op. Fixtures must declare the exact expected interaction.
    stderr = f"mock refusal: no fixture rule for {name} {' '.join(argv)}\n"
    exit_code = 97

if name == "pveversion":
    if rule is state.get("default", {}):
        stdout = stdout or "pve-manager/9.0/15:00000000\n"
if name == "sha256sum" and rule is state.get("default", {}):
    check_mode = any(arg in {"-c", "--check"} for arg in argv)
    candidates = [Path(arg) for arg in argv if not arg.startswith("-")]
    if check_mode:
        lines = stdin_text.splitlines()
        if not lines:
            sys.stderr.write("sha256sum: no checksum lines on stdin\n")
            raise SystemExit(1)
        parsed = []
        for line in lines:
            match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](.+)", line)
            if not match:
                sys.stderr.write(f"sha256sum: malformed checksum line: {line!r}\n")
                raise SystemExit(1)
            parsed.append((match.group(1).lower(), match.group(2)))
        overrides = json.loads(os.environ.get("MOCK_CHECKSUM_RESULTS", "{}"))
        if not isinstance(overrides, dict):
            sys.stderr.write("sha256sum: MOCK_CHECKSUM_RESULTS must be an object\n")
            raise SystemExit(1)
        failed = False
        for expected, filename in parsed:
            path = Path(filename)
            if not path.is_file():
                sys.stderr.write(f"sha256sum: {filename}: No such file\n")
                failed = True
                continue
            status = overrides.get(expected)
            if status is None:
                actual = hashlib.sha256(path.read_bytes()).hexdigest()
                status = "ok" if actual == expected else "failed"
            if status not in {"ok", "failed"}:
                sys.stderr.write(f"sha256sum: invalid fixture result for {expected}\n")
                failed = True
            elif status == "failed":
                sys.stdout.write(f"{filename}: FAILED\n")
                failed = True
            else:
                sys.stdout.write(f"{filename}: OK\n")
        if failed:
            sys.stderr.write("sha256sum: WARNING: one or more checksums failed\n")
            raise SystemExit(1)
    else:
        if not candidates:
            sys.stderr.write("sha256sum: no file operands\n")
            raise SystemExit(1)
        for path in candidates:
            if not path.is_file():
                sys.stderr.write(f"sha256sum: {path}: No such file\n")
                raise SystemExit(1)
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            sys.stdout.write(f"{digest}  {path}\n")
if name == "dpkg" and argv == ["--print-architecture"] and rule is state.get("default", {}):
    stdout = stdout or "amd64\n"
if name == "uname" and "-m" in argv and rule is state.get("default", {}):
    stdout = stdout or "amd64\n"
if name == "hostname" and rule is state.get("default", {}):
    stdout = stdout or "proxmox-fixture\n"
if name == "df" and not any(c["command"] == "df" for c in state.get("rules", [])):
    stdout = stdout or f"Filesystem 1K-blocks Used Available Use% Mounted on\nfixture 8388608000 0 8388608000 0% {sandbox / 'container'}\n"
if name == "systemctl" and "is-active" in argv and rule is state.get("default", {}):
    stdout = stdout or "active\n"
if name == "systemctl" and "start" in argv and os.environ.get("MOCK_ACTIVATION_FAIL") == "1" and "libosmos.service" in argv:
    stderr = stderr or "mock activation failure\n"
    exit_code = exit_code or 1
if name == "systemctl" and "restart" in argv and os.environ.get("MOCK_RESTART_FAIL") == "1" and "libosmos.service" in argv:
    stderr = stderr or "mock restart failure\n"
    exit_code = exit_code or 1

sys.stdout.write(stdout)
sys.stderr.write(stderr)
raise SystemExit(exit_code)
"""
