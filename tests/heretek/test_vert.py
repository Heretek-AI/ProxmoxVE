#!/usr/bin/env python3
"""Regression tests for the Vert LXC installer (ProxmoxVE issue #435).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install vert`` with an exact pinned version and the
    per-package ``vert-latest`` release base, failing closed until the
    artifact is published,
  * bind host/port validation and env-file fallbacks for the tap port
    18127, env seeding modes and preservation across reinstalls,
  * launcher nginx relocation check, bounded GET / probe, and update
    rollback on restart or probe failure (with the releases-shaped
    manifest exact-pin limitation documented),
  * metadata fields and honest notes.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "vert-install.sh"
CT = REPO_ROOT / "ct" / "vert.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "vert.json"
VERSION = "0.0.1.20261126202441-git5f014fb"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template or parameter expansion contains braces
    intact.
    """
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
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
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(
        self,
        script: str,
        env: dict[str, str] | None = None,
        input_text: str | None = None,
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            input=input_text,
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    # --- behavioral: host / port validators ---------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "vert_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "::1",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if vert_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script, input_text="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "vert_port_valid")
        script = (
            "msg_error() { :; }\n" + fn + "\nwhile IFS= read -r p; do\n"
            '  if vert_port_valid VERT_PORT "$p" 2>/dev/null; then echo "OK $p"; '
            'else echo "BAD $p"; fi\n'
            "done\n"
        )
        valid = ["1", "18127", "65535"]
        invalid = ["0", "65536", "abc", "-1", "18 27", ""]
        proc = self.run_bash(script, input_text="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env parsing and probe host -----------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        if source is self.installer:
            names = (
                "vert_env_value",
                "vert_env_port",
                "vert_env_host",
                "vert_probe_host",
            )
            host_expr = "vert_env_host"
            port_expr = "vert_env_port"
        else:
            names = (
                "vert_env_value",
                "vert_config_host",
                "vert_config_port",
                "vert_probe_host",
            )
            host_expr = "vert_config_host"
            port_expr = "vert_config_port"
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "vert.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nVERT_ENV_FILE="{env_file}"\n'
                + 'VERT_HOST="127.0.0.1"\n'
                + 'VERT_PORT="18127"\n'
                + 'VERT_DEFAULT_HOST="127.0.0.1"\n'
                + 'VERT_DEFAULT_PORT="18127"\n'
                + f'printf "host=%s\\n" "$({host_expr})"\n'
                + f'printf "port=%s\\n" "$({port_expr})"\n'
                + 'printf "probe=%s\\n" "$(vert_probe_host "$('
                + host_expr
                + ')")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for source in (self.installer, self.ct):
            with self.subTest(source="install" if source is self.installer else "ct"):
                out = self._run_env_helpers(
                    source, "VERT_HOST=127.0.0.1\nVERT_PORT=18127\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18127", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_lan_and_malformed(self) -> None:
        sources = (("install", self.installer), ("ct", self.ct))
        for source_name, source in sources:
            out = self._run_env_helpers(source, "VERT_HOST=0.0.0.0\nVERT_PORT=19000\n")
            self.assertEqual(out["probe"], "127.0.0.1")
            self.assertEqual(out["port"], "19000")
            out = self._run_env_helpers(
                source, "VERT_HOST=192.168.31.10\nVERT_PORT=19001\n"
            )
            self.assertEqual(out["probe"], "192.168.31.10")
            self.assertEqual(out["host"], "192.168.31.10")
            for content in (
                "VERT_PORT=abc\n",
                "VERT_PORT=99999\n",
                "VERT_PORT=0\n",
                "VERT_HOST=not a host\nVERT_PORT=18127\n",
                "",
            ):
                with self.subTest(source=source_name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18127")
                    if "not a host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: env seeding / preservation / permissions ---------

    def _run_seed(self, existing: str | None) -> tuple[str, int, str]:
        fn = _extract_function(self.installer, "vert_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "vert.env"
            if existing is not None:
                env_file.write_text(existing)
                env_file.chmod(0o600)
            script = (
                "msg_info() { printf '%s\\n' \"$*\"; }\n"
                "msg_ok() { printf '%s\\n' \"$*\"; }\n"
                + fn
                + f'\nVERT_ENV_FILE="{env_file}"\n'
                + 'VERT_HOST="127.0.0.1"\n'
                + 'VERT_PORT="18127"\n'
                + f'VERT_VAR_DIR="{tmp}/var/vert"\n'
                + "vert_seed_env_file\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text()
            mode = stat.S_IMODE(env_file.stat().st_mode)
            return content, mode, result.stdout

    def test_seed_env_creates_mode_600_with_defaults(self) -> None:
        content, mode, _ = self._run_seed(None)
        self.assertEqual(mode, 0o600)
        self.assertIn("VERT_HOST=127.0.0.1\n", content)
        self.assertIn("VERT_PORT=18127\n", content)
        self.assertIn("VERT_VAR=", content)
        self.assertTrue(content.endswith("/var/vert\n"))

    def test_seed_env_preserves_existing_edits(self) -> None:
        existing = (
            "VERT_HOST=0.0.0.0\nVERT_PORT=19002\nVERT_VAR=/srv/vert\n# operator edit\n"
        )
        content, mode, stdout = self._run_seed(existing)
        self.assertEqual(content, existing)
        self.assertEqual(mode, 0o600)
        self.assertIn("preserved", stdout)

    # --- behavioral: launcher nginx relocation probe ------------------

    def test_launcher_nginx_reader(self) -> None:
        fn = _extract_function(self.installer, "vert_launcher_nginx")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            relocated = root / "vert"
            relocated.write_text('VERT_NGINX="nginx"\nVERT_VAR_DEFAULT="/x"\n')
            link = root / "current-bin"
            link.symlink_to(relocated)
            absolute = root / "vert-abs"
            absolute.write_text('VERT_NGINX="/opt/homebrew/bin/nginx"\n')
            script = (
                fn
                + f'\nprintf "reloc=%s\\n" "$(vert_launcher_nginx "{link}")"\n'
                + f'printf "abs=%s\\n" "$(vert_launcher_nginx "{absolute}")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("reloc=nginx\n", result.stdout)
        self.assertIn("abs=/opt/homebrew/bin/nginx\n", result.stdout)

    # --- behavioral: bounded site probe -------------------------------

    def test_wait_for_site_probe_is_bounded_loopback_http(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, name)
            for name in (
                "vert_env_value",
                "vert_config_host",
                "vert_config_port",
                "vert_probe_host",
                "vert_wait_for_site",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "vert.env"
            env_file.write_text("VERT_HOST=127.0.0.1\nVERT_PORT=18127\n")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            record = root / "curl.args"
            fake_curl = bin_dir / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "%s\\n" "$*" >"{record}"\n'
                "printf '200'\n"
            )
            fake_curl.chmod(0o755)
            script = (
                helpers
                + f'\nVERT_ENV_FILE="{env_file}"\n'
                + 'VERT_DEFAULT_HOST="127.0.0.1"\n'
                + 'VERT_DEFAULT_PORT="18127"\n'
                + "vert_wait_for_site\n"
            )
            env = {"PATH": f"{bin_dir}:/usr/bin:/bin"}
            result = self.run_bash(script, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            args = record.read_text()
        self.assertIn("--proto", args)
        self.assertIn("=http", args)
        self.assertIn("--max-time 5", args)
        self.assertIn("--connect-timeout 2", args)
        self.assertIn("http://127.0.0.1:18127/", args)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--proto-redir '=http'", text, name)
            self.assertIn("--max-time 5", text, name)

    # --- structural: ct script ----------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('NSAPP="vert"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_vert_host=", self.ct)
        self.assertIn("export var_vert_port=", self.ct)
        self.assertIn('readonly VERT_DEFAULT_PORT="18127"', self.ct)

    def test_no_agent_ready_or_banner_tools(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    # --- structural: installer ----------------------------------------

    def test_installer_bootstrap_contract(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertTrue(
            self.installer.index("COMMUNITY_SCRIPTS_URL=")
            < self.installer.index("source /dev/stdin")
        )

    def test_tap_install_pin_exact_version_and_release_base(self) -> None:
        self.assertIn(f'VERT_VERSION="${{VERT_VERSION:-{VERSION}}}"', self.installer)
        self.assertIn(
            'tap_pkg_install vert "$VERT_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("releases/download/vert-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Exact pin only: "latest" is rejected and the fail-closed error
        # names the publish workflow path.
        self.assertIn('"$VERT_VERSION" == "latest"', self.installer)
        self.assertIn("failed (nothing was activated)", self.installer)
        self.assertIn("package=vert", self.installer)
        self.assertIn("vert_launcher_nginx", self.installer)
        self.assertIn('VERT_NGINX="', self.installer)

    def test_nginx_installed_and_launcher_checked(self) -> None:
        self.assertIn("nginx", self.installer)
        self.assertIn("command -v nginx >/dev/null 2>&1", self.installer)
        self.assertIn("/opt/vert/current/bin/vert", self.installer)
        self.assertIn(
            "ln -sf /opt/vert/current/bin/vert /usr/local/bin/vert", self.installer
        )

    def test_service_unit_uses_env_file_and_stable_paths(self) -> None:
        self.assertIn('VERT_VAR_DIR="/opt/vert/var/vert"', self.installer)
        self.assertIn('VERT_ENV_FILE="/opt/vert/vert.env"', self.installer)
        self.assertIn("EnvironmentFile=${VERT_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/vert", self.installer)
        self.assertIn("systemctl enable -q vert", self.installer)
        # Stable state dir is outside the versioned tap keg.
        self.assertNotIn("/versions/", self.installer)

    # --- structural: update path --------------------------------------

    def test_update_tap_pinned_upgrade_probe_and_rollback(self) -> None:
        self.assertIn(f'local version="{VERSION}"', self.ct)
        self.assertIn(
            'tap_pkg_update vert "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("tap_pkg_rollback vert", self.ct)
        self.assertIn("releases-shaped", self.ct)
        self.assertIn("releases/download/vert-latest", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertNotIn("tap_pkg_update vert latest", self.ct)
        # Probe gates the reported success.
        update_body = self.ct.split("function update_script()", 1)[1]
        self.assertLess(
            update_body.index("vert_wait_for_site"),
            update_body.index("Updated successfully!"),
        )

    # --- structural: metadata ------------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "vert")
        self.assertEqual(self.meta["name"], "Vert")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["interface_port"], 18127)
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["config_path"], "/opt/vert/vert.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/vert.sh")
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 512)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertTrue(self.meta["notes"])
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning", "error"})
            self.assertTrue(note["text"])
        notes = " ".join(note["text"] for note in self.meta["notes"])
        self.assertIn("127.0.0.1:18127", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("VERT_HOST", notes)
        self.assertIn("vertd.vert.sh", notes)
        self.assertIn("releases-shaped", notes)
        self.assertIn("0600", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertNotIn("http://", notes.replace("http://127.0.0.1", ""))


if __name__ == "__main__":
    unittest.main()
