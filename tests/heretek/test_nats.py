#!/usr/bin/env python3
"""Regression tests for the NATS LXC installer (issue #93).

Pins the CodeRabbit-class concerns learned from the etcd PR (#698):
the update must download and checksum-verify the pinned .deb before
touching the running service (a failed transfer must not leave the
service stopped), the same pinned sums must be used in both scripts,
the installer must not clobber an existing operator config, the
health check must be time-bounded, and the catalog must document the
unauthenticated defaults (no auth/TLS, monitor port 8222, trusted
network only) with ``interface_port: null`` (NATS has no web UI).
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "nats.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "nats-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "nats.json"

EXPECTED_SHA256 = {
    "NATS_SHA256_AMD64": "c22081911d759d886655491c30a9ce676813dd3f4c4e9d64c7ed91239069d9fe",
    "NATS_SHA256_ARM64": "603e102b4d06b7ca1cf82316c66646510578f413f215c18fc0ea5fd3ba0e4758",
}


def _update_function(text: str) -> str:
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start:end]


def _pinned_sums(text: str) -> dict[str, str]:
    return {
        name: value
        for name, value in re.findall(
            r'(NATS_SHA256_(?:AMD64|ARM64))="([0-9a-f]{64})"', text
        )
    }


class NatsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = _update_function(cls.ct)

    def test_ct_first_lines_are_fixed_heretek_pattern(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn(
            "/refs/heads/main}",
            lines[1],
        )
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("community-scripts/core/main", lines[3])

    def test_update_downloads_and_verifies_before_restarting(self) -> None:
        download = self.update.index("curl -fsSL")
        checksum = self.update.index("sha256sum -c")
        dpkg = self.update.index("dpkg -i")
        restart = self.update.index("systemctl restart nats-server")
        self.assertLess(download, checksum)
        self.assertLess(checksum, dpkg)
        self.assertLess(dpkg, restart)

    def test_update_never_stops_service_before_install(self) -> None:
        # dpkg replaces the binary while the old process keeps running;
        # a stop before dpkg would leave the service down on failure.
        self.assertNotIn("systemctl stop", self.update)

    def test_install_verifies_before_dpkg(self) -> None:
        checksum = self.install.index("sha256sum -c")
        dpkg = self.install.index("dpkg -i")
        self.assertLess(checksum, dpkg)

    def test_pinned_sums_match_upstream_and_both_scripts(self) -> None:
        self.assertEqual(_pinned_sums(self.ct), EXPECTED_SHA256)
        self.assertEqual(_pinned_sums(self.install), EXPECTED_SHA256)
        self.assertIn('NATS_VERSION="2.15.3"', self.ct)
        self.assertIn('NATS_VERSION="2.15.3"', self.install)
        self.assertIn("nats-server-v${NATS_VERSION}-${NATS_ARCH}.deb", self.install)

    def test_install_preserves_existing_config(self) -> None:
        self.assertIn("if [[ ! -f /etc/nats/nats.conf ]]; then", self.install)
        config_write = self.install.index(">/etc/nats/nats.conf")
        guard = self.install.index("if [[ ! -f /etc/nats/nats.conf ]]; then")
        self.assertLess(guard, config_write)

    def test_install_validates_config_and_bounds_health_check(self) -> None:
        self.assertIn("nats-server -t -c /etc/nats/nats.conf", self.install)
        self.assertIn("--connect-timeout 2", self.install)
        self.assertIn('--max-time "${NATS_CURL_MAX_TIME}"', self.install)
        self.assertIn("NATS_HEALTH_DEADLINE=$((SECONDS + 30))", self.install)
        self.assertIn("while ((SECONDS < NATS_HEALTH_DEADLINE))", self.install)
        self.assertIn("http://127.0.0.1:8222/healthz", self.install)

    def test_catalog_documents_unauthenticated_defaults(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertIsNone(catalog["interface_port"])
        self.assertEqual(catalog["slug"], "nats")
        self.assertEqual(catalog["install_methods"][0]["resources"]["os"], "Debian")
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("trusted network", notes)
        self.assertIn("8222", notes)
        self.assertIn("4222", notes)
        self.assertIn("/etc/nats/nats.conf", notes)

    def test_scripts_syntax_and_catalog_valid_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")

    # --- CodeRabbit #738 remediation ---
    def test_update_validates_config_before_restart_and_awaits_health(self) -> None:
        validate = self.update.index("nats-server -t -c /etc/nats/nats.conf")
        restart = self.update.index("systemctl restart nats-server")
        health = self.update.index("http://127.0.0.1:${NATS_MONITOR_PORT}/healthz")
        self.assertLess(validate, restart)
        self.assertLess(restart, health)
        self.assertLess(health, self.update.index("Updated successfully!"))

    def test_update_reads_operator_monitor_port_for_readiness(self) -> None:
        # PRRT...UVaA: an operator-changed monitor_port must be the
        # readiness target; 8222 remains only the default.
        self.assertIn("monitor_port", self.update)
        self.assertIn('NATS_MONITOR_PORT="8222"', self.update)
        self.assertIn("http://127.0.0.1:${NATS_MONITOR_PORT}/healthz", self.update)
        self.assertNotIn("http://127.0.0.1:8222/healthz", self.update)
        parse = self.update.index("monitor_port[[:space:]]*:")
        restart = self.update.index("systemctl restart nats-server")
        self.assertLess(parse, restart)

    def test_monitor_port_parse_block_behavior(self) -> None:
        # Execute the extracted parse block against sample configs:
        # default 8222, operator 9222 (plain and quoted), commented-out
        # and out-of-range values ignored, last scalar wins.
        start = self.update.index('local NATS_MONITOR_PORT="8222"')
        end_marker = 'NATS_MONITOR_PORT="$_parsed_port"\n    fi\n  fi'
        end = self.update.index(end_marker, start) + len(end_marker)
        block = self.update[start:end]
        cases = [
            ("", "8222"),
            ("monitor_port: 9222\n", "9222"),
            ('monitor_port: "9222"\n', "9222"),
            ("# monitor_port: 9222\n", "8222"),
            ("monitor_port: 9222 # ops\n", "9222"),
            ("monitor_port: 99999\n", "8222"),
            ("monitor_port: 8222\nmonitor_port: 9222\n", "9222"),
        ]
        for conf_text, expected in cases:
            with self.subTest(conf=conf_text):
                with tempfile.TemporaryDirectory() as tmp:
                    conf = Path(tmp) / "nats.conf"
                    conf.write_text(conf_text, encoding="utf-8")
                    body = block.replace("/etc/nats/nats.conf", str(conf))
                    script = (
                        "f() {\n"
                        + body
                        + "\nprintf '%s' \"$NATS_MONITOR_PORT\"\n}\nf\n"
                    )
                    result = subprocess.run(
                        ["bash", "-c", script],
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    self.assertEqual(
                        result.returncode, 0, result.stdout + result.stderr
                    )
                    self.assertEqual(result.stdout.strip(), expected)

    def test_install_preserves_core_exit_trap(self) -> None:
        self.assertNotIn("trap '", self.install)
        self.assertNotIn("trap - EXIT", self.install)
        self.assertIn('rm -rf "$NATS_TMP"', self.install)

    def test_install_health_loop_never_zero_max_time(self) -> None:
        self.assertIn("if ((NATS_TIME_LEFT <= 0)); then", self.install)
        self.assertLess(
            self.install.index("if ((NATS_TIME_LEFT <= 0)); then"),
            self.install.index("--max-time"),
        )

    def test_catalog_placeholder_not_linkified_and_security_url(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        notes = "\n".join(n["text"] for n in catalog["notes"])
        self.assertIn("`curl http://<IP>:8222/healthz`", notes)
        self.assertIn("replace <IP>", notes)
        self.assertIn("https://docs.nats.io/learn/security/", notes)
        self.assertNotIn("running-a-nats-service/configuration/securing-nats", notes)


if __name__ == "__main__":
    unittest.main()
