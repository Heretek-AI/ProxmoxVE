#!/usr/bin/env python3
"""Static regression tests for CodeRabbit remediation on PR #1012.

Pins the six reviewed defects in install/gnu-health-install.sh and
the E2E waiver copies: the harness resource claim (it derives the
guest from this script's 4096 MB / 20 GB defaults within 8192 MB /
32 GB caps, so resources do not prevent E2E), a >64-char hostname in
the certificate CN (OpenSSL caps CN at 64 chars; the full name
belongs in subjectAltName), nginx inheriting the 1m default body
size, constraint files whose mode depends on root's umask, the
update lock taken after reading the installed version, and the
`latest` dry-run resolving without --upgrade and falling back to
the recorded pin (which can downgrade a newer install).
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "gnu-health-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "gnu-health.json"
WAIVERS = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"


class TestGNUHealthCrRemediation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text()
        cls.catalog = json.loads(CATALOG.read_text())
        cls.waivers = json.loads(WAIVERS.read_text())["waivers"]

    def test_waiver_does_not_claim_resources_prevent_e2e(self) -> None:
        catalog_notes = [
            n["text"] for n in self.catalog["notes"] if "E2E waiver" in n["text"]
        ]
        self.assertEqual(len(catalog_notes), 1)
        registry = [w for w in self.waivers if w["app"] == "gnu-health"]
        self.assertEqual(len(registry), 1)
        # Both copies stay verbatim-identical (test_e2e_waivers enforces
        # this too) and neither claims the harness caps at 1 GB / 8 GB.
        self.assertEqual(registry[0]["waiver_note"], catalog_notes[0])
        for text in (catalog_notes[0], registry[0]["waiver_note"]):
            self.assertNotIn("caps test containers at 1 GB RAM / 8 GB disk", text)
            self.assertNotIn("would fail on resources alone", text)
            self.assertIn("8192 MB / 32 GB", text)
        # The interactive-installer and client-split rationale remains.
        self.assertIn("curses gnuhealth-control", catalog_notes[0])
        self.assertIn("GTK gnuhealth-client", catalog_notes[0])

    def test_certificate_cn_is_short_and_san_keeps_fqdn(self) -> None:
        self.assertNotIn('-subj "/CN=${SERVER_NAME}"', self.installer)
        # A fixed short CN, with the full name only in subjectAltName.
        self.assertRegex(self.installer, r'-subj "/CN=[^"]{1,64}"')
        self.assertIn('-addext "subjectAltName=${CERT_SAN}"', self.installer)

    def test_nginx_sets_bounded_client_max_body_size(self) -> None:
        match = re.search(r"client_max_body_size\s+(\d+)([kmgKMG]);", self.installer)
        self.assertIsNotNone(match, "nginx site must set client_max_body_size")
        assert match is not None
        value, unit = int(match.group(1)), match.group(2).lower()
        size_mb = value * (1024 if unit == "g" else 1 if unit == "m" else 1 / 1024)
        # Above nginx's 1m default (attachment uploads via JSON-RPC)
        # and bounded (the directive must not be disabled with 0).
        self.assertGreater(size_mb, 1)
        self.assertNotEqual(match.group(0), "client_max_body_size 0;")

    def test_generated_constraint_files_are_readable(self) -> None:
        # Both write_*_constraints helpers must pin a readable mode;
        # WORK being 0755 does not fix root-umask file modes.
        for helper in ("write_constraints() {", "write_series_constraints() {"):
            start = self.installer.index(helper)
            body = self.installer[start : self.installer.index("\n}\n", start)]
            self.assertIn("chmod 0644", body, helper)

    def test_update_lock_acquired_before_reading_current(self) -> None:
        lock_at = self.installer.index("flock -n 9")
        current_at = self.installer.index('current="$(run_gnuhealth')
        self.assertLess(lock_at, current_at)

    def test_latest_resolution_uses_upgrade_and_never_falls_back(self) -> None:
        dry_run_at = self.installer.index("pip install --dry-run")
        dry_run = self.installer[dry_run_at : self.installer.index("\n", dry_run_at)]
        self.assertIn("--upgrade", dry_run)
        # A failed/empty resolution must stop, not select the old pin.
        self.assertNotIn('target="${PIN_VERSION}"', self.installer)
        self.assertNotIn("falling back to the recorded pin", self.installer)
        self.assertIn("refusing to continue", self.installer)
        # Up-to-date (dry-run exits 0 with no Would-install line) maps
        # to the installed version so the refresh-only path runs.
        self.assertIn('target="${current}"', self.installer)


if __name__ == "__main__":
    unittest.main()
