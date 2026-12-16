#!/usr/bin/env python3
"""Regression tests for the apt-cache-update Proxmox VE host utility (issue #565).

Covers the contract the utility must keep:
  * URL normalization accepts http://HOST[:PORT], HOST:PORT and HOST (default
    port 3142), strips one trailing slash, and rejects other schemes,
    credentials, paths, whitespace, shell metacharacters and invalid
    hosts/ports,
  * the managed config is /etc/apt/apt.conf.d/00aptproxy.conf with the
    Acquire::http::Proxy line the apt-cacher-ng installer writes,
  * non-interactive --set/--status/--remove operate through pct push/exec,
    edit overwrites the prior URL, remove is idempotent and status reports
    absence,
  * stopped containers are skipped with a warning (never started) and the
    run exits non-zero when the selection was incomplete,
  * invalid URLs and container IDs fail before any container is touched, and
    conflicting actions / unknown options exit 2,
  * the interactive whiptail flow selects containers, action and URL and
    applies the same validated write,
  * the script never creates or starts a container.

Behavioral tests run the real script (and sourced helpers) against a fake
``pct``/``whiptail`` on PATH backed by a temporary directory; the rest are
structural assertions. Requires: bash, python3, awk, mktemp.
"""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
TOOL = REPO_ROOT / "tools" / "pve" / "apt-cache-update.sh"
CONFIG_PATH = "/etc/apt/apt.conf.d/00aptproxy.conf"

FAKE_PCT = """#!/usr/bin/env python3
import os
import shutil
import sys
from pathlib import Path

root = Path(os.environ["FAKE_PCT_ROOT"])
fs = root / "fs"


def list_rows():
    raw = (root / "list").read_text(encoding="utf-8").splitlines()
    rows = {}
    for line in raw[1:]:
        parts = line.split()
        if len(parts) >= 3 and parts[0].isdigit():
            rows[parts[0]] = (parts[1], parts[-1])
    return rows


def container_file(vmid, path):
    return fs / vmid / path.lstrip("/")


def require_running(vmid):
    rows = list_rows()
    if vmid not in rows or rows[vmid][0] != "running":
        raise RuntimeError("container not running")


def main():
    args = sys.argv[1:]
    if not args:
        raise RuntimeError("missing command")
    cmd = args[0]

    if cmd == "list":
        sys.stdout.write((root / "list").read_text(encoding="utf-8"))
        return
    if cmd == "status":
        vmid = args[1]
        rows = list_rows()
        if vmid not in rows:
            raise RuntimeError("unknown container")
        print("status: " + rows[vmid][0])
        return
    if cmd == "push":
        vmid, local, dest = args[1], Path(args[2]), args[3]
        require_running(vmid)
        target = container_file(vmid, dest)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(local, target)
        return
    if cmd == "exec":
        vmid = args[1]
        rest = args[2:]
        if rest and rest[0] == "--":
            rest = rest[1:]
        require_running(vmid)
        if not rest:
            raise RuntimeError("missing exec command")
        if rest[0] == "cat" and len(rest) == 2:
            target = container_file(vmid, rest[1])
            if not target.is_file():
                raise RuntimeError("file missing")
            sys.stdout.write(target.read_text(encoding="utf-8"))
            return
        if rest[0] == "rm" and len(rest) == 3 and rest[1] == "-f":
            target = container_file(vmid, rest[2])
            if target.exists():
                target.unlink()
            return
        if rest[0] == "mv" and len(rest) == 4 and rest[1] == "-f":
            src = container_file(vmid, rest[2])
            dest = container_file(vmid, rest[3])
            if not src.exists():
                raise RuntimeError("source missing")
            dest.parent.mkdir(parents=True, exist_ok=True)
            os.replace(src, dest)
            return
        raise RuntimeError("unsupported exec command")
    raise RuntimeError("unsupported pct command")


main()
"""

