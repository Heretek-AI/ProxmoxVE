"""CodeRabbit remediation regressions for Shuffle (PR #1009).

Covers, against the live scripts:

* the ct core-loader guard (an empty/failed build.func download must
  stop the launcher instead of reporting success),
* the recorded pending Shuffle target (a version set at creation is
  persisted by the installer, read by update_script in a fresh guest
  shell instead of substituting "latest", and cleared by
  shuffle-update only after that version (or a newer one) succeeds),
* the fixed frontend publish port (no SHUFFLE_FRONTEND_PUBLISH
  override; Compose, probes and reported URL all mean host 5001),
* Compose-compatible pin parsing (export prefix, last assignment
  wins) and the single staged replacement of all six pins,
* a failed shuffle.service being recovered and probed instead of
  being reported as an intentional stop.

Stdlib only, like the rest of tests/heretek.
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "shuffle.sh"
INSTALL_SCRIPT = ROOT / "install" / "shuffle-install.sh"
CATALOG_JSON = ROOT / "frontend" / "public" / "json" / "shuffle.json"
WAIVER_REGISTRY = ROOT / "tests" / "heretek" / "e2e_waivers.json"


def updater_pin_snippet(install_text: str) -> str:
    """The env_get / clear-pending / env_set_pins definitions."""
    start = install_text.index("# env_get KEY:")
    end = install_text.index("# resolve_ghcr_digest")
    return install_text[start:end]


class ShuffleCrRemediationTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    # -- loader guard -----------------------------------------------------

    def _loader_snippet(self) -> str:
        start = self.ct.index("_cs_boot=")
        end = self.ct.index("# Author:")
        return self.ct[start:end]

    def test_loader_guard_rejects_empty_core_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            core_dir = Path(tmp) / "core"
            core_dir.mkdir()
            (core_dir / "build.func").write_text("", encoding="utf-8")
            env = {
                **os.environ,
                "COMMUNITY_SCRIPTS_CORE_DIR": tmp,
            }
            result = subprocess.run(
                ["bash", "-c", self._loader_snippet()],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
                check=False,
            )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Failed to load the community-scripts core", result.stderr)

    def test_loader_guard_accepts_loaded_core_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            core_dir = Path(tmp) / "core"
            core_dir.mkdir()
            (core_dir / "build.func").write_text(
                "catch_errors() { :; }\nbuild_container() { :; }\n",
                encoding="utf-8",
            )
            env = {**os.environ, "COMMUNITY_SCRIPTS_CORE_DIR": tmp}
            result = subprocess.run(
                ["bash", "-c", self._loader_snippet()],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
                check=False,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # -- pending target ---------------------------------------------------

    def test_pending_target_recorded_read_and_cleared(self):
        self.assertIn(
            'printf \'%s\\n\' "${SHUFFLE_REQUESTED}" >"${SHUFFLE_DIR}/pending-version"',
            self.install,
        )
        self.assertIn(
            "/usr/local/bin/shuffle-update ${SHUFFLE_REQUESTED}",
            self.install,
        )
        self.assertIn("pending-version", self.ct)
        self.assertIn(
            "shuffle_target=\"$(tr -d '[:space:]' </opt/shuffle/pending-version)\"",
            self.ct,
        )
        self.assertIn('"${shuffle_target:-latest}"', self.ct)
        # shuffle-update clears the recorded target only on a match.
        self.assertGreaterEqual(
            self.install.count("clear_pending_version_if_satisfied"), 3
        )
        self.assertIn('clear_pending_version_if_satisfied "${version}"', self.install)

    # -- fixed publish port -------------------------------------------------

    def test_frontend_port_is_fixed_5001(self):
        self.assertNotIn("SHUFFLE_FRONTEND_PUBLISH", self.install)
        self.assertNotIn("SHUFFLE_FRONTEND_PUBLISH", self.ct)
        self.assertIn("- '5001:80'", self.install)
        self.assertIn("http://127.0.0.1:5001/", self.install)

    # -- pin parsing and atomic rewrite (functional) -------------------------

    def _run_pin_harness(self, env_text: str, script: str, mode: int = 0o600):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        work = Path(tmp.name)
        env_file = work / ".env"
        env_file.write_text(env_text, encoding="utf-8")
        env_file.chmod(mode)
        funcs = work / "functions.sh"
        funcs.write_text(updater_pin_snippet(self.install), encoding="utf-8")
        env = {
            **os.environ,
            "ENV_FILE": str(env_file),
            "PENDING_VERSION_FILE": str(work / "pending-version"),
            "FUNCS": str(funcs),
        }
        result = subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )
        return work, env_file, result

    def test_env_get_uses_export_and_last_assignment_wins(self):
        env_text = (
            "SHUFFLE_VERSION=2.2.0\n"
            'export SHUFFLE_VERSION="2.3.0"\n'
            "FRONTEND_DIGEST=sha256:old\n"
            " export FRONTEND_DIGEST=sha256:new\n"
        )
        work, _env_file, result = self._run_pin_harness(
            env_text,
            'source "$FUNCS"\n'
            'printf "%s\\n%s\\n" "$(env_get SHUFFLE_VERSION)" '
            '"$(env_get FRONTEND_DIGEST)"\n',
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout, "2.3.0\nsha256:new\n")
        self.assertTrue(work.is_dir())

    def test_env_set_pins_rewrites_all_six_once_and_preserves_rest(self):
        env_text = (
            "# Shuffle runtime configuration\n"
            "SHUFFLE_VERSION=2.2.0\n"
            "export SHUFFLE_VERSION=2.2.0\n"
            "FRONTEND_DIGEST=sha256:oldold\n"
            "BACKEND_DIGEST=sha256:oldold\n"
            "ORBORUS_DIGEST=sha256:oldold\n"
            "WORKER_DIGEST=sha256:oldold\n"
            "SHUFFLE_ENCRYPTION_MODIFIER=keep-this-secret\n"
            "UNRELATED=value\n"
        )
        work, env_file, result = self._run_pin_harness(
            env_text,
            'source "$FUNCS"\n'
            "env_set_pins 2.3.0 sha256:aaaa sha256:bbbb sha256:cccc "
            "sha256:dddd sha256:eeee\n",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        final = env_file.read_text(encoding="utf-8")
        self.assertEqual(final.count("SHUFFLE_VERSION="), 1)
        self.assertIn("SHUFFLE_VERSION=2.3.0\n", final)
        for digest in ("aaaa", "bbbb", "cccc", "dddd", "eeee"):
            self.assertEqual(final.count("sha256:" + digest), 1)
        # The missing SECURITY_DIGEST was appended exactly once.
        self.assertEqual(final.count("SECURITY_DIGEST="), 1)
        self.assertIn("SECURITY_DIGEST=sha256:eeee", final)
        self.assertIn("SHUFFLE_ENCRYPTION_MODIFIER=keep-this-secret\n", final)
        self.assertIn("UNRELATED=value\n", final)
        self.assertIn("# Shuffle runtime configuration\n", final)
        self.assertNotIn("2.2.0", final)
        self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
        leftovers = [p.name for p in work.iterdir() if ".tmp." in p.name]
        self.assertEqual(leftovers, [])

    def test_clear_pending_only_when_satisfied_or_superseded(self):
        work, _env_file, result = self._run_pin_harness(
            "SHUFFLE_VERSION=2.3.0\n",
            'source "$FUNCS"\n'
            'printf "2.4.0\\n" >"$PENDING_VERSION_FILE"\n'
            "clear_pending_version_if_satisfied 2.3.0\n"
            'test -f "$PENDING_VERSION_FILE"\n'
            "clear_pending_version_if_satisfied 2.5.0\n"
            'test ! -f "$PENDING_VERSION_FILE"\n',
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(work.is_dir())

    def test_single_pin_writer_replaces_per_key_env_set(self):
        self.assertIsNone(re.search(r"\benv_set\b", self.install))
        # Definition plus rollback plus forward move.
        self.assertGreaterEqual(self.install.count("env_set_pins"), 3)
        self.assertIn('env_set_pins "${version}"', self.install)
        self.assertIn('env_set_pins "${previous_version}"', self.install)

    # -- failed service -----------------------------------------------------

    def test_failed_service_is_not_reported_as_intentional_stop(self):
        failed_at = self.install.index("systemctl is-failed --quiet shuffle")
        active_at = self.install.index("systemctl is-active --quiet shuffle", failed_at)
        same_version = self.install[failed_at:active_at]
        self.assertIn("systemctl restart shuffle", same_version)
        self.assertIn("wait_for_health", same_version)
        self.assertIn("service intentionally stopped; not started", self.install)

    # -- waiver registry ------------------------------------------------------

    def test_shuffle_waiver_registered_exactly_once(self):
        import json

        registry = json.loads(WAIVER_REGISTRY.read_text(encoding="utf-8"))
        apps = [w["app"] for w in registry["waivers"]]
        self.assertEqual(apps.count("shuffle"), 1)
        catalog = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
        waiver_notes = [
            note["text"]
            for note in catalog.get("notes") or []
            if "E2E waiver" in (note.get("text") or "")
        ]
        self.assertEqual(len(waiver_notes), 1)
        entry = next(w for w in registry["waivers"] if w["app"] == "shuffle")
        self.assertEqual(entry["waiver_note"], waiver_notes[0])
        self.assertIn("e2e_waivers.json", waiver_notes[0])


if __name__ == "__main__":
    unittest.main()
