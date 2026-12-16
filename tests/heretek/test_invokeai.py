#!/usr/bin/env python3
"""Regression tests for the InvokeAI LXC installer (issue #449).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install invokeai`` with a pin variable (default 7.0.0,
    the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * CPython 3.12 and uv are provisioned through the core setup_uv helper
    and python3.12 is symlinked into /usr/local/bin for the relocated
    standalone launcher,
  * the per-service env file under /opt/invokeai (mode 0600) is seeded
    once and preserved across reinstalls/updates (no generated passwords
    are needed because InvokeAI auth lives in its SQLite database),
  * bind validation accepts only loopback/wildcard/localhost/IPv4
    addresses and ports 1-65535, and the torch backend allowlist rejects
    unknown values,
  * install and update gate on a bounded GET /api/v1/app/version probe
    and the update rolls back (once) when setup, restart, or probe fails
    after a swap,
  * the ct and install probes use loopback HTTP for loopback/wildcard
    binds and a scheme-less URL for a specific LAN bind.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "invokeai-install.sh"
CT = REPO_ROOT / "ct" / "invokeai.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "invokeai.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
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


class InvokeaiInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: bind / port / backend validators -----------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "invokeai_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "192.168.31.10", "localhost"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if invokeai_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_and_backend_validation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("invokeai_port_valid", "invokeai_backend_valid")
        )
        script = (
            'msg_error() { echo "ERR $*" >&2; }\n'
            + helpers
            + """
for p in 18022 1 65535 18122; do
  invokeai_port_valid TEST "$p" || exit 1
done
for p in "" abc 0 65536 -1 '18122 '; do
  if invokeai_port_valid TEST "$p" 2>/dev/null; then echo "PORT_OK $p"; fi
done
for b in cpu cu130 xpu rocm7.2; do
  invokeai_backend_valid "$b" || { echo "BAD_BACKEND $b" >&2; exit 1; }
done
for b in cuda metal auto ""; do
  if invokeai_backend_valid "$b"; then echo "BACKEND_OK $b"; fi
