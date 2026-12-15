#!/usr/bin/env python3
"""Regression tests for the Deceptifeed CodeRabbit remediation (#756).

Contracts:

* The ct updater verifies the installed ``deceptifeed`` unit stays
  active through a bounded startup period after ``./install.sh --yes``
  and exits nonzero otherwise, before printing the success message.
  The upstream upgrade can exit 0 after ``systemctl start`` even when
  the restarted application stops at once (e.g. a malformed
  config.xml), so the wrapper must not report success while the feed
  is down -- a single is-active sample can pass before the unit exits.
* The frontend note describes interactions (authentication attempts),
  not all connections: the pinned default config sets
  ``logConnections``/``reportConnections`` to false while interaction
  logging/reporting is enabled.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "deceptifeed.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "deceptifeed.json"
INSTALL_PATH = REPO_ROOT / "install" / "deceptifeed-install.sh"


class DeceptifeedRemediationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def _active_gate_block(self) -> str:
        # Extract only non-comment lines: a commented-out gate must not
        # satisfy this test (the old .index() slice matched comments).
        lines = self.ct.splitlines(keepends=True)
        active = [(i, l) for i, l in enumerate(lines) if not l.lstrip().startswith("#")]
        for_pos = next(
            (
                k
                for k, (_i, l) in enumerate(active)
                if l.lstrip().startswith("for ") and "seq" in l
            ),
            None,
        )
        self.assertIsNotNone(for_pos, "bounded stability loop not found")
        success_pos = next(
            k
            for k, (_i, l) in enumerate(active)
            if 'msg_ok "Updated ${APP} to v${DF_VERSION}"' in l
        )
        self.assertLess(for_pos, success_pos)
        start_line = active[for_pos][0]
        end_line = active[success_pos][0]
        return "".join(lines[start_line:end_line])

    def test_updater_checks_unit_active_before_success(self) -> None:
        # Ordering on active (non-comment) code only.
        active_text = "\n".join(
            l for l in self.ct.splitlines() if not l.lstrip().startswith("#")
        )
        upgrade_at = active_text.index("./install.sh --yes")
        check_at = active_text.index("systemctl is-active --quiet deceptifeed")
        success_at = active_text.index('msg_ok "Updated ${APP} to v${DF_VERSION}"')
        self.assertLess(upgrade_at, check_at)
        self.assertLess(check_at, success_at)
        branch = active_text[check_at:success_at]
        self.assertIn("exit 1", branch)
        self.assertIn("journalctl -u deceptifeed", branch)

    def test_service_gate_behaviour(self) -> None:
        import os
        import subprocess
        import tempfile

        block = self._active_gate_block()
        fake_systemctl = r"""#!/usr/bin/env bash
n=0; [[ -f "$DF_COUNT" ]] && n=$(cat "$DF_COUNT")
n=$((n + 1)); printf '%s' "$n" >"$DF_COUNT"
case "${DF_MODE:-active}" in
  active) exit 0 ;;
  inactive) exit 1 ;;
  flaky) [[ "$n" -le 2 ]] && exit 0 || exit 1 ;;
esac
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / "bin"
            bindir.mkdir()
            for name, body in (
                ("systemctl", fake_systemctl),
                ("sleep", "#!/usr/bin/env bash\nexit 0\n"),
            ):
                p = bindir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)
            harness = (
                "#!/usr/bin/env bash\n"
                "set -Ee -o pipefail\n"
                'APP="Deceptifeed"\nDF_VERSION="0.69.0"\n'
                'msg_error() { echo "MSG_ERROR:$*"; }\n'
                'msg_ok() { echo "MSG_OK:$*"; }\n'
                + block
                + 'msg_ok "Updated ${APP} to v${DF_VERSION}"\n'
                + 'echo "GATE_PASSED"\n'
            )
            script = root / "gate.sh"
            script.write_text(harness, encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            for mode, want_rc in (("active", 0), ("inactive", 1), ("flaky", 1)):
                count = root / f"count.{mode}"
                env["DF_COUNT"] = str(count)
                env["DF_MODE"] = mode
                r = subprocess.run(
                    ["bash", str(script)],
                    capture_output=True,
                    text=True,
                    timeout=30,
                    env=env,
                )
                checks = int(count.read_text(encoding="utf-8")) if count.exists() else 0
                if want_rc == 0:
                    self.assertEqual(r.returncode, 0, mode + r.stdout + r.stderr)
                    self.assertIn("GATE_PASSED", r.stdout)
                    self.assertIn("MSG_OK:Updated Deceptifeed to v0.69.0", r.stdout)
                    self.assertGreaterEqual(checks, 2, mode)
                else:
                    self.assertNotEqual(r.returncode, 0, mode + r.stdout + r.stderr)
                    self.assertNotIn("GATE_PASSED", r.stdout)
                    self.assertNotIn("MSG_OK:Updated", r.stdout)
                    self.assertIn("journalctl -u deceptifeed", r.stdout)

    def test_completion_banner_scheme_less_no_backticks_no_repeated_empty(self) -> None:
        # Sonar shell:S5332: the plain-text feed address is printed
        # scheme-less. Sonar shell:S1192: the footer is built with
        # printf -v and CL_RESET hoisted, so no empty string literal
        # repeats per line. Sonar shell:S7689: no backtick command
        # substitution (including in comments) remains in the ct script.
        self.assertNotIn("http://${IP}:9000", self.ct)
        self.assertIn("'%s%s%s%s:9000%s'", self.ct)
        self.assertEqual(self.ct.count("${CL}"), 1)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertNotIn("`", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_unit_name_matches_installer(self) -> None:
        # The upstream installer registers deceptifeed.service and the
        # shipped installer relies on it (restart hint in the JSON).
        install = INSTALL_PATH.read_text(encoding="utf-8")
        self.assertIn(
            "systemctl restart deceptifeed",
            " ".join(n["text"] for n in self.meta["notes"]),
        )
        self.assertIn("deceptifeed", install)

    def test_note_describes_interactions_not_all_connections(self) -> None:
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        honeypot_note = next(
            n["text"] for n in self.meta["notes"] if "SSH on 2222" in n["text"]
        )
        self.assertIn("authentication attempts (interactions)", honeypot_note)
        self.assertIn("logConnections", honeypot_note)
        self.assertIn("reportConnections", honeypot_note)
        self.assertIn("false", honeypot_note)
        self.assertNotIn("connections are logged and reported", notes)


if __name__ == "__main__":
    unittest.main()
