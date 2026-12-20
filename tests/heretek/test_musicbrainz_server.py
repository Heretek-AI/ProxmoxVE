#!/usr/bin/env python3
"""Regression tests for the native MusicBrainz Server LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "musicbrainz-server-install.sh"
CT = REPO_ROOT / "ct" / "musicbrainz-server.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "musicbrainz-server.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class MusicbrainzServerInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_validators_and_env_seeding(self) -> None:
        fn = _extract_function(self.installer, "musicbrainz_server_host_valid")
        script = fn + '\nfor h in 127.0.0.1 0.0.0.0 localhost 10.0.0.256 ""; do if musicbrainz_server_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("OK 127.0.0.1", res.stdout)
        self.assertIn("BAD 10.0.0.256", res.stdout)

        seed_fn = _extract_function(self.installer, "musicbrainz_server_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            var_dir = Path(tmp) / "var"
            env_file = Path(tmp) / "musicbrainz-server.env"
            script = (
                f'MUSICBRAINZ_SERVER_VAR_DIR="{var_dir}"\nMUSICBRAINZ_SERVER_ENV_FILE="{env_file}"\n'
                + 'MUSICBRAINZ_SERVER_HOST="127.0.0.1"\nMUSICBRAINZ_SERVER_PORT="18125"\nMUSICBRAINZ_SERVER_PUBLIC_HOST="127.0.0.1"\n'
                + seed_fn
                + '\nmusicbrainz_server_seed_env "deadbeef"\n'
            )
            res = self.run_bash(script)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertIn("POSTGRES_PASSWORD=deadbeef", env_file.read_text(encoding="utf-8"))

    def test_seed_sample_query_separates_schema_and_table_checks(self) -> None:
        self.assertIn("SELECT 1 FROM pg_namespace WHERE nspname = 'musicbrainz'", self.installer)
        self.assertIn("SELECT to_regclass('musicbrainz.artist') IS NOT NULL", self.installer)
        self.assertNotIn('2>/dev/null)"; then', self.installer)
        self.assertIn('die "failed to query musicbrainz schema state"', self.installer)

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="musicbrainz-server"', self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)
        self.assertIn("setup_docker", self.installer)
        self.assertIn("https://api.github.com/repos/metabrainz/musicbrainz-docker/releases/latest", self.installer)
        self.assertIn("ExecStart=${MUSICBRAINZ_SERVER_LAUNCHER} serve", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("musicbrainz_server_rollback_and_probe", updater)
        self.assertIn("musicbrainz_server_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl restart musicbrainz-server"), updater.index("bootstrap"))
        self.assertGreater(updater.index("musicbrainz_server_wait_for_health"), updater.index("systemctl restart musicbrainz-server"))
        self.assertGreater(updater.index('>"$MUSICBRAINZ_SERVER_VERSION_FILE"'), updater.index("musicbrainz_server_wait_for_health"))

    def test_secrets_not_logged(self) -> None:
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("musicbrainz_server_db_password", "ops_db_password", "POSTGRES_PASSWORD="):
                    self.assertNotIn(var, line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "musicbrainz-server")
        self.assertEqual(self.meta["interface_port"], 18125)
        self.assertEqual(self.meta["config_path"], "/opt/musicbrainz-server/musicbrainz-server.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (4, 8192, 50))
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("sample database", notes)
        self.assertIn("POSTGRES_PASSWORD", notes)


if __name__ == "__main__":
    unittest.main()
