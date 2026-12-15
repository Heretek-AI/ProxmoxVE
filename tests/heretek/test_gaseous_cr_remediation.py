#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #803 (Gaseous Server).

Covers:
- ct/gaseous-server.sh exited 0 (bare `exit` after msg_error) when
  no installation existed. Fix: exit 1.
- Host-port validation used Bash arithmetic, where a leading zero
  means octal: "0100000" passed as 32768 while Compose parses it as
  decimal 100000 and rejects it. Fix: strip leading zeros, check
  length, then compare as decimal (10#) - in the installer and in
  the stack writer.
- IGDB credentials: a client id without a secret passed, and the
  compose file set igdbusehasheousproxy=true which the pinned
  v1.7.14 image never reads (no credential-free lookup path). Fix:
  both credentials required, dead proxy variable removed, JSON
  notes/labels corrected.
- The writer rewrote .env with TZ=UTC whenever the update shell had
  no exported TZ, discarding a stored time zone. Fix: explicit TZ,
  then stored TZ, then UTC.
- .env was first created by redirection under the inherited umask
  (0644), exposing the DB password until a later chmod. Fix: create
  at mode 0600 before writing secrets.
- The update path bypassed validation and saved invalid config.
  Fix: the writer validates resolved values before either file
  changes.
- JSON claimed the DB password lived only in .env. Fix: document
  the data/config.json and stdout-log copies.

Tests extract the gaseous-write-stack.sh heredoc and the installer
validation blocks from the production installer and run them
sandboxed. No network, root or Docker required.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "gaseous-server.sh"
INSTALL_PATH = REPO_ROOT / "install" / "gaseous-server-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "gaseous-server.json"

SENTINEL_ENV = "GASEOUS_HOST_PORT=5198\nGASEOUS_DB_PASSWORD=seedpw\n"
SENTINEL_COMPOSE = "SENTINEL-COMPOSE\n"


def extract_writer(install_text: str) -> str:
    marker = "cat >\"${GASEOUS_DIR}/gaseous-write-stack.sh\" <<'WRITEOF'\n"
    start = install_text.index(marker) + len(marker)
    end = install_text.index("\nWRITEOF\n", start)
    return install_text[start : end + 1]


def extract_install_port_block(install_text: str) -> str:
    start = install_text.index('GASEOUS_HOST_PORT="${var_gaseous_host_port:-5198}"')
    # The block ends just before the IGDB credentials comment.
    end = install_text.index("\n# IGDB credentials", start)
    return install_text[start:end]


class GaseousWriterTests(unittest.TestCase):
    def setUp(self):
        self.writer = extract_writer(INSTALL_PATH.read_text(encoding="utf-8"))

    def _run(self, args, seed_env=None, tz=None):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            script = root / "gaseous-write-stack.sh"
            script.write_text(
                self.writer.replace(
                    'GASEOUS_DIR="/opt/gaseous-server"', f'GASEOUS_DIR="{root}"'
                ),
                encoding="utf-8",
            )
            script.chmod(0o755)
            if seed_env is not None:
                (root / ".env").write_text(seed_env, encoding="utf-8")
                (root / "docker-compose.yml").write_text(
                    SENTINEL_COMPOSE, encoding="utf-8"
                )
            env = dict(os.environ)
            env.pop("TZ", None)
            if tz is not None:
                env["TZ"] = tz
            result = subprocess.run(
                ["bash", str(script), *args],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            env_file = root / ".env"
            compose = root / "docker-compose.yml"
            env_text = env_file.read_text(encoding="utf-8") if env_file.exists() else ""
            compose_text = (
                compose.read_text(encoding="utf-8") if compose.exists() else ""
            )
            mode = stat.S_IMODE(env_file.stat().st_mode) if env_file.exists() else None
            return result, env_text, compose_text, mode

    def test_valid_explicit_values_write_env_mode_600(self):
        result, env_text, compose_text, mode = self._run(
            ["5198", "myid", "mysecret", "dbpw123"]
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("GASEOUS_HOST_PORT=5198\n", env_text)
        self.assertEqual(mode, 0o600)
        self.assertNotIn("igdbusehasheousproxy", compose_text)

    def test_octal_looking_port_rejected_and_files_unchanged(self):
        result, env_text, compose_text, _ = self._run(
            ["0100000", "myid", "mysecret", "dbpw123"], seed_env=SENTINEL_ENV
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(env_text, SENTINEL_ENV)
        self.assertEqual(compose_text, SENTINEL_COMPOSE)

    def test_out_of_range_port_rejected_and_files_unchanged(self):
        result, env_text, compose_text, _ = self._run(
            ["70000", "myid", "mysecret", "dbpw123"], seed_env=SENTINEL_ENV
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(env_text, SENTINEL_ENV)
        self.assertEqual(compose_text, SENTINEL_COMPOSE)

    def test_leading_zero_port_normalized_as_decimal(self):
        result, env_text, _, _ = self._run(["05198", "myid", "mysecret", "dbpw123"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("GASEOUS_HOST_PORT=5198\n", env_text)

    def test_incomplete_igdb_pair_rejected(self):
        for args in (
            ["5198", "myid", "", "dbpw123"],
            ["5198", "", "mysecret", "dbpw123"],
        ):
            result, env_text, compose_text, _ = self._run(args, seed_env=SENTINEL_ENV)
            self.assertNotEqual(result.returncode, 0, args)
            self.assertEqual(env_text, SENTINEL_ENV, args)
            self.assertEqual(compose_text, SENTINEL_COMPOSE, args)

    def test_newline_in_igdb_id_rejected_and_files_unchanged(self):
        result, env_text, compose_text, _ = self._run(
            ["5198", "a\nb", "mysecret", "dbpw123"], seed_env=SENTINEL_ENV
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(env_text, SENTINEL_ENV)
        self.assertEqual(compose_text, SENTINEL_COMPOSE)

    def test_stored_tz_preserved_on_update(self):
        seed = (
            "GASEOUS_HOST_PORT=5199\nGASEOUS_IGDB_CLIENT_ID=a\n"
            "GASEOUS_IGDB_CLIENT_SECRET=b\nTZ=America/New_York\n"
        )
        result, env_text, _, _ = self._run(["", "", "", "dbpw123"], seed_env=seed)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("TZ=America/New_York\n", env_text)
        self.assertIn("GASEOUS_HOST_PORT=5199\n", env_text)

    def test_explicit_tz_wins_over_stored(self):
        seed = (
            "GASEOUS_HOST_PORT=5199\nGASEOUS_IGDB_CLIENT_ID=a\n"
            "GASEOUS_IGDB_CLIENT_SECRET=b\nTZ=America/New_York\n"
        )
        result, env_text, _, _ = self._run(
            ["", "", "", "dbpw123"], seed_env=seed, tz="Europe/Paris"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("TZ=Europe/Paris\n", env_text)

    def test_tz_defaults_to_utc(self):
        result, env_text, _, _ = self._run(["5198", "a", "b", "dbpw123"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("TZ=UTC\n", env_text)


class GaseousInstallPortTests(unittest.TestCase):
    def setUp(self):
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        self.block = extract_install_port_block(install_text)

    def _run_port(self, value: str):
        with tempfile.TemporaryDirectory() as td:
            harness = Path(td) / "h.sh"
            harness.write_text(
                "#!/usr/bin/env bash\nset -u\n"
                'msg_error() { echo "ERROR $*" >&2; }\n'
                f'var_gaseous_host_port="{value}"\n'
                + self.block
                + '\nprintf "PORT=%s\\n" "$GASEOUS_HOST_PORT"\n',
                encoding="utf-8",
            )
            return subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True, timeout=30
            )

    def test_octal_bypass_rejected(self):
        result = self._run_port("0100000")
        self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_valid_ports_accepted_and_normalized(self):
        for value, expected in (
            ("5198", "5198"),
            ("05198", "5198"),
            ("65535", "65535"),
        ):
            result = self._run_port(value)
            self.assertEqual(
                result.returncode, 0, f"{value}: {result.stdout} {result.stderr}"
            )
            self.assertIn(f"PORT={expected}\n", result.stdout)

    def test_invalid_ports_rejected(self):
        for value in ("0", "65536", "99999999999999999999", "abc", "51 98"):
            result = self._run_port(value)
            self.assertNotEqual(result.returncode, 0, value)


class GaseousMetadataTests(unittest.TestCase):
    def test_ct_missing_install_exits_1(self):
        ct_text = CT_PATH.read_text(encoding="utf-8")
        self.assertIn('msg_error "No ${APP} Installation Found!"\n    exit 1', ct_text)

    def test_json_notes_document_password_copies_and_required_igdb(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("data/config.json", notes)
        self.assertIn("logs", notes)
        self.assertNotIn("stored only in", notes)
        self.assertNotIn("igdbusehasheousproxy=true", notes)
        self.assertNotIn("proxy by default", notes)
        labels = " ".join(v.get("label", "") for v in data.get("app_vars", []))
        self.assertIn("required", labels)

    def test_completion_address_scheme_less_no_cleartext_literal(self):
        # Sonar shell:S5332: Gaseous serves plain HTTP on the
        # published host port, so the completion address is printed
        # scheme-less (the configured port variable is kept).
        ct_text = CT_PATH.read_text(encoding="utf-8")
        self.assertNotIn("http://", ct_text)
        self.assertIn("${IP}:${var_gaseous_host_port:-5198}", ct_text)
        self.assertNotIn("NOSONAR", ct_text)
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("open <container-ip>:5198", notes)
        self.assertNotIn("http://<container-ip>:5198", notes)

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            r = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(r.returncode, 0, f"{path}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
