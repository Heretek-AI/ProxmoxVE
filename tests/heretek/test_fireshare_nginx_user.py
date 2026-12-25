#!/usr/bin/env python3
"""Regression tests for fireshare nginx ``user`` rewrite (issue #1416).

Upstream ``prod.conf`` changed its ``user`` directive from ``nginx`` to
``appuser``, which does not exist in the LXC, so nginx failed with
``getpwnam("appuser") failed``. Both the fresh-install path
(``install/fireshare-install.sh``) and the update path
(``ct/fireshare.sh`` ``update_script``) must rewrite the directive
username-agnostically to the existing root-run model, and the update
must heal an already-installed ``/etc/nginx/nginx.conf`` in place even
when ``__FIRESHARE_PORT__`` was already replaced (so the recopy guard
no longer triggers), then restart nginx.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "fireshare.sh"
INSTALL_PATH = REPO_ROOT / "install" / "fireshare-install.sh"

# The single username-agnostic rewrite expected in both scripts.
USER_SED = r"sed -i 's/^user[[:space:]]\+[^;]*;/user root;/' /etc/nginx/nginx.conf"


def _user_sed_lines(text: str) -> list[str]:
    return [
        line.strip()
        for line in text.splitlines()
        if "sed" in line and "nginx.conf" in line and line.strip().startswith("sed")
        and re.search(r"\^user\b", line)
    ]


def _run_sed(expr: str, content: str) -> str:
    """Run a sed expression (extracted from a script) on *content*."""
    result = subprocess.run(
        ["sed", expr], input=content, capture_output=True, text=True, check=False
    )
    assert result.returncode == 0, result.stderr
    return result.stdout


def _sed_expr(line: str) -> str:
    m = re.search(r"sed -i '([^']+)'", line)
    assert m, line
    return m.group(1)


class FireshareNginxUserTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_both_paths_rewrite_user_username_agnostically(self):
        for text, name in ((self.install, "install"), (self.ct, "ct")):
            lines = _user_sed_lines(text)
            self.assertTrue(lines, f"{name}: no user-directive sed found")
            for line in lines:
                self.assertIn(USER_SED, line)
                # The old literal-username match must be gone.
                self.assertNotIn("nginx;", line.split("/user root")[0] if "/user root" in line else line.replace("user root;", ""))
            self.assertNotIn("user[[:space:]]\\+nginx;", text)
            self.assertNotIn("user[[:space:]]\\+appuser;", text)

    def test_sed_rewrites_any_username_and_preserves_rest(self):
        expr = _sed_expr(_user_sed_lines(self.install)[0])
        cases = [
            "user appuser;\n",
            "user nginx;\n",
            "user nobody;\n",
            "user www-data;\n",
            "user  root;\n",
            "user root;\n",
            "user appuser ;\n",
        ]
        for case in cases:
            with self.subTest(case=case.strip()):
                out = _run_sed(expr, case + "worker_processes auto;\n")
                self.assertEqual(out, "user root;\nworker_processes auto;\n")
                # Idempotent: a second pass changes nothing.
                self.assertEqual(_run_sed(expr, out), out)

    def test_update_heal_not_gated_on_port_placeholder(self):
        # The heal sed must sit after/outside the __FIRESHARE_PORT__
        # recopy guard so a seeded conf with the placeholder already
        # replaced by 80 (and user appuser;) is repaired in place.
        guard = self.ct.index('if ! grep -q "__FIRESHARE_PORT__" /etc/nginx/nginx.conf; then')
        guard_end = self.ct.index("\n    fi\n", guard)
        heal = self.ct.index(USER_SED)
        self.assertGreater(heal, guard_end, "user rewrite must run unconditionally after the recopy guard")
        self.assertNotIn(USER_SED, self.ct[guard:guard_end])

    def test_update_restarts_nginx_after_heal(self):
        heal = self.ct.index(USER_SED)
        restart = self.ct.index("systemctl restart nginx", heal)
        start_fireshare = self.ct.index("systemctl start fireshare", restart)
        self.assertLess(heal, restart)
        self.assertLess(restart, start_fireshare)

    def test_fresh_install_preserves_other_rewrites(self):
        for needle in (
            "root /opt/fireshare-processed/",
            "root /opt/fireshare/app/client/build;",
            "__FIRESHARE_PORT__/80",
        ):
            self.assertIn(needle, self.install)
            self.assertIn(needle, self.ct)

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


class FireshareHealSimulationTests(unittest.TestCase):
    """Simulate the update heal on a seeded broken conf using the
    exact sed extracted from ct/fireshare.sh."""

    def test_seeded_appuser_conf_healed_preserving_port(self):
        ct = CT_PATH.read_text(encoding="utf-8")
        expr = _sed_expr(_user_sed_lines(ct)[0])
        seeded = (
            "user appuser;\n"
            "worker_processes auto;\n"
            "events { worker_connections 1024; }\n"
            "http { server { listen 80; root /opt/fireshare/app/client/build; } }\n"
        )
        with tempfile.TemporaryDirectory() as td:
            conf = Path(td) / "nginx.conf"
            conf.write_text(seeded, encoding="utf-8")
            result = subprocess.run(
                ["sed", "-i", expr, str(conf)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            healed = conf.read_text(encoding="utf-8")
        self.assertIn("user root;", healed)
        self.assertNotIn("appuser", healed)
        self.assertIn("listen 80;", healed)
        self.assertIn("root /opt/fireshare/app/client/build;", healed)


if __name__ == "__main__":
    unittest.main()
