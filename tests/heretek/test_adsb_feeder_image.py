#!/usr/bin/env python3
"""Regression tests for the ADS-B Feeder Image LXC installer (issue #577).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install adsb-feeder-image`` with a pin variable (default
    3.0.16, the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * CPython 3.12 is provisioned via setup_uv (the packaged Flask/requests/
    cryptography wheels are cp312 builds and the launcher refuses other
    minors) and Docker via setup_docker for upstream's compose feeders,
  * the runtime base is pinned at /opt/adsb, the service env file is
    mode 0600 and never regenerated over an existing file, and
    /opt/adsb/config/.env is seeded from the tap env.sample only when absent,
  * install and update gate on a bounded GET /running probe (HTTP 200 with
    body OK; 302 from the web-auth redirect also proves the UI is live) and
    the update rolls back when restart or probe fails after a swap,
  * host/port validation accepts only loopback/wildcard/IPv4 addresses and
    valid ports.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct script,
and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "adsb-feeder-image-install.sh"
CT = REPO_ROOT / "ct" / "adsb-feeder-image.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "adsb-feeder-image.json"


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


class AdsbFeederImageInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "adsb_feeder_image_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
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
            '  if adsb_feeder_image_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "adsb_feeder_image_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\"; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            '  if adsb_feeder_image_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        valid = ["1", "80", "18103", "65535"]
        invalid = ["0", "65536", "18000abc", "-1", " 18003", ""]
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env file parsing + probe host -------------------

    def _run_env_helpers(self, source: str, content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "adsb_feeder_image_env_value",
                "adsb_feeder_image_env_host",
                "adsb_feeder_image_env_port",
                "adsb_feeder_image_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "adsb-feeder-image.env"
            env_file.write_text(content)
            script = (
                helpers
                + f'\nADSB_FEEDER_IMAGE_ENV_FILE="{env_file}"\n'
                + 'ADSB_FEEDER_IMAGE_HOST="127.0.0.1"\n'
                + 'ADSB_FEEDER_IMAGE_PORT="18103"\n'
                + 'printf "host=%s\\n" "$(adsb_feeder_image_env_host)"\n'
                + 'printf "port=%s\\n" "$(adsb_feeder_image_env_port)"\n'
                + 'printf "probe=%s\\n" "$(adsb_feeder_image_probe_host "$(adsb_feeder_image_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "ADSB_FEEDER_IMAGE_HOST=127.0.0.1\nADSB_FEEDER_IMAGE_PORT=18103\n",
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18103", "probe": "127.0.0.1"},
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(
            self.ct, "ADSB_FEEDER_IMAGE_HOST=0.0.0.0\nADSB_FEEDER_IMAGE_PORT=8080\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "8080")
        out = self._run_env_helpers(
            self.ct,
            "ADSB_FEEDER_IMAGE_HOST=192.168.31.10\nADSB_FEEDER_IMAGE_PORT=18103\n",
        )
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "ADSB_FEEDER_IMAGE_PORT=abc\n",
            "ADSB_FEEDER_IMAGE_PORT=99999\n",
            "ADSB_FEEDER_IMAGE_PORT=0\n",
            "ADSB_FEEDER_IMAGE_HOST=not a host\nADSB_FEEDER_IMAGE_PORT=18103\n",
            "",
        ):
            with self.subTest(content=content):
                for source in (self.installer, self.ct):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18103")
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["probe"], "127.0.0.1")

    # --- behavioral: bounded /running probe --------------------------

    def _run_probe(
        self, source: str, body: str, code: str, wait: bool = True
    ) -> tuple[int, list[str]]:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "adsb_feeder_image_env_value",
                "adsb_feeder_image_env_host",
                "adsb_feeder_image_env_port",
                "adsb_feeder_image_probe_host",
                "adsb_feeder_image_health_once",
                "adsb_feeder_image_wait_for_health",
            )
        )
        if wait:
            probe_call = (
                "if adsb_feeder_image_wait_for_health; then echo HEALTHY; "
                "else echo UNHEALTHY; fi\n"
            )
        else:
            probe_call = (
                'if adsb_feeder_image_health_once "http://127.0.0.1:18103/running"; '
                "then echo HEALTHY; else echo UNHEALTHY; fi\n"
            )
        with tempfile.TemporaryDirectory() as tmp:
            args_file = Path(tmp) / "curl_args"
            script = (
                helpers
                + f'\ncurl_args_file="{args_file}"\n'
                + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                + f" printf '{body}\\n{code}'; }}\n"
                + 'ADSB_FEEDER_IMAGE_ENV_FILE="/nonexistent"\n'
                + 'ADSB_FEEDER_IMAGE_HOST="127.0.0.1"\n'
                + 'ADSB_FEEDER_IMAGE_PORT="18103"\n'
                + probe_call
            )
            result = self.run_bash(script)
            args = args_file.read_text().splitlines() if args_file.exists() else []
        self.assertEqual(result.returncode, 0, result.stderr)
        return (0 if result.stdout.strip() == "HEALTHY" else 1), args

    def test_probe_accepts_ok_and_auth_redirect(self) -> None:
        for source in (self.installer, self.ct):
            for body, code in (("OK", "200"), ("", "302")):
                with self.subTest(body=body, code=code):
                    rc, args = self._run_probe(source, body, code)
                    self.assertEqual(rc, 0)
                    self.assertIn("http://127.0.0.1:18103/running", args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--proto", args)
                    self.assertIn("=http", args)

    def test_probe_rejects_bad_status_or_body(self) -> None:
        for source in (self.installer, self.ct):
            for body, code in (("not ok", "200"), ("OK", "500"), ("", "404")):
                with self.subTest(body=body, code=code):
                    rc, _args = self._run_probe(source, body, code, wait=False)
                    self.assertEqual(rc, 1)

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
        self.assertIn('NSAPP="adsb-feeder-image"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_adsb_feeder_image_host=", self.ct)
        self.assertIn("export var_adsb_feeder_image_port=", self.ct)
        self.assertIn("export var_adsb_feeder_image_version=", self.ct)
        self.assertLess(
            self.ct.index('NSAPP="adsb-feeder-image"'),
            self.ct.index("function update_script()"),
        )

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
        self.assertIn(
            'ADSB_FEEDER_IMAGE_VERSION="${ADSB_FEEDER_IMAGE_VERSION:-${var_adsb_feeder_image_version:-3.0.16}}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install adsb-feeder-image "$ADSB_FEEDER_IMAGE_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("adsb-feeder-image-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=adsb-feeder-image", self.installer)
        self.assertIn(
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
            self.installer,
        )

    def test_docker_and_cpython312_provisioned(self) -> None:
        self.assertIn("setup_docker", self.installer)
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn(
            'ln -sf "$adsb_feeder_image_python_bin" /usr/local/bin/python3.12',
            self.installer,
        )
        self.assertIn('"$adsb_feeder_image_python_minor" != "3.12"', self.installer)
        self.assertIn("usbutils", self.installer)
        # The launcher is checked for relocation and import health before enable.
        self.assertIn("/usr/local/bin/adsb-feeder-image --check", self.installer)
        self.assertIn("not relocated for this host yet", self.installer)

    def test_runtime_base_pinned_and_env_file_mode600(self) -> None:
        self.assertIn(
            'ADSB_FEEDER_IMAGE_ENV_FILE="/opt/adsb-feeder-image/adsb-feeder-image.env"',
            self.installer,
        )
        self.assertIn('ADSB_FEEDER_IMAGE_BASE="/opt/adsb"', self.installer)
        self.assertIn(
            "ADSB_FEEDER_IMAGE_BASE=${ADSB_FEEDER_IMAGE_BASE}", self.installer
        )
        self.assertIn("ADSB_BASE_DIR=${ADSB_FEEDER_IMAGE_BASE}", self.installer)
        self.assertIn('chmod 600 "$ADSB_FEEDER_IMAGE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$ADSB_FEEDER_IMAGE_BASE/config/.env"', self.installer)
        self.assertIn(
            "Existing ${ADSB_FEEDER_IMAGE_ENV_FILE} preserved", self.installer
        )

    def test_config_env_seeded_from_sample_only_when_absent(self) -> None:
        self.assertIn(
            'ADSB_FEEDER_IMAGE_SAMPLE="/opt/adsb-feeder-image/current/share/adsb-feeder-image/env.sample"',
            self.installer,
        )
        self.assertIn(
            'if [[ -s "$ADSB_FEEDER_IMAGE_BASE/config/.env" ]]; then', self.installer
        )
        self.assertIn("not overwritten", self.installer)
        self.assertIn(
            'sed \\\n    -e "s/^AF_WEBPORT=.*/AF_WEBPORT=${ADSB_FEEDER_IMAGE_PORT}/"',
            self.installer,
        )
        self.assertIn(
            'install -m 0600 "$adsb_feeder_image_env_tmp" "$ADSB_FEEDER_IMAGE_BASE/config/.env"',
            self.installer,
        )
        self.assertIn(
            'touch "$ADSB_FEEDER_IMAGE_BASE/app.adsb.feeder.image"', self.installer
        )
        self.assertIn(
            'printf \'%s\\n\' "$ADSB_FEEDER_IMAGE_VERSION" >"$ADSB_FEEDER_IMAGE_BASE/adsb.im.version"',
            self.installer,
        )
        # Existing marker files are preserved across reinstall/update.
        self.assertIn(
            'if [[ ! -f "$ADSB_FEEDER_IMAGE_BASE/adsb.im.previous-version" ]]; then',
            self.installer,
        )
        self.assertIn(
            'if [[ ! -f "$ADSB_FEEDER_IMAGE_BASE/feeder-image.name" ]]; then',
            self.installer,
        )

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${ADSB_FEEDER_IMAGE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/adsb-feeder-image", self.installer)
        self.assertIn(
            "ln -sf /opt/adsb-feeder-image/current/bin/adsb-feeder-image /usr/local/bin/adsb-feeder-image",
            self.installer,
        )
        self.assertIn("WorkingDirectory=/opt/adsb-feeder-image", self.installer)
        self.assertIn("After=network-online.target docker.service", self.installer)
        self.assertIn("systemctl enable -q adsb-feeder-image", self.installer)

    def test_catalog_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "adsb-feeder-image")
        self.assertEqual(self.meta["name"], "ADS-B Feeder Image")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18103)
        self.assertEqual(
            self.meta["config_path"], "/opt/adsb-feeder-image/adsb-feeder-image.env"
        )
        self.assertEqual(
            self.meta["documentation"], "https://github.com/dirkhh/adsb-feeder-image"
        )
        self.assertEqual(self.meta["website"], "https://adsb.im/home")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/adsb-feeder-image.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for token in (
            "no default application credentials",
            "18103",
            "Docker",
            "SDR",
            "3.0.16",
            "releases-shaped",
            "GPL-3.0-only",
        ):
            self.assertIn(token, notes)
        self.assertIn("NOT bundled", self.meta["description"] + notes)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_running_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/running", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("adsb_feeder_image_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--proto '=http'", text, name)

    def test_ct_update_uses_per_package_latest_base(self) -> None:
        self.assertIn("adsb-feeder-image-latest", self.ct)
        self.assertIn(
            'tap_pkg_update adsb-feeder-image 3.0.16 "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback adsb-feeder-image", self.ct)
        self.assertGreaterEqual(self.ct.count("adsb_feeder_image_wait_for_health"), 3)
        self.assertIn("python_minor", self.ct)
        self.assertIn('"$python_minor" != "3.12"', self.ct)

    def test_update_script_present_in_ct_only(self) -> None:
        self.assertIn("function update_script()", self.ct)
        self.assertNotIn("function update_script()", self.installer)


if __name__ == "__main__":
    unittest.main()
