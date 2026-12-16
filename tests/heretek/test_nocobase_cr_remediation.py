#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #1013 (NocoBase).

Covered threads (verified against upstream NocoBase v2.2.53):
* readiness probes used the static nginx root `/`, which the image
  entrypoint serves before `yarn start --quickstart` runs - both the
  installer and embedded updater probes now use the public,
  database-backed `/api/app:getInfo` endpoint (nginx proxies `/api/`
  to Node; the gateway answers 503 until the app is running).
* the same-version updater branch treated a *failed* unit like a
  deliberately stopped one (`is-active` is false for both) and
  reported success over a dead stack.
* the E2E waiver claimed the harness caps guests at 1 GB / 8 GB; the
  harness actually extracts the script's declared defaults and
  accepts them within its 8192 MB / 32 GB caps.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "nocobase-install.sh"
CT_PATH = REPO_ROOT / "ct" / "nocobase.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "nocobase.json"
REGISTRY_PATH = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"

PROBE_URL = "http://127.0.0.1:13000/api/app:getInfo"

FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-active) [ "$FAKE_STATE" = "active" ] ;;
  is-failed) [ "$FAKE_STATE" = "failed" ] ;;
  *) exit 0 ;;
esac
"""

FAKE_CURL = """#!/bin/sh
echo "curl $*" >> "$FAKE_LOG"
printf '200'
"""


def extract_embedded_updater(text: str) -> str:
    start_marker = "cat <<'NUPDATE' >/usr/local/bin/nocobase-update\n"
    end_marker = "\nNUPDATE\n"
    start = text.index(start_marker) + len(start_marker)
    end = text.index(end_marker, start)
    return text[start:end]


class NocobaseProbeStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.installer = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_both_probes_use_getinfo_not_static_root(self):
        self.assertEqual(self.installer.count(PROBE_URL), 2)
        self.assertNotIn("http://127.0.0.1:13000/ 2>/dev/null", self.installer)
        self.assertNotIn('http://127.0.0.1:13000/"', self.installer)

    def test_probes_accept_2xx_only_and_keep_loopback_proto_pin(self):
        self.assertEqual(self.installer.count("--proto '=http'"), 2)
        self.assertNotIn("2* | 3*) return 0", self.installer)
        for func in ("nocobase_wait_for_health", "wait_for_health"):
            start = self.installer.index(f"{func}() {{")
            segment = self.installer[start : start + 1200]
            self.assertIn("2*) return 0", segment, func)

    def test_failed_unit_distinguished_from_intentionally_stopped(self):
        self.assertIn("elif systemctl is-failed --quiet nocobase", self.installer)
        failed_at = self.installer.index("service is in a failed state")
        segment = self.installer[failed_at - 200 : failed_at + 900]
        self.assertIn("systemctl restart nocobase", segment)
        self.assertIn("wait_for_health", segment)
        self.assertIn("service intentionally stopped; not started", self.installer)

    def test_preserved_pins_and_contracts(self):
        self.assertIn('NOCOBASE_VERSION="2.2.53"', self.installer)
        self.assertIn("postgres:17@sha256:", self.installer)
        self.assertIn("VAR_NOCOBASE_VERSION", self.ct)
        self.assertIn("export VAR_NOCOBASE_VERSION=", self.ct)
        self.assertIn("NOCOBASE_APP_PUBLISH", self.installer)
        self.assertIn("chmod 0600", self.installer)

    def test_scripts_parse(self):
        for path in (INSTALL_PATH, CT_PATH):
            subprocess.run(
                ["bash", "-n", str(path)], check=True, capture_output=True, text=True
            )
        updater = extract_embedded_updater(self.installer)
        with tempfile.NamedTemporaryFile(
            "w", suffix=".sh", delete=False, encoding="utf-8"
        ) as fh:
            fh.write("#!/usr/bin/env bash\n" + updater)
            updater_path = fh.name
        self.addCleanup(os.unlink, updater_path)
        subprocess.run(
            ["bash", "-n", updater_path], check=True, capture_output=True, text=True
        )


class NocobaseWaiverTextTests(unittest.TestCase):
    def test_waiver_note_matches_catalog_and_drops_false_cap_claim(self):
        registry = json.loads(REGISTRY_PATH.read_text(encoding="utf-8"))
        entry = next(w for w in registry["waivers"] if w["app"] == "nocobase")
        catalog = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        catalog_note = next(
            n["text"] for n in catalog["notes"] if "E2E waiver" in n["text"]
        )
        self.assertEqual(entry["waiver_note"], catalog_note)
        for text in (entry["waiver_note"], catalog_note):
            self.assertNotIn("caps test containers at 1 GB", text)
            self.assertNotIn("resources alone", text)
            self.assertIn("8192 MB RAM / 32 GB disk caps", text)
            self.assertIn("4096 MB RAM, 15 GB disk", text)
            self.assertIn("triple-nested", text)
        self.assertTrue(entry["reason"].endswith("..."))
        self.assertTrue(entry["waiver_note"].startswith(entry["reason"][:-3]))


class NocobaseSameVersionBehaviorTests(unittest.TestCase):
    def run_same_version_updater(self, fake_state: str):
        installer = INSTALL_PATH.read_text(encoding="utf-8")
        updater = extract_embedded_updater(installer)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        nocobase_dir = root / "nocobase"
        nocobase_dir.mkdir()
        (nocobase_dir / "docker-compose.yml").write_text("# compose\n")
        (nocobase_dir / ".env").write_text(
            "NOCOBASE_VERSION=2.2.53\nNOCOBASE_DIGEST=sha256:" + "a" * 64 + "\n"
        )
        lock_path = root / "nocobase-update.lock"
        updater = updater.replace(
            'NOCOBASE_DIR="/opt/nocobase"', f'NOCOBASE_DIR="{nocobase_dir}"'
        )
        updater = updater.replace(
            'exec 9>"/var/lock/nocobase-update.lock"', f'exec 9>"{lock_path}"'
        )
        updater_path = root / "nocobase-update"
        updater_path.write_text(updater)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        for name, body in (("systemctl", FAKE_SYSTEMCTL), ("curl", FAKE_CURL)):
            stub = bin_dir / name
            stub.write_text(body)
            stub.chmod(0o755)
        log_file = root / "calls.log"
        log_file.write_text("")
        env = dict(os.environ)
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["FAKE_LOG"] = str(log_file)
        env["FAKE_STATE"] = fake_state
        result = subprocess.run(
            ["bash", str(updater_path), "2.2.53"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        return result, log_file.read_text(encoding="utf-8")

    def test_failed_unit_is_restarted_and_verified(self):
        result, log = self.run_same_version_updater("failed")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("failed state", result.stdout)
        self.assertIn("already installed and ready", result.stdout)
        self.assertNotIn("intentionally stopped", result.stdout)
        self.assertIn("systemctl restart nocobase", log)
        self.assertIn(PROBE_URL, log)

    def test_intentionally_stopped_unit_is_not_started(self):
        result, log = self.run_same_version_updater("inactive")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("intentionally stopped", result.stdout)
        self.assertNotIn("systemctl restart", log)
        self.assertNotIn("curl", log)


if __name__ == "__main__":
    unittest.main()
