#!/usr/bin/env python3
"""Regression tests for the native Vert LXC installer."""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "vert-install.sh"
CT = REPO_ROOT / "ct" / "vert.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "vert.json"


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


class VertInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, input_text: str | None = None) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], input=input_text, capture_output=True, text=True, timeout=60
        )

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "vert_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = ["10.0.0.256", "999.0.0.1", "127.0.0.1/32", "example.com", "host name", "::1", "1.2.3", "1.2.3.4.5", "-1.2.3.4", ""]
        script = fn + '\nwhile IFS= read -r h; do\n  if vert_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\ndone\n'
        proc = self.run_bash(script, input_text="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "vert_port_valid")
        valid = ["1", "18127", "65535"]
        invalid = ["0", "65536", "abc", "-1", "18 27", ""]
        script = "msg_error() { :; }\n" + fn + '\nwhile IFS= read -r p; do\n  if vert_port_valid VERT_PORT "$p" 2>/dev/null; then echo "OK $p"; else echo "BAD $p"; fi\ndone\n'
        proc = self.run_bash(script, input_text="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_env_parsing_and_seed(self) -> None:
        for source_name, source in (("install", self.installer), ("ct", self.ct)):
            names = ("vert_env_value", "vert_env_port" if source is self.installer else "vert_config_port", "vert_env_host" if source is self.installer else "vert_config_host", "vert_probe_host")
            helpers = "\n".join(_extract_function(source, n) for n in names)
            host_fn = "vert_env_host" if source is self.installer else "vert_config_host"
            port_fn = "vert_env_port" if source is self.installer else "vert_config_port"
            with tempfile.TemporaryDirectory() as tmp:
                env_file = Path(tmp) / "vert.env"
                env_file.write_text("VERT_HOST=0.0.0.0\nVERT_PORT=19000\n", encoding="utf-8")
                script = (
                    helpers
                    + f'\nVERT_ENV_FILE="{env_file}"\nVERT_HOST="127.0.0.1"\nVERT_PORT="18127"\nVERT_DEFAULT_HOST="127.0.0.1"\nVERT_DEFAULT_PORT="18127"\n'
                    + f'printf "host=%s\\nport=%s\\nprobe=%s\\n" "$({host_fn})" "$({port_fn})" "$(vert_probe_host "$({host_fn})")"\n'
                )
                res = self.run_bash(script)
                self.assertEqual(res.returncode, 0, res.stderr)
                parsed = dict(line.split("=", 1) for line in res.stdout.splitlines() if "=" in line)
                self.assertEqual(parsed, {"host": "0.0.0.0", "port": "19000", "probe": "127.0.0.1"}, source_name)

        seed_fn = _extract_function(self.installer, "vert_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "vert.env"
            var_dir = Path(tmp) / "var"
            script = (
                'msg_info() { :; }\nmsg_ok() { :; }\n'
                f'VERT_ENV_FILE="{env_file}"\nVERT_HOST="127.0.0.1"\nVERT_PORT="18127"\nVERT_VAR_DIR="{var_dir}"\n'
                + seed_fn
                + "\nvert_seed_env_file\n"
            )
            res = self.run_bash(script)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="vert"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn("https://bun.sh/install", self.installer)
        self.assertIn("bun run build", self.installer)
        self.assertIn("ExecStart=${VERT_LAUNCHER}", self.installer)

        update_body = _extract_function(self.ct, "update_script")
        self.assertIn("vert_rollback_and_probe", update_body)
        self.assertIn("vert_wait_for_site", update_body)
        self.assertGreater(update_body.index("systemctl restart vert"), update_body.index("bun run build"))
        self.assertGreater(update_body.index("vert_wait_for_site"), update_body.index("systemctl restart vert"))
        self.assertGreater(update_body.index('>"$VERT_VERSION_FILE"'), update_body.index("vert_wait_for_site"))

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "vert")
        self.assertEqual(self.meta["interface_port"], 18127)
        self.assertEqual(self.meta["config_path"], "/opt/vert/vert.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (2, 2048, 8))
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("127.0.0.1:18127", notes)
        self.assertIn("AGPL-3.0-only", notes)


if __name__ == "__main__":
    unittest.main()
