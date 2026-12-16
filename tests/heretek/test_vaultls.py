#!/usr/bin/env python3
"""Regression tests for the VaulTLS LXC installer (issue #320).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install vaultls`` with a pin variable (default 1.4.1,
    the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published; ``latest`` is
    rejected explicitly,
  * the env file lives at the stable path /opt/vaultls/vaultls.env
    outside the tap keg, is mode 0600, holds the generated
    VAULTLS_API_SECRET and bind settings, is seeded once, and an
    existing env file is preserved without regenerating the secret
    (values are never printed),
  * state lives under /opt/vaultls/var/vaultls (mode 0700) and the
    launcher's embedded nginx path is checked for standalone
    relocation before the service is enabled,
  * install and update gate on a bounded GET /api/server/version probe
    and the update rolls back (conditionally) when restart or the probe
    fails after a swap,
  * host validation accepts only loopback/wildcard/localhost/IPv4 and
    port validation accepts only 1-65535.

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
INSTALLER = REPO_ROOT / "install" / "vaultls-install.sh"
CT = REPO_ROOT / "ct" / "vaultls.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "vaultls.json"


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


class VaultlsInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators ---------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "vaultls_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
        ]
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
            "[::1]",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if vaultls_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "vaultls_port_valid")
        script = (
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if vaultls_port_valid TEST_PORT "$p"; then echo "OK $p";'
                ' else echo "BAD $p"; fi\n'
                "done\n"
            )
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="1\n18063\n65535\n0\n65536\nabc\n\n-1\n18063.5\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18063", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", "", "-1", "18063.5"):
            self.assertIn(f"BAD {port}", lines)
        self.assertIn("ERR", proc.stderr)

    # --- behavioral: env parsing helpers (installer & ct) -------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "vaultls_env_value",
                "vaultls_config_host",
                "vaultls_config_port",
                "vaultls_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "vaultls.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nVAULTLS_ENV_FILE="{env_file}"\n'
                + 'VAULTLS_HOST="127.0.0.1"\n'
                + 'VAULTLS_PORT="18063"\n'
                + 'printf "host=%s\\n" "$(vaultls_config_host)"\n'
                + 'printf "port=%s\\n" "$(vaultls_config_port)"\n'
                + 'printf "probe=%s\\n" "$(vaultls_probe_host "$(vaultls_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_env_values_and_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "VAULTLS_HOST=127.0.0.1\nVAULTLS_PORT=18063\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18063", "probe": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "VAULTLS_HOST=0.0.0.0\nVAULTLS_PORT=18063\n"
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_config_helpers(
                    source, "VAULTLS_HOST=192.168.31.10\nVAULTLS_PORT=18443\n"
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                self.assertEqual(out["port"], "18443")

    def test_config_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "VAULTLS_PORT=abc\n",
                "VAULTLS_PORT=99999\n",
                "VAULTLS_PORT=0\n",
                "VAULTLS_HOST=not a host\nVAULTLS_PORT=18063\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["port"], "18063")
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: env seeding --------------------------------------

    def test_write_env_file_lines_and_mode_600(self) -> None:
        fn = _extract_function(self.installer, "vaultls_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "vaultls.env"
            state_dir = Path(tmp) / "var" / "vaultls"
            script = (
                fn
                + f'\nVAULTLS_ENV_FILE="{env_file}"\n'
                + f'VAULTLS_STATE_DIR="{state_dir}"\n'
                + 'VAULTLS_HOST="127.0.0.1"\n'
                + 'VAULTLS_PORT="18063"\n'
                + 'vaultls_write_env_file "dummy-secret-value"\n'
                + 'cat "$VAULTLS_ENV_FILE"\n'
                + 'stat -c %a "$VAULTLS_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(int(lines[-1], 8), 0o600)
            content = "\n".join(lines[:-1])
            self.assertIn("VAULTLS_API_SECRET=dummy-secret-value", content)
            self.assertIn("VAULTLS_HOST=127.0.0.1", content)
            self.assertIn("VAULTLS_PORT=18063", content)
            self.assertIn("VAULTLS_INSECURE=true", content)
            self.assertIn(f"VAULTLS_VAR={state_dir}", content)
            self.assertNotIn("VAULTLS_INSECURE=false\n", content)

    # --- behavioral: launcher nginx relocation check ------------------

    def test_launcher_nginx_extraction_and_runtime_check(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("vaultls_launcher_nginx", "vaultls_nginx_runtime_ok")
        )
        with tempfile.TemporaryDirectory() as tmp:
            real = Path(tmp) / "libexec" / "vaultls"
            real.parent.mkdir()
            real.write_text(
                "#!/usr/bin/env bash\n"
                'VAULTLS_VERSION="1.4.1"\n'
                'VAULTLS_NGINX="/opt/homebrew/opt/nginx/bin/nginx"\n'
            )
            link = Path(tmp) / "bin" / "vaultls"
            link.parent.mkdir()
            link.symlink_to(real)
            good = Path(tmp) / "nginx"
            good.write_text("#!/usr/bin/env bash\nexit 0\n")
            good.chmod(0o755)
            bin_dir = Path(tmp) / "fakebin"
            bin_dir.mkdir()
            (bin_dir / "nginx").symlink_to(good)
            script = (
                helpers
                + f'\nprintf "path=%s\\n" "$(vaultls_launcher_nginx "{link}")"\n'
                + f'if vaultls_nginx_runtime_ok "/opt/homebrew/opt/nginx/bin/nginx"; then echo "BAD-abs"; else echo "OK-abs"; fi\n'
                + f'if vaultls_nginx_runtime_ok "{good}"; then echo "OK-exe"; else echo "BAD-exe"; fi\n'
                + 'if vaultls_nginx_runtime_ok ""; then echo "BAD-empty"; else echo "OK-empty"; fi\n'
                + 'if PATH="'
                + str(bin_dir)
                + ':/usr/bin:/bin" vaultls_nginx_runtime_ok "nginx"; then echo "OK-name"; else echo "BAD-name"; fi\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("path=/opt/homebrew/opt/nginx/bin/nginx", lines)
        self.assertIn("OK-abs", lines)
        self.assertIn("OK-exe", lines)
        self.assertIn("OK-empty", lines)
        self.assertIn("OK-name", lines)

    # --- behavioral: health probe ------------------------------------

    def test_health_once_checks_status_and_body(self) -> None:
        fn = _extract_function(self.installer, "vaultls_health_once")
        cases = (
            ("1.4.0\\n200\\n", 0),
            ("1.4.0\\n500\\n", 1),
            ("\\n200\\n", 1),
            ("\\n000\\n", 1),
        )
        for payload, expected in cases:
            with self.subTest(payload=payload):
                script = (
                    fn
                    + "\n"
                    + f"curl() {{ printf '{payload}'; }}\n"
                    + 'vaultls_health_once "http://127.0.0.1:18063/api/server/version"\n'
                    + 'echo "rc=$?"\n'
                )
                result = self.run_bash(script)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"rc={expected}", result.stdout)

    def test_wait_for_health_probe_urls_bounded(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18063/api/server/version"),
            ("0.0.0.0", "http://127.0.0.1:18063/api/server/version"),
            ("localhost", "http://127.0.0.1:18063/api/server/version"),
            ("192.168.31.10", "192.168.31.10:18063/api/server/version"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${probe_host}', source, name)
            self.assertNotIn('"http://${host}', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "vaultls_env_value",
                    "vaultls_config_host",
                    "vaultls_config_port",
                    "vaultls_probe_host",
                    "vaultls_health_once",
                    "vaultls_wait_for_health",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "vaultls.env"
                        env_file.write_text(
                            f"VAULTLS_HOST={bind}\nVAULTLS_PORT=18063\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nVAULTLS_ENV_FILE="{env_file}"\n'
                            + 'VAULTLS_HOST="127.0.0.1"\n'
                            + 'VAULTLS_PORT="18063"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf "%s\\n" "$@" >> "$curl_args_file";'
                            + " printf '1.4.0\\n200'; }\n"
                            + "vaultls_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--connect-timeout", args)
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

    def test_ct_pins_nsapp_and_exports_bind_overrides(self) -> None:
        self.assertIn('APP="VaulTLS"', self.ct)
        self.assertIn('NSAPP="vaultls"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_vaultls_host=", self.ct)
        self.assertIn("export var_vaultls_port=", self.ct)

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
        self.assertIn('VAULTLS_VERSION="${VAULTLS_VERSION:-1.4.1}"', self.installer)
        self.assertIn(
            'tap_pkg_install vaultls "$VAULTLS_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("vaultls-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func",
            self.installer,
        )
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=vaultls", self.installer)
        # "latest" is rejected: the per-package manifest is releases-shaped.
        self.assertIn('"$VAULTLS_VERSION" == "latest"', self.installer)
        self.assertIn("releases-shaped", self.installer)

    def test_ct_update_uses_pinned_version_and_per_package_base(self) -> None:
        self.assertIn("vaultls-latest", self.ct)
        self.assertIn('local version="1.4.1"', self.ct)
        self.assertIn(
            'tap_pkg_update vaultls "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("releases-shaped", self.ct)
        self.assertIn("fails closed", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback vaultls", self.ct)
        self.assertGreaterEqual(self.ct.count("vaultls_wait_for_health"), 3)

    def test_dependencies_cover_runtime_and_package_tools(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for package in (
            "ca-certificates",
            "curl",
            "jq",
            "nginx",
            "openssl",
            "python3",
            "zstd",
        ):
            self.assertIn(package, deps)
        self.assertNotIn("postgresql", deps.lower())
        self.assertIn("systemctl disable --now nginx", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -base64 32", self.installer)
        self.assertIn('chmod 600 "$VAULTLS_ENV_FILE"', self.installer)
        self.assertIn('VAULTLS_ENV_FILE="/opt/vaultls/vaultls.env"', self.installer)
        self.assertIn('VAULTLS_ENV_FILE="/opt/vaultls/vaultls.env"', self.ct)
        # Existing env file preserved, API secret never regenerated over it.
        self.assertIn('if [[ -s "$VAULTLS_ENV_FILE" ]]; then', self.installer)
        self.assertIn("VAULTLS_API_SECRET not regenerated", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("vaultls_api_secret", line, line)

    def test_state_dir_and_launcher_nginx_check(self) -> None:
        self.assertIn('VAULTLS_STATE_DIR="/opt/vaultls/var/vaultls"', self.installer)
        self.assertIn('chmod 700 "$VAULTLS_STATE_DIR"', self.installer)
        self.assertIn("VAULTLS_VAR=%s", self.installer)
        self.assertIn("vaultls_launcher_nginx", self.installer)
        self.assertIn("vaultls_nginx_runtime_ok", self.installer)
        self.assertIn("standalone package is not relocated", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${VAULTLS_ENV_FILE}", self.installer)
        self.assertIn(
            "Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/vaultls", self.installer)
        self.assertIn(
            "ln -sf /opt/vaultls/current/bin/vaultls /usr/local/bin/vaultls",
            self.installer,
        )
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("systemctl enable -q vaultls", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_version_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/server/version", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("vaultls_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("if ! tap_pkg_update vaultls", self.ct)
        self.assertIn("if vaultls_wait_for_health; then", self.ct)
        self.assertIn("vaultls_rollback_and_probe", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "vaultls")
        self.assertEqual(self.meta["name"], "VaulTLS")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18063)
        self.assertEqual(self.meta["config_path"], "/opt/vaultls/vaultls.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/vaultls.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 1024)
        self.assertEqual(resources["hdd"], 8)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("first run", notes.lower())
        self.assertIn("no default application credentials", notes.lower())
        self.assertIn("VAULTLS_API_SECRET", notes)
        self.assertIn("/opt/vaultls/vaultls.env", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("mode 0700", notes)
        self.assertIn("VAULTLS_INSECURE", notes)
        self.assertIn("TLS", notes)
        self.assertIn("18063", notes)
        self.assertIn("1.4.1", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("releases-shaped", notes)
        self.assertIn("fail closed", notes)


if __name__ == "__main__":
    unittest.main()
