#!/usr/bin/env python3
"""Regression tests for the native Jellyfin Vue LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "jellyfin-vue-install.sh"
CT = REPO_ROOT / "ct" / "jellyfin-vue.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "jellyfin-vue.json"
EXPECTED_PORT = 18114


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    pattern = re.compile(rf"^(?:function\s+)?{re.escape(name)}\(\)\s*\{{")
    start = next(i for i, line in enumerate(lines) if pattern.match(line))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class JellyfinVueInstallerTests(unittest.TestCase):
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

    def test_ct_header_slug_pin_and_resources(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('APP="Jellyfin Vue"', self.ct)
        self.assertIn('NSAPP="jellyfin-vue"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        var_idx = self.ct.splitlines().index("variables")
        nsapp_idx = next(
            i for i, line in enumerate(self.ct.splitlines()) if line.startswith("NSAPP=")
        )
        self.assertGreater(nsapp_idx, var_idx)
        self.assertIn('var_tags="${var_tags:-media;streaming;web}"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn("export var_jellyfin_vue_host=", self.ct)
        self.assertIn("export var_jellyfin_vue_port=", self.ct)
        self.assertIn('JELLYFIN_VUE_ENV_FILE="${JELLYFIN_VUE_BASE_DIR}/jellyfin-vue.env"', self.ct)
        self.assertIn('JELLYFIN_VUE_CONFIG_FILE="${JELLYFIN_VUE_BASE_DIR}/config.json"', self.ct)

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "jellyfin_vue_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = ["10.0.0.256", "999.0.0.1", "127.0.0.1/32", "example.com", "::1", "1.2.3", "1.2.3.4.5", "-1.2.3.4", "host name", ""]
        script = fn + '\nwhile IFS= read -r h; do\n  if jellyfin_vue_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\ndone\n'
        proc = subprocess.run(["bash", "-c", script], input="\n".join(valid + invalid) + "\n", capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "jellyfin_vue_port_valid")
        valid = ["1", "18114", "65535"]
        invalid = ["0", "65536", "abc", "", "-1", "18a"]
        script = "msg_error() { :; }\n" + fn + '\nwhile IFS= read -r p; do\n  if jellyfin_vue_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\ndone\n'
        proc = subprocess.run(["bash", "-c", script], input="\n".join(valid + invalid) + "\n", capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_env_parsing_and_probe_host(self) -> None:
        for kind, source in (("install", self.installer), ("ct", self.ct)):
            names = ("jellyfin_vue_env_value", "jellyfin_vue_env_host" if kind == "install" else "jellyfin_vue_config_host", "jellyfin_vue_env_port" if kind == "install" else "jellyfin_vue_config_port", "jellyfin_vue_probe_host")
            helpers = "\n".join(_extract_function(source, n) for n in names)
            host_fn = "jellyfin_vue_env_host" if kind == "install" else "jellyfin_vue_config_host"
            port_fn = "jellyfin_vue_env_port" if kind == "install" else "jellyfin_vue_config_port"
            with tempfile.TemporaryDirectory() as tmp:
                env_file = Path(tmp) / "jellyfin-vue.env"
                env_file.write_text("JELLYFIN_VUE_HOST=0.0.0.0\nJELLYFIN_VUE_PORT=19114\n", encoding="utf-8")
                script = (
                    'JELLYFIN_VUE_HOST="127.0.0.1"\nJELLYFIN_VUE_PORT="18114"\n'
                    'JELLYFIN_VUE_DEFAULT_HOST="127.0.0.1"\nJELLYFIN_VUE_DEFAULT_PORT="18114"\n'
                    f'JELLYFIN_VUE_ENV_FILE="{env_file}"\n'
                    + helpers
                    + f'\nh="$({host_fn})"\np="$({port_fn})"\nprintf "host=%s\\nport=%s\\nprobe=%s\\n" "$h" "$p" "$(jellyfin_vue_probe_host "$h")"\n'
                )
                res = self.run_bash(script)
                self.assertEqual(res.returncode, 0, res.stderr)
                parsed = dict(line.split("=", 1) for line in res.stdout.splitlines() if "=" in line)
                self.assertEqual(parsed, {"host": "0.0.0.0", "port": "19114", "probe": "127.0.0.1"})

    def test_anchor_index_preserves_readable_permissions(self) -> None:
        fn = _extract_function(self.installer, "jellyfin_vue_anchor_index")
        with tempfile.TemporaryDirectory() as tmp:
            index = Path(tmp) / "index.html"
            index.write_text("<html><head></head><body></body></html>\n", encoding="utf-8")
            index.chmod(0o644)
            res = self.run_bash(
                'msg_error() { echo "$*" >&2; }\n'
                + fn
                + f'\njellyfin_vue_anchor_index "{index}"\n'
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(index.stat().st_mode & 0o777, 0o644)
            self.assertIn('<base href="/">', index.read_text(encoding="utf-8"))

    def test_native_build_and_update_rollback(self) -> None:
        self.assertIn('NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs', self.installer)
        self.assertIn("https://api.github.com/repos/jellyfin/jellyfin-vue/commits/", self.installer)
        self.assertIn("pnpm install --frozen-lockfile", self.installer)
        self.assertIn("pnpm build", self.installer)
        self.assertIn("jellyfin_vue_anchor_index", self.installer)
        self.assertIn('chmod 600 "$JELLYFIN_VUE_ENV_FILE"', self.installer)
        self.assertIn('chmod 0644 "$JELLYFIN_VUE_CONFIG_FILE"', self.installer)
        self.assertIn("ExecStart=${JELLYFIN_VUE_LAUNCHER}", self.installer)
        self.assertIn("systemctl enable -q jellyfin-vue", self.installer)
        self.assertIn("systemctl restart jellyfin-vue", self.installer)

        update_body = _extract_function(self.ct, "update_script")
        self.assertIn("jellyfin_vue_rollback_and_probe", update_body)
        self.assertIn("jellyfin_vue_wait_for_health", update_body)
        self.assertGreater(update_body.index("systemctl restart jellyfin-vue"), update_body.index("pnpm build"))
        self.assertGreater(update_body.index("jellyfin_vue_wait_for_health"), update_body.index("systemctl restart jellyfin-vue"))
        self.assertGreater(update_body.index('>"$JELLYFIN_VUE_VERSION_FILE"'), update_body.index("jellyfin_vue_wait_for_health"))

    def test_no_machine_local_paths_or_disallowed_constructs(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer), ("meta", META.read_text(encoding="utf-8"))):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("wait -n", text, name)
            self.assertNotIn("${IP}:", text, name)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "jellyfin-vue")
        self.assertEqual(self.meta["interface_port"], EXPECTED_PORT)
        self.assertEqual(self.meta["config_path"], "/opt/jellyfin-vue/config.json")
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual((resources["cpu"], resources["ram"], resources["hdd"]), (2, 2048, 8))
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("no default credentials", notes)
        self.assertIn("127.0.0.1:18114", notes)
        self.assertIn("GPL-3.0-only", notes)


if __name__ == "__main__":
    unittest.main()