done
echo DONE
"""
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("DONE", proc.stdout)
        self.assertNotIn("PORT_OK", proc.stdout)
        self.assertNotIn("BACKEND_OK", proc.stdout)

    # --- behavioral: env config parsing + probe host ------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        if source == self.ct:
            names = (
                "invokeai_env_value",
                "invokeai_config_host",
                "invokeai_config_port",
                "invokeai_probe_host",
            )
            fallback = ""
        else:
            names = (
                "invokeai_env_value",
                "invokeai_env_host",
                "invokeai_env_port",
                "invokeai_probe_host",
            )
            fallback = 'INVOKEAI_HOST="127.0.0.1"\nINVOKEAI_PORT="18122"\n'
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "invokeai.env"
            env_file.write_text(env_content)
            if source == self.ct:
                host_call = 'printf "host=%s\\n" "$(invokeai_config_host)"'
                port_call = 'printf "port=%s\\n" "$(invokeai_config_port)"'
                host_expr = "$(invokeai_config_host)"
            else:
                host_call = 'printf "host=%s\\n" "$(invokeai_env_host)"'
                port_call = 'printf "port=%s\\n" "$(invokeai_env_port)"'
                host_expr = "$(invokeai_env_host)"
            script = (
                helpers
                + f'\nINVOKEAI_ENV_FILE="{env_file}"\n'
                + fallback
                + host_call
                + "\n"
                + port_call
                + "\n"
                + f'printf "probe=%s\\n" "$(invokeai_probe_host {host_expr})"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_config_parse(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "INVOKEAI_HOST=127.0.0.1\nINVOKEAI_PORT=18122\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18122", "probe": "127.0.0.1"}
                )
                out = self._run_config_helpers(
                    source, "INVOKEAI_HOST=0.0.0.0\nINVOKEAI_PORT=9090\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "9090")
                out = self._run_config_helpers(
                    source, "INVOKEAI_HOST=192.168.31.10\nINVOKEAI_PORT=18122\n"
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_config_helpers(
                    source, "INVOKEAI_HOST=::1\nINVOKEAI_PORT=18122\n"
                )
                self.assertEqual(out["probe"], "::1")

    def test_env_config_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "INVOKEAI_PORT=abc\n",
                "INVOKEAI_PORT=99999\n",
                "INVOKEAI_PORT=0\n",
                "INVOKEAI_HOST=not a host\nINVOKEAI_PORT=18122\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["port"], "18122")
                    if "not a host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: bounded health probe -----------------------------

    def test_health_probe_urls_and_bounds(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18122/api/v1/app/version"),
            ("0.0.0.0", "http://127.0.0.1:18122/api/v1/app/version"),
            ("localhost", "http://127.0.0.1:18122/api/v1/app/version"),
            ("192.168.31.10", "192.168.31.10:18122/api/v1/app/version"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            if name == "ct":
                names = (
                    "invokeai_env_value",
                    "invokeai_config_host",
                    "invokeai_config_port",
                    "invokeai_probe_host",
                    "invokeai_health_once",
                    "invokeai_wait_for_health",
                )
                fallback = ""
            else:
                names = (
                    "invokeai_env_value",
                    "invokeai_env_host",
                    "invokeai_env_port",
                    "invokeai_probe_host",
                    "invokeai_health_once",
                    "invokeai_wait_for_health",
                )
                fallback = 'INVOKEAI_HOST="127.0.0.1"\nINVOKEAI_PORT="18122"\n'
            helpers = "\n".join(_extract_function(source, fn) for fn in names)
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "invokeai.env"
                        env_file.write_text(
                            f"INVOKEAI_HOST={bind}\nINVOKEAI_PORT=18122\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nINVOKEAI_ENV_FILE="{env_file}"\n'
                            + fallback
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + ' printf \'{"version":"7.0.0"}\\n200\'; }\n'
                            + "invokeai_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("5", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("2", args)
                    self.assertIn("--proto", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="invokeai"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_invokeai_host=", self.ct)
        self.assertIn("export var_invokeai_port=", self.ct)
        self.assertIn("export var_invokeai_torch_backend=", self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('INVOKEAI_VERSION="${INVOKEAI_VERSION:-7.0.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install invokeai "$INVOKEAI_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("invokeai-latest", self.installer)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=invokeai", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        # The standalone launcher needs these on PATH; install provisions both.
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn(
            'ln -sf "$invokeai_python_bin" /usr/local/bin/python3.12', self.installer
        )
        self.assertIn("command -v uv", self.installer)

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertIn("invokeai-latest", self.ct)
        self.assertIn('local version="7.0.0"', self.ct)
        self.assertIn(
            'tap_pkg_update invokeai "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback invokeai", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("invokeai_wait_for_health"), 3)
        # Runtime setup runs for the swapped keg before restart and on rollback.
        self.assertIn("invokeai_run_setup", self.ct)
        self.assertIn("systemctl stop invokeai", self.ct)

    def test_env_file_preservation_and_mode600(self) -> None:
        self.assertIn('INVOKEAI_ENV_FILE="/opt/invokeai/invokeai.env"', self.installer)
        self.assertIn('INVOKEAI_ENV_FILE="/opt/invokeai/invokeai.env"', self.ct)
        self.assertIn(
            "Existing ${INVOKEAI_ENV_FILE} preserved; values not regenerated",
            self.installer,
        )
        self.assertIn('chmod 600 "$INVOKEAI_ENV_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn('INVOKEAI_VAR_DIR="/opt/invokeai/var/invokeai"', self.installer)
        self.assertIn('INVOKEAI_ROOT_DIR="${INVOKEAI_VAR_DIR}/data"', self.installer)
        self.assertIn("printf 'INVOKEAI_VAR=%s\\n'", self.installer)
        self.assertIn("printf 'INVOKEAI_TORCH_BACKEND=%s\\n'", self.installer)
        # No fake application secrets are invented; auth lives in SQLite and
        # the operator creates the admin in the first-run UI.
        self.assertNotIn("DEFAULT_PASSWORD", self.installer)
        self.assertIn("no generated passwords", self.installer)
        # Setup runs after env seeding and before the service is enabled.
        env_pos = self.installer.index('} >"$INVOKEAI_ENV_FILE"')
        setup_pos = self.installer.index("if ! invokeai_run_setup; then")
        service_pos = self.installer.index(
            "cat <<EOF >/etc/systemd/system/invokeai.service"
        )
        self.assertLess(env_pos, setup_pos)
        self.assertLess(setup_pos, service_pos)
        self.assertIn("EnvironmentFile=${INVOKEAI_ENV_FILE}", self.installer)
        self.assertIn("invokeai-setup --quiet", self.installer)

    def test_standalone_launcher_relocation_checks(self) -> None:
        self.assertIn("invokeai_check_launcher", self.installer)
        self.assertIn("INVOKEAI_ALLOW_ROOT=1", self.installer)
        self.assertIn('INVOKEAI_PACKAGE_SPEC="invokeai==', self.installer)
        self.assertIn(
            "ln -sf /opt/invokeai/current/bin/invokeai /usr/local/bin/invokeai",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/invokeai/current/bin/invokeai-web /usr/local/bin/invokeai-web",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/invokeai/current/bin/invokeai-setup /usr/local/bin/invokeai-setup",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/invokeai-web", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_version_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/v1/app/version", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("invokeai_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--proto '=http'", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("invokeai_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("invokeai_rollback_and_probe"), 4)
        # Rollback relinks, re-runs setup, restarts and probes.
        rollback = _extract_function(self.ct, "invokeai_rollback_and_probe")
        self.assertIn("tap_pkg_rollback invokeai", rollback)
        self.assertIn("invokeai_run_setup", rollback)
        self.assertIn("systemctl restart invokeai", rollback)
        self.assertIn("invokeai_wait_for_health", rollback)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "invokeai")
        self.assertEqual(self.meta["name"], "InvokeAI")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18122)
        self.assertEqual(self.meta["config_path"], "/opt/invokeai/invokeai.env")
        self.assertEqual(
            self.meta["documentation"], "https://github.com/invoke-ai/InvokeAI"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/invokeai.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 8192)
        self.assertEqual(resources["hdd"], 40)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("first run", notes.lower())
        self.assertIn("Set up Invoke", notes)
        self.assertIn("127.0.0.1:18122", notes)
        self.assertIn("TLS", notes)
        self.assertIn("SQLite", notes)
        self.assertIn("ROCm 10", notes)
        self.assertIn("7.0.0", notes)
        self.assertIn("Apache-2.0", notes)

    def test_installer_has_required_install_deps(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "ca-certificates",
            "curl",
            "jq",
            "libgl1",
            "libglib2.0-0",
            "libglx-mesa0",
            "libgomp1",
            "openssl",
            "zstd",
        ):
            self.assertIn(pkg, deps)
        self.assertIn('msg_ok "Created Service"', self.installer)
        self.assertIn("systemctl enable -q invokeai", self.installer)
        self.assertIn("systemctl restart invokeai", self.installer)


if __name__ == "__main__":
    unittest.main()
