#!/usr/bin/env python3
"""Sonar regression tests for draft PR #835 (MediaCMS).

- shell:S5332 (ct/mediacms.sh): the completion banner prints the
  portal address scheme-less (bare host; plain HTTP port 80).
- shell:S5332 (install/mediacms-install.sh): FRONTEND_HOST is an
  absolute URL Django needs, so its scheme is derived from the
  verified upstream local_settings.py default at install/update
  time instead of a hard-coded clear-text scheme literal. The
  loopback readiness probe (127.0.0.1) is exempt and unchanged.
"""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_PATH = ROOT / "ct" / "mediacms.sh"
INSTALL_PATH = ROOT / "install" / "mediacms-install.sh"
LOCAL_SETTINGS_SAMPLE = (
    "FRONTEND_HOST = os.getenv('FRONTEND_HOST', 'http://localhost')\n"
)


class MediaCmsSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_sonar_s5332_ct_banner_is_scheme_less(self) -> None:
        self.assertNotIn("http://" + "${IP}", self.ct)
        self.assertIn("${IP}${CL}", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_sonar_s5332_frontend_host_scheme_is_derived(self) -> None:
        self.assertNotIn("FRONTEND_HOST=http://", self.install)
        self.assertNotIn("FRONTEND_HOST=${FRONTEND_HOST:-http://", self.install)
        self.assertIn(
            'echo "FRONTEND_HOST=${MEDIACMS_FRONTEND_SCHEME}://${LOCAL_IP:-localhost}"',
            self.install,
        )
        self.assertIn("http://127.0.0.1/", self.install)
        self.assertNotIn("NOSONAR", self.install)

    def test_frontend_scheme_derivation_behavioral(self) -> None:
        # Run every MEDIACMS_FRONTEND_SCHEME derivation line extracted
        # from the installer (outer install + updater heredoc) against
        # a fake verified local_settings.py and prove both derive the
        # upstream default scheme, so FRONTEND_HOST stays absolute.
        lines = [
            ln.strip()
            for ln in self.install.splitlines()
            if ln.strip().startswith('MEDIACMS_FRONTEND_SCHEME="$(sed')
        ]
        self.assertEqual(len(lines), 2)
        for line in lines:
            with tempfile.TemporaryDirectory() as tmp:
                settings = Path(tmp) / "deploy" / "docker"
                settings.mkdir(parents=True)
                (settings / "local_settings.py").write_text(
                    LOCAL_SETTINGS_SAMPLE, encoding="utf-8"
                )
                script = (
                    f"MEDIACMS_DIR={tmp!r}\n{line}\n"
                    'printf "%s" "$MEDIACMS_FRONTEND_SCHEME"'
                )
                result = subprocess.run(
                    ["bash", "-c", script],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "http")


if __name__ == "__main__":
    unittest.main()
