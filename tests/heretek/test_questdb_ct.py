"""Regression tests for the QuestDB ct/install scripts (CodeRabbit #709).

Covers: the published ``x86-64`` asset spelling, restarting the service
when an update fails after it was stopped, and the PostgreSQL wire
credentials: the installer must generate a unique per-install password
(never the published upstream ``admin``/``quest`` default) in a mode-600
``server.conf`` before the first start, and the catalog JSON must not
advertise a known password.
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "questdb.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "questdb-install.sh"
CATALOG_JSON = REPO_ROOT / "frontend" / "public" / "json" / "questdb.json"


def _extract_update_script(text: str) -> str:
    lines = text.splitlines()
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
    return "\n".join(lines[start : end + 1]) + "\n"


class QuestDBContractTests(unittest.TestCase):
    def test_asset_pattern_uses_published_x86_64_spelling(self):
        # Upstream publishes questdb-<ver>-rt-linux-x86-64.tar.gz (hyphen);
        # $(uname -m) yields x86_64 and never matches.
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            text = path.read_text(encoding="utf-8")
            self.assertIn("questdb-*-rt-linux-x86-64.tar.gz", text, path.name)
            self.assertNotIn("questdb-*-rt-linux-$(uname -m).tar.gz", text, path.name)

    def test_catalog_documents_generated_postgres_password(self):
        data = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
        # The PG wire user is fixed (admin) but the password is generated
        # per install, so no known password may be published.
        self.assertEqual(data["default_credentials"]["username"], "admin")
        self.assertIsNone(data["default_credentials"]["password"])
        notes = " ".join(note.get("text", "") for note in data.get("notes", []))
        self.assertIn("PostgreSQL", notes)
        self.assertIn("8812", notes)
        self.assertIn("generated", notes)
        self.assertIn("pg.password", notes)
        self.assertIn("server.conf", notes)
        self.assertNotIn("password quest", notes)

    def test_scripts_parse(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


class QuestDBUpdateFailureTests(unittest.TestCase):
    """Drive the real update_script() with stubbed core helpers."""

    def _run_update(self, *, fetch_rc: int) -> tuple[int, list[str]]:
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        function_src = _extract_update_script(ct_text)
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp)
            bindir = sandbox / "opt" / "questdb" / "bin"
            bindir.mkdir(parents=True)
            for name in ("questdb.sh", "java", "keytool", "print-hello.sh"):
                exe = bindir / name
                exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                exe.chmod(0o755)
            function_src = function_src.replace(
                "/opt/questdb", str(sandbox / "opt" / "questdb")
            )
            log = sandbox / "systemctl.log"
            harness = sandbox / "harness.sh"
            harness.write_text(
                "#!/usr/bin/env bash\n"
                "set -Ee\n"
                "trap 'exit 1' ERR\n"
                f'SYSTEMCTL_LOG="{log}"\n'
                "APP=QuestDB\n"
                "header_info() { :; }\n"
                "check_container_storage() { :; }\n"
                "check_container_resources() { :; }\n"
                'msg_info() { printf "INFO %s\\n" "$*"; }\n'
                'msg_ok() { printf "OK %s\\n" "$*"; }\n'
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                'systemctl() { printf "%s\\n" "$*" >> "$SYSTEMCTL_LOG"; return 0; }\n'
                'check_for_gh_release() { CHECK_UPDATE_RELEASE="v9.9.9"; return 0; }\n'
                'fetch_and_deploy_gh_release() { printf "FETCH %s\\n" "$*" >> "$SYSTEMCTL_LOG";'
                ' return "${FAKE_FETCH_RC:-0}"; }\n' + function_src + "update_script\n",
                encoding="utf-8",
            )
            env = dict(os.environ)
            env["FAKE_FETCH_RC"] = str(fetch_rc)
            result = subprocess.run(
                ["bash", str(harness)],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
                check=False,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return result.returncode, calls

    def test_failed_download_restarts_service_and_fails(self):
        rc, calls = self._run_update(fetch_rc=250)
        self.assertIn("stop questdb", calls)
        self.assertTrue(any(c.startswith("FETCH ") for c in calls), calls)
        # The service must be started again on the failure path...
        self.assertIn("start questdb", calls)
        self.assertGreater(calls.index("start questdb"), calls.index("stop questdb"))
        # ...and the failure must propagate as a non-zero exit.
        self.assertNotEqual(rc, 0)

    def test_successful_update_restarts_service(self):
        rc, calls = self._run_update(fetch_rc=0)
        self.assertEqual(rc, 0)
        self.assertIn("stop questdb", calls)
        self.assertIn("start questdb", calls)


class QuestDBInstallPasswordTests(unittest.TestCase):
    """Run the installer's PG-password block in a sandbox.

    Extracts the block between the data-directory step and the service
    unit creation, redirects /var/lib/questdb into a temp tree, and stubs
    the core helpers. Proves the block pins a generated (non-default,
    unique-per-run, 48-hex-char) password before the service starts and
    locks server.conf down to mode 600.
    """

    def _extract_block(self) -> str:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        start = text.index('msg_info "Creating Data Directory"')
        end = text.index('msg_info "Creating Service"', start)
        return text[start:end]

    def _run_block(self, sandbox: Path) -> subprocess.CompletedProcess:
        block = self._extract_block().replace(
            "/var/lib/questdb", str(sandbox / "var" / "lib" / "questdb")
        )
        harness = sandbox / "harness.sh"
        harness.write_text(
            "#!/usr/bin/env bash\n"
            "set -Ee\n"
            'msg_info() { printf "INFO %s\\n" "$*"; }\n'
            'msg_ok() { printf "OK %s\\n" "$*"; }\n'
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n' + block,
            encoding="utf-8",
        )
        return subprocess.run(
            ["bash", str(harness)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    def _pg_password(self, sandbox: Path) -> str:
        conf = sandbox / "var" / "lib" / "questdb" / "conf" / "server.conf"
        self.assertTrue(conf.is_file(), "server.conf was not written")
        text = conf.read_text(encoding="utf-8")
        match = re.search(r"(?m)^pg\.password=(\S+)$", text)
        self.assertIsNotNone(match, f"pg.password missing in:\n{text}")
        self.assertIn("pg.user=admin\n", text + "\n")
        return match.group(1)

    def test_installer_pins_generated_unique_password_mode_600(self):
        with (
            tempfile.TemporaryDirectory() as tmp1,
            tempfile.TemporaryDirectory() as tmp2,
        ):
            one, two = Path(tmp1), Path(tmp2)
            for sandbox in (one, two):
                result = self._run_block(sandbox)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            password_one = self._pg_password(one)
            password_two = self._pg_password(two)
            # openssl rand -hex 24 -> 48 hex chars; never the upstream default.
            self.assertRegex(password_one, r"^[0-9a-f]{48}$")
            self.assertNotEqual(password_one, "quest")
            self.assertNotEqual(password_one, password_two)
            conf = one / "var" / "lib" / "questdb" / "conf" / "server.conf"
            self.assertEqual(stat.S_IMODE(conf.stat().st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()
