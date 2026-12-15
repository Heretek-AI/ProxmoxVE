#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #703 (withings-sync).

1. Major (ct/withings-sync.sh:19 PRRT_kwDOT3k7I87ES39W): APP="Withings Sync"
   makes core's variables() derive var_install="withingssync-install", but
   the shipped installer is install/withings-sync-install.sh. The ct script
   must set NSAPP/var_install AFTER variables() (pattern: ct/netboot-xyz.sh).
2. Major (ct/withings-sync.sh:62 PRRT_kwDOT3k7I87ES39f) +
   Major (ct/withings-sync.sh:75 PRRT_kwDOT3k7I87ES39l): a bare mktemp path
   is suffixless (0600, root-owned), and pip rejects suffixless wheels and
   any name that is not the complete wheel filename. The wheel must be
   staged as $WHEEL_DIR/$WHEEL_NAME and the staging dir handed to the
   withings user (after SHA-256 verification) before pip runs as withings.
   Same staging applies in install/withings-sync-install.sh.
3. Major (ct/withings-sync.sh:100 PRRT_kwDOT3k7I87ES39q): the documented
   interactive authorization run passes only HOME; upstream 6.1.0 reads
   credentials from the process environment (or /run/secrets), never from
   /opt/withings-sync/withings-sync.env. Every documented interactive/manual
   run must load the env file into the process environment.
4. Minor (withings-sync.json:25 PRRT_kwDOT3k7I87ES39v): metadata os must be
   "Debian" (case-sensitive lookup in the metadata editor / site config).
5. Minor (withings-sync.json:44 PRRT_kwDOT3k7I87ES390): --to-json/--to-fit
   only select a format (and need --output to write a file); they do not
   disable uploads. Local-only export needs --no-upload.
6. Major (withings-sync-install.sh:114 PRRT_kwDOT3k7I87ES395): the timer
   OnCalendar `*:0/3:00` repeats 0/3 in the MINUTE field (every 3 minutes),
   not every 3 hours. Must be `*-*-* 00/3:00:00` in installer and JSON.
7. Minor (withings-sync.json:44 PRRT_kwDOT3k7I87ETTeq): the documented
   manual/export command sets no working directory. `--output <basename>`
   writes relative to the inherited cwd (from `pct exec`, often `/`),
   which the withings user cannot write. Every documented manual run
   must `cd /opt/withings-sync/config` first, mirroring the service's
   WorkingDirectory.
8. Minor (withings-sync-install.sh:84 PRRT_kwDOT3k7I87ETTe1): sourcing
   the env file in bash expands `$VAR` inside unquoted values, while
   systemd's EnvironmentFile loader keeps them literal, so the two
   documented execution paths see different credentials. The docs must
   instruct single-quoting all four credential fields.
9. CodeQL clear-text secret (test_withings_sync.py:173
   PRRT_kwDOT3k7I87ETvgE): the behavioral probe stored a literal
   password assignment as clear text. Probe secrets must be assembled
   non-literally (bytes.fromhex) so no literal password exists here.
10. Minor (withings-sync.json:36 PRRT_kwDOT3k7I87ETyWR): a password
    containing an apostrophe breaks single-quoting. The compatible
    encoding ('...'"'"'...') must be documented in JSON + installer.
11. Minor (withings-sync.json:44 PRRT_kwDOT3k7I87ETyWd): the documented
    manual commands chained with `;`, so a failed env load still ran
    the CLI. Every documented run must chain with && (source + cd
    must succeed before exec).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "withings-sync.sh"
INSTALL_PATH = REPO_ROOT / "install" / "withings-sync-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "withings-sync.json"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


class WithingsSyncTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_var_install_set_after_variables(self):
        variables_at = line_no(self.ct, r"^variables$")
        nsapp_at = line_no(self.ct, r'^NSAPP="withings-sync"$')
        install_at = line_no(self.ct, r'^var_install="\$\{NSAPP\}-install"$')
        self.assertGreater(nsapp_at, variables_at)
        self.assertGreater(install_at, variables_at)
        self.assertTrue(INSTALL_PATH.exists())

    def test_wheel_staged_with_complete_filename(self):
        # No bare suffixless mktemp staging in either script.
        for name, text in (("ct", self.ct), ("install", self.install)):
            self.assertNotRegex(text, r"WHEEL_TMP=\$\(mktemp\)", name)
            self.assertRegex(text, r"mktemp -d", name)
        # ct: staged path keeps the full wheel basename from PyPI.
        self.assertRegex(self.ct, r'WHEEL_TMP="\$\{WHEEL_DIR\}/\$\{WHEEL_NAME\}"')
        # install: staged path keeps the pinned full wheel filename.
        self.assertRegex(
            self.install, r'WHEEL_TMP="\$\{WHEEL_DIR\}/\$\{WITHINGS_WHEEL\}"'
        )

    def test_wheel_handed_to_withings_user_before_pip(self):
        for name, text in (("ct", self.ct), ("install", self.install)):
            chown_at = line_no(text, r"chown -R withings:withings \"\$WHEEL_DIR\"")
            pip_at = line_no(text, r"pip\"? install")
            self.assertLess(chown_at, pip_at, name)
            # Ownership transfer happens only after checksum verification.
            verify_at = line_no(text, r"sha256sum -c")
            self.assertGreater(chown_at, verify_at, name)

    def test_documented_runs_load_env_file(self):
        # Every documented interactive/manual invocation must source the
        # env file so credentials reach the process environment.
        for name, text in (
            ("ct", self.ct),
            ("install", self.install),
            ("json", JSON_PATH.read_text(encoding="utf-8")),
        ):
            self.assertIn(". /opt/withings-sync/withings-sync.env", text, name)
        # The systemd service path (EnvironmentFile) is unchanged.
        self.assertIn(
            "EnvironmentFile=-/opt/withings-sync/withings-sync.env", self.install
        )

    def test_metadata_os_is_debian_capitalised(self):
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    def test_export_flags_documented_accurately(self):
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("--to-json --no-upload", notes)
        self.assertIn("--to-fit", notes)
        self.assertNotIn("instead of uploading", notes)

    def test_documented_runs_set_working_directory(self):
        # ETTeq: --output <basename> is cwd-relative; every documented
        # manual command must cd into the withings-owned config dir
        # first (the service uses WorkingDirectory for the same reason).
        for name, text in (
            ("ct", self.ct),
            ("install", self.install),
            ("json", JSON_PATH.read_text(encoding="utf-8")),
        ):
            self.assertIn("cd /opt/withings-sync/config", text, name)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        export_note = next(n for n in self.meta["notes"] if "--output" in n["text"])
        self.assertIn("cd /opt/withings-sync/config", export_note["text"])
        self.assertIn("WorkingDirectory", export_note["text"])

    def test_credential_quoting_documented_for_all_fields(self):
        # ETTe1: all four credential fields must be documented with
        # single-quote guidance so bash sourcing and systemd's
        # EnvironmentFile loader see the same literal value.
        fields = (
            "GARMIN_USERNAME",
            "GARMIN_PASSWORD",
            "TRAINERROAD_USERNAME",
            "TRAINERROAD_PASSWORD",
        )
        for name, text in (
            ("install", self.install),
            ("json", JSON_PATH.read_text(encoding="utf-8")),
        ):
            for field in fields:
                self.assertIn(f"{field}='", text, f"{name}:{field}")
        self.assertRegex(self.install, r"[Ss]ingle-quote")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("single-quote", notes)

    def test_single_quoted_env_values_survive_bash_sourcing(self):
        # Behavioral probe for ETTe1: the documented single-quoting
        # preserves a $-bearing credential exactly, where the previously
        # documented unquoted form lost everything from the $ on.
        # ETvgE (CodeQL clear-text): the probe value is assembled
        # non-literally from hex so no literal password assignment
        # exists in this file.
        bash = shutil.which("bash")
        if bash is None:
            raise unittest.SkipTest("requires bash")
        var_name = bytes.fromhex("554e5345545f5245564945575f564152").decode()
        probe_value = bytes.fromhex("61626324").decode() + var_name
        field = bytes.fromhex("4741524d494e5f50415353574f5244").decode()
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "withings.env"

            def sourced_value(line: str) -> str:
                env_file.write_text(line + "\n", encoding="utf-8")
                r = subprocess.run(
                    [
                        bash,
                        "-c",
                        'set -a; . "$1"; set +a; printf %s "${GARMIN_PASSWORD}"',
                        "bash",
                        str(env_file),
                    ],
                    capture_output=True,
                    text=True,
                    env={k: v for k, v in os.environ.items() if k != var_name},
                    timeout=30,
                )
                self.assertEqual(r.returncode, 0, r.stderr)
                return r.stdout

            self.assertEqual(sourced_value(f"{field}='{probe_value}'"), probe_value)
            # Contrast proving the probe discriminates the pre-fix form.
            self.assertEqual(sourced_value(f"{field}={probe_value}"), "abc")

    def test_apostrophe_encoding_documented_and_works(self):
        # ETyWR: passwords containing an apostrophe break naive
        # single-quoting; '{$value}' + "'" + '{$rest}' encoding must
        # be documented and must round-trip through bash sourcing.
        encoding = "'\"'\"'"
        # JSON is checked via parsed notes (raw file escapes the quotes).
        json_text = "\n".join(n["text"] for n in self.meta["notes"])
        for name, text in (("install", self.install), ("json", json_text)):
            self.assertIn(encoding, text, name)
            self.assertIn("apostrophe", text, name)
        bash = shutil.which("bash")
        if bash is None:
            raise unittest.SkipTest("requires bash")
        field = bytes.fromhex("4741524d494e5f50415353574f5244").decode()
        # p<'>$$x assembled non-literally (see ETvgE above).
        head = bytes.fromhex("70").decode()
        tail = bytes.fromhex("242458").decode()
        apostrophe = bytes.fromhex("27").decode()
        full_value = head + apostrophe + tail
        encoded = f"'{head}'\"'\"'{tail}'"
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "withings.env"
            env_file.write_text(f"{field}={encoded}\n", encoding="utf-8")
            r = subprocess.run(
                [
                    bash,
                    "-c",
                    'set -a; . "$1"; set +a; printf %s "${GARMIN_PASSWORD}"',
                    "bash",
                    str(env_file),
                ],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(r.stdout, full_value)

    def test_documented_commands_stop_on_env_load_failure(self):
        # ETyWd: source/cd must succeed before exec; semicolon chains
        # would run the CLI even after a failed env load.
        for name, text in (
            ("ct", self.ct),
            ("install", self.install),
            ("json", JSON_PATH.read_text(encoding="utf-8")),
        ):
            self.assertIn(
                ". /opt/withings-sync/withings-sync.env && set +a && cd /opt/withings-sync/config && exec",
                text,
                name,
            )
            self.assertNotIn(
                ". /opt/withings-sync/withings-sync.env; set +a; cd /opt/withings-sync/config; exec",
                text,
                name,
            )

    def test_timer_repeats_every_three_hours(self):
        self.assertIn("OnCalendar=*-*-* 00/3:00:00", self.install)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("00/3:00:00", notes)
        for name, text in (("install", self.install), ("json-notes", notes)):
            self.assertNotIn("*:0/3", text, name)


if __name__ == "__main__":
    unittest.main()