FAKE_WHIPTAIL = """#!/usr/bin/env bash
# Answers our three dialog shapes on stderr, which the script routes into the
# command-substitution pipe (same channel real whiptail answers on).
for arg in "$@"; do
  case "$arg" in
    --checklist)
      printf '"100"\\n' >&2
      exit 0
      ;;
    --menu)
      printf 'set\\n' >&2
      exit 0
      ;;
    --inputbox)
      printf 'apt-cache.local\\n' >&2
      exit 0
      ;;
  esac
done
exit 1
"""


class AptCacheUpdateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.tool = TOOL.read_text(encoding="utf-8")

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="apt-cache-update-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.pct = self.bin / "pct"
        self.pct.write_text(FAKE_PCT, encoding="utf-8")
        self.pct.chmod(0o755)
        self.pve_root = self.tmp / "pve"
        (self.pve_root / "fs").mkdir(parents=True)
        (self.pve_root / "list").write_text(
            "VMID       Status     Lock         Name\n"
            "100        running                 web\n"
            "101        stopped                 db\n",
            encoding="utf-8",
        )
        self.env = os.environ.copy()
        self.env["PATH"] = f"{self.bin}:{self.env.get('PATH', '')}"
        self.env["FAKE_PCT_ROOT"] = str(self.pve_root)

    # --- helpers -----------------------------------------------------

    def run_tool(
        self, *args: str, env: dict | None = None, input_text: str | None = None
    ):
        return subprocess.run(
            ["bash", str(TOOL), *args],
            capture_output=True,
            text=True,
            timeout=60,
            env=env or self.env,
            input=input_text,
            check=False,
        )

    def run_bash(self, script: str):
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env,
            check=False,
        )

    def sourced(self, body: str):
        return self.run_bash(
            f'source "{TOOL}"\n' + body,
        )

    def container_config(self, vmid: str) -> Path:
        return self.pve_root / "fs" / vmid / CONFIG_PATH.lstrip("/")

    # --- behavioral: URL normalization --------------------------------

    def test_normalize_url_accepts_host_port_forms(self) -> None:
        cases = {
            "http://192.168.1.10:3142": "http://192.168.1.10:3142",
            "http://192.168.1.10:3142/": "http://192.168.1.10:3142",
            "HTTP://192.168.1.10:3142": "http://192.168.1.10:3142",
            "http://apt-cache.local": "http://apt-cache.local:3142",
            "apt-cache.local:3142": "http://apt-cache.local:3142",
            "apt-cache.local": "http://apt-cache.local:3142",
            "192.168.1.10": "http://192.168.1.10:3142",
            "localhost:3142": "http://localhost:3142",
            "  http://cache:8080  ": "http://cache:8080",
            "http://[::1]:3142": "http://[::1]:3142",
            "[2001:db8::1]": "http://[2001:db8::1]:3142",
        }
        script = (
            f'source "{TOOL}"\n'
            "while IFS= read -r line; do\n"
            '  if out=$(apt_proxy_normalize_url "$line"); then\n'
            '    printf "OK %s\\n" "$out"\n'
            "  else\n"
            '    printf "BAD\\n"\n'
            "  fi\n"
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env,
            input="\n".join(cases) + "\n",
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for raw, expected in cases.items():
            self.assertEqual(
                lines.pop(0),
                f"OK {expected}",
                f"unexpected normalization for {raw!r}",
            )

    def test_normalize_url_rejects_invalid_values(self) -> None:
        invalid = [
            "https://apt-cache.local:3142",
            "ftp://apt-cache.local:3142",
            "http://apt-cache.local:3142/path",
            "http://apt-cache.local:3142?query=1",
            "http://user:pass@apt-cache.local:3142",
            "http://apt-cache.local:0",
            "http://apt-cache.local:65536",
            "http://apt-cache.local:00080",
            "http://apt-cache.local:abc",
            "http://bad host:3142",
            "http://apt-cache.local:3142;rm",
            "http://-bad.local:3142",
            "http://bad-.local:3142",
            "http://bad..local:3142",
            "http://999.999.999.999:3142",
            "http://1.2.3:3142",
            "http://[:::1]:3142",
            "http://",
            "random!",
        ]
        script = (
            f'source "{TOOL}"\n'
            "while IFS= read -r line; do\n"
            '  if apt_proxy_normalize_url "$line" >/dev/null; then\n'
            '    printf "BAD %s\\n" "$line"\n'
            "  else\n"
            '    printf "OK\\n"\n'
            "  fi\n"
            "done\n"
            'if apt_proxy_normalize_url "" >/dev/null; then echo BAD-EMPTY; else echo OK-EMPTY; fi\n'
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env,
            input="\n".join(invalid) + "\n",
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for line in proc.stdout.splitlines():
            self.assertTrue(line.startswith("OK"), proc.stdout)
        self.assertIn("OK-EMPTY", proc.stdout.splitlines())

    # --- behavioral: config content + list parsing --------------------

    def test_config_content_matches_apt_cacher_ng_line(self) -> None:
        proc = self.sourced('apt_proxy_config_content "http://192.168.1.10:3142"\n')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        self.assertEqual(len(lines), 2, proc.stdout)
        self.assertIn("Managed by apt-cache-update", lines[0])
        self.assertEqual(lines[1], 'Acquire::http::Proxy "http://192.168.1.10:3142";')

    def test_list_containers_parses_pct_list(self) -> None:
        proc = self.sourced("apt_proxy_list_containers\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(
            proc.stdout.splitlines(),
            ["100\trunning\tweb", "101\tstopped\tdb"],
        )

    # --- behavioral: non-interactive CLI ------------------------------

    def test_cli_set_status_edit_remove(self) -> None:
        set_proc = self.run_tool("--set", "apt-cache.local", "--containers", "100")
        self.assertEqual(set_proc.returncode, 0, set_proc.stderr)
        self.assertIn(
            "Container 100: configured APT proxy http://apt-cache.local:3142",
            set_proc.stdout,
        )
        config = self.container_config("100")
        self.assertTrue(config.is_file())
        text = config.read_text(encoding="utf-8")
        self.assertIn('Acquire::http::Proxy "http://apt-cache.local:3142";', text)

        status_proc = self.run_tool("--status", "--containers", "100")
        self.assertEqual(status_proc.returncode, 0, status_proc.stderr)
        self.assertIn("APT proxy configured", status_proc.stdout)
        self.assertIn(
            'Acquire::http::Proxy "http://apt-cache.local:3142";', status_proc.stdout
        )

        edit_proc = self.run_tool(
            "--set", "http://192.168.1.10:3142", "--containers", "100"
        )
        self.assertEqual(edit_proc.returncode, 0, edit_proc.stderr)
        edited = config.read_text(encoding="utf-8")
        self.assertIn('Acquire::http::Proxy "http://192.168.1.10:3142";', edited)
        self.assertNotIn("apt-cache.local", edited)
        # The staged container /tmp file was moved into place, not left behind.
        leftovers = list(
            (self.pve_root / "fs" / "100" / "tmp").glob(".apt-cache-update*")
        )
        self.assertEqual(leftovers, [])

        remove_proc = self.run_tool("--remove", "--containers", "100")
        self.assertEqual(remove_proc.returncode, 0, remove_proc.stderr)
        self.assertFalse(config.exists())
        again = self.run_tool("--remove", "--containers", "100")
        self.assertEqual(again.returncode, 0, again.stderr)

        clear_status = self.run_tool("--status", "--containers", "100")
        self.assertEqual(clear_status.returncode, 0, clear_status.stderr)
        self.assertIn("no APT proxy configured", clear_status.stdout)

    def test_cli_all_and_stopped_container_skipped(self) -> None:
        proc = self.run_tool("--set", "http://cache:3142", "--containers", "100,101")
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("Container 100: configured APT proxy", proc.stdout)
        self.assertIn("Container 101: skipped (not running", proc.stderr)
        self.assertTrue(self.container_config("100").is_file())
        self.assertFalse(self.container_config("101").exists())

        fs_proc = self.run_tool("--set", "http://cache:3142", "--containers", "all")
        self.assertEqual(fs_proc.returncode, 1, fs_proc.stdout + fs_proc.stderr)
        self.assertTrue(self.container_config("100").is_file())

    def test_cli_invalid_url_and_ids_fail_before_writing(self) -> None:
        bad_url = self.run_tool("--set", "https://cache:3142", "--containers", "100")
        self.assertEqual(bad_url.returncode, 2, bad_url.stdout + bad_url.stderr)
        self.assertIn("Invalid APT proxy URL", bad_url.stderr)
        self.assertFalse(self.container_config("100").exists())

        path_url = self.run_tool(
            "--set", "http://cache:3142/path", "--containers", "100"
        )
        self.assertEqual(path_url.returncode, 2, path_url.stdout + path_url.stderr)
        self.assertFalse(self.container_config("100").exists())

        bad_id = self.run_tool("--set", "cache", "--containers", "100,bad")
        self.assertEqual(bad_id.returncode, 1, bad_id.stdout + bad_id.stderr)
        self.assertIn("Invalid container ID: bad", bad_id.stderr)
        self.assertFalse(self.container_config("100").exists())

        missing = self.run_tool("--set", "cache", "--containers", "999")
        self.assertEqual(missing.returncode, 1, missing.stdout + missing.stderr)
        self.assertIn("Container 999 not found", missing.stderr)

    def test_cli_argument_errors(self) -> None:
        conflict = self.run_tool("--set", "cache", "--remove", "--containers", "100")
        self.assertEqual(conflict.returncode, 2)
        self.assertIn("Specify only one of", conflict.stderr)

        missing_containers = self.run_tool("--status")
        self.assertEqual(missing_containers.returncode, 2)
        self.assertIn("--containers is required", missing_containers.stderr)

        unknown = self.run_tool("--bogus")
        self.assertEqual(unknown.returncode, 2)
        self.assertIn("Unknown option: --bogus", unknown.stderr)

        no_action = self.run_tool("--containers", "100")
        self.assertEqual(no_action.returncode, 2)
        self.assertIn("Specify one of --set, --remove or --status", no_action.stderr)

    def test_missing_pct_is_reported(self) -> None:
        env = self.env.copy()
        env["PATH"] = "/usr/bin:/bin"
        # Ensure pct really is absent from the fallback PATH used for this case.
        if shutil.which("pct", path=env["PATH"]):
            self.skipTest("host has a real pct in /usr/bin:/bin")
        proc = self.run_tool("--status", "--containers", "100", env=env)
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("pct not found", proc.stderr)

    # --- behavioral: interactive whiptail flow ------------------------

    def test_interactive_whiptail_flow_writes_config(self) -> None:
        whiptail = self.bin / "whiptail"
        whiptail.write_text(FAKE_WHIPTAIL, encoding="utf-8")
        whiptail.chmod(0o755)
        proc = self.run_tool()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn(
            "Container 100: configured APT proxy http://apt-cache.local:3142",
            proc.stdout,
        )
        self.assertTrue(self.container_config("100").is_file())
        self.assertFalse(self.container_config("101").exists())

    # --- behavioral: help + structural assertions ---------------------

    def test_help_documents_contract(self) -> None:
        proc = self.run_tool("--help")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        help_text = " ".join(proc.stdout.split())
        for token in (
            "--set URL",
            "--remove",
            "--status",
            "--containers LIST",
            "apt-cacher-ng",
            "never creates or starts a container",
            CONFIG_PATH,
        ):
            self.assertIn(token, help_text)

    def test_script_contract_and_no_container_mutation_commands(self) -> None:
        self.assertTrue(self.tool.startswith("#!/usr/bin/env bash\n"))
        self.assertIn("License: MIT", self.tool)
        self.assertIn("set -euo pipefail", self.tool)
        self.assertIn(f'APT_PROXY_CONFIG_FILE="{CONFIG_PATH}"', self.tool)
        self.assertIn('Acquire::http::Proxy "%s";', self.tool)
        for forbidden in ("pct create", "pct start", "pct stop", "pct shutdown"):
            self.assertNotIn(forbidden, self.tool)
        self.assertEqual(
            stat.S_IMODE(TOOL.stat().st_mode) & 0o111,
            0o111,
            "apt-cache-update.sh must be executable",
        )


if __name__ == "__main__":
    unittest.main()
