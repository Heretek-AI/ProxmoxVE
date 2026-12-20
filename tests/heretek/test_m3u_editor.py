#!/usr/bin/env python3
"""Regression tests for the native M3U Editor LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "m3u-editor-install.sh"
CT = REPO_ROOT / "ct" / "m3u-editor.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "m3u-editor.json"
WAIVERS = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"
ZTNET = REPO_ROOT / "ct" / "ztnet.sh"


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


class M3uEditorInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, **kwargs) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60, check=False, **kwargs
        )

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_validators_and_env_seeding(self) -> None:
        fn = _extract_function(self.installer, "m3u_editor_host_valid")
        script = fn + '\nfor h in 127.0.0.1 0.0.0.0 localhost 10.0.0.256 ""; do if m3u_editor_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("OK 127.0.0.1", res.stdout)
        self.assertIn("BAD 10.0.0.256", res.stdout)

        seed_fns = "\n".join(_extract_function(self.installer, n) for n in ("m3u_editor_render_env", "m3u_editor_seed_env_file"))
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.env"
            env_file = Path(tmp) / "m3u-editor.env"
            sample.write_text(
                "M3U_EDITOR_MODE=__M3U_EDITOR_MODE__\nM3U_EDITOR_BIND_HOST=__M3U_EDITOR_BIND_HOST__\nAPP_PORT=__APP_PORT__\nAPP_URL=__APP_URL__\nPG_PASSWORD=__PG_PASSWORD__\nREDIS_PASSWORD=__REDIS_PASSWORD__\nM3U_PROXY_TOKEN=__M3U_PROXY_TOKEN__\n",
                encoding="utf-8",
            )
            res = self.run_bash(
                'msg_info() { :; }\nmsg_error() { echo "$*" >&2; }\n'
                + seed_fns
                + f'\nm3u_editor_seed_env_file "{env_file}" "{sample}" 127.0.0.1 18154 proxy http://127.0.0.1:18154\n'
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("__", env_file.read_text(encoding="utf-8"))

    def test_ct_contract_and_update_rollback(self) -> None:
        self.assertEqual(self.ct.splitlines()[:3], ZTNET.read_text(encoding="utf-8").splitlines()[:3])
        self.assertIn('NSAPP="m3u-editor"', self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)
        self.assertIn("setup_docker", self.installer)
        self.assertIn('m3u_editor_resolve_tag "m3ue/m3u-editor"', self.installer)
        self.assertIn(".proxy_version", self.ct)
        self.assertIn(".proxy_version", self.installer)
        self.assertIn("legacy tap layout", self.ct)
        self.assertIn("ExecStart=${M3U_EDITOR_LAUNCHER} up", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("m3u_editor_rollback_and_probe", updater)
        self.assertIn("m3u_editor_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl restart m3u-editor"), updater.index("docker compose"))
        self.assertGreater(updater.index("m3u_editor_wait_for_health"), updater.index("systemctl restart m3u-editor"))
        self.assertGreater(updater.index('>"$M3U_EDITOR_VERSION_FILE"'), updater.index("m3u_editor_wait_for_health"))

    def test_secrets_not_logged(self) -> None:
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("token", "pg_password", "redis_password", "M3U_PROXY_TOKEN", "PG_PASSWORD", "REDIS_PASSWORD"):
                    self.assertNotIn(var, line, line)

    def test_e2e_waiver_registry_matches_catalog(self) -> None:
        registry = json.loads(WAIVERS.read_text(encoding="utf-8"))
        entries = [w for w in registry["waivers"] if w["app"] == "m3u-editor"]
        self.assertEqual(len(entries), 1)
        entry = entries[0]
        notes = [n["text"] for n in self.meta["notes"] if "E2E waiver" in n["text"]]
        self.assertEqual(len(notes), 1)
        self.assertEqual(entry["waiver_note"], notes[0])


if __name__ == "__main__":
    unittest.main()
