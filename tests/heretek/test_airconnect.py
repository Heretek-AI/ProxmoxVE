#!/usr/bin/env python3
"""Regression tests for the AirConnect LXC installer (issue #552).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` derives the airconnect slug/install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install airconnect`` with a pin variable (default 1.12.7,
    the formula-pinned version) and the per-package airconnect-latest
    release base, failing closed until the artifact is published,
  * the updater uses ``tap_pkg_update airconnect`` with a conditional
    rollback (only when current changed) and a bounded process probe,
  * optional upstream bind/port overrides are validated (interface or
    IPv4 bind, UPnP port above 49152 only with a bind),
  * editable airupnp/aircast XML configs live outside the versioned keg
    at /opt/airconnect, are seeded from the packaged samples only when
    absent (mode 0600), and preserve existing operator files untouched,
  * both supervised systemd units (airupnp/aircast) are created and
    gated on a bounded 120-second PID-stability process probe (there is
    no management HTTP endpoint; tap port 18108 is reserved only),
  * catalog metadata documents the no-UI/LAN/multicast contract, the
    preserved configs, the pin limitation and MIT/third-party licensing.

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
INSTALLER = REPO_ROOT / "install" / "airconnect-install.sh"
CT = REPO_ROOT / "ct" / "airconnect.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "airconnect.json"

MESSAGE_STUBS = "msg_info() { :; }\nmsg_ok() { :; }\nmsg_error() { :; }\n"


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


class AirConnectInstallerTests(unittest.TestCase):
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

    # --- behavioral: bind / port validators --------------------------

    def test_bind_validation(self) -> None:
        fn = _extract_function(self.installer, "airconnect_bind_valid")
        valid = [
            "",
            "127.0.0.1",
            "192.168.31.10",
            "lo",
            "eth0",
            "br-lan.10",
            "a" * 15,
        ]
        invalid = [
            "0.0.0.0",
            "256.0.0.1",
            "999.0.0.1",
            "127.0.0.1/32",
            "1.2.3",
            "1.2.3.4.5",
            "eth0:49153",
            "host name",
            "-eth0",
            "a" * 16,
            "https://x",
            "iface/0",
        ]
        script = fn + (
            "\nwhile IFS= read -r b; do\n"
            '  if airconnect_bind_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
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
        for bind in valid:
            self.assertIn(f"OK {bind}", lines)
        for bind in invalid:
            self.assertIn(f"BAD {bind}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "airconnect_port_valid")
        valid = ["", "1", "49153", "65535"]
        invalid = ["0", "-1", "65536", "99999", "abc", "49152x", " 49153"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if airconnect_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_upnp_port_requires_bind_and_is_above_default(self) -> None:
        self.assertIn('if [[ -n "$AIRCONNECT_UPNP_PORT" ]]; then', self.installer)
        self.assertIn("requires AIRCONNECT_BIND", self.installer)
        self.assertIn("if ((AIRCONNECT_UPNP_PORT <= 49152)); then", self.installer)
        self.assertIn(
            'AIRCONNECT_AIRUPNP_EXEC_ARGS="-b ${AIRCONNECT_BIND}:${AIRCONNECT_UPNP_PORT} ${AIRCONNECT_AIRUPNP_EXEC_ARGS}"',
            self.installer,
        )

    # --- behavioral: config seeding ----------------------------------

    def _run_seed(
        self, *, sample_text: str | None, dest_text: str | None, dest_mode: int = 0o644
    ) -> tuple[subprocess.CompletedProcess, Path, Path]:
        tmpdir = tempfile.mkdtemp(prefix="airconnect-seed-")
        self.addCleanup(lambda: shutil.rmtree(tmpdir, ignore_errors=True))
        root = Path(tmpdir)
        sample = root / "sample" / "airupnp.xml"
        dest = root / "opt" / "airconnect" / "airupnp.xml"
        if sample_text is not None:
            sample.parent.mkdir(parents=True, exist_ok=True)
            sample.write_text(sample_text, encoding="utf-8")
        if dest_text is not None:
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(dest_text, encoding="utf-8")
            dest.chmod(dest_mode)
        fn = _extract_function(self.installer, "airconnect_seed_config")
        script = (
            MESSAGE_STUBS + fn + "\n" + f'airconnect_seed_config "{sample}" "{dest}"\n'
        )
        return self.run_bash(script), sample, dest

    def test_seed_new_config_from_sample_mode_0600(self) -> None:
        sample_text = '<airupnp id="airupnp"><common id="common"><enabled>1</enabled></common></airupnp>\n'
        proc, _sample, dest = self._run_seed(sample_text=sample_text, dest_text=None)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(dest.is_file())
        self.assertEqual(dest.read_text(encoding="utf-8"), sample_text)
        self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o600)

    def test_seed_preserves_existing_config_content_and_mode(self) -> None:
        operator = '<airupnp id="airupnp"><device name="Living Room"/></airupnp>\n'
        proc, sample, dest = self._run_seed(
            sample_text="<airupnp />\n",
            dest_text=operator,
            dest_mode=0o640,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(dest.read_text(encoding="utf-8"), operator)
        self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o640)
        self.assertEqual(sample.read_text(encoding="utf-8"), "<airupnp />\n")

    def test_seed_fails_closed_when_sample_missing(self) -> None:
        proc, _sample, dest = self._run_seed(sample_text=None, dest_text=None)
        self.assertNotEqual(proc.returncode, 0)
        self.assertFalse(dest.exists())

    # --- behavioral: bounded process probe ---------------------------

    def test_process_probe_requires_stable_pids_across_two_polls(self) -> None:
        fn = _extract_function(self.installer, "airconnect_wait_for_running")
        tmpdir = tempfile.mkdtemp(prefix="airconnect-probe-")
        self.addCleanup(lambda: shutil.rmtree(tmpdir, ignore_errors=True))
        marker = Path(tmpdir) / "calls"
        script = f"""set -euo pipefail
{fn}
sleep() {{ :; }}
airconnect_service_pid() {{
  local unit="$1"
  printf '%s\\n' "$unit" >>"{marker}"
  if [[ "$unit" == "airupnp" ]]; then printf '101\\n'; else printf '202\\n'; fi
}}
airconnect_wait_for_running
"""
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        calls = marker.read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls, ["airupnp", "aircast", "airupnp", "aircast"])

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
        self.assertIn('APP="AirConnect"', self.ct)
        self.assertIn('NSAPP="airconnect"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(self.ct.index("variables"), self.ct.index('NSAPP="airconnect"'))
        self.assertIn("export var_airconnect_bind=", self.ct)
        self.assertIn("export var_airconnect_upnp_port=", self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("wait -n", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("/Users/", text, name)
            self.assertNotIn("file:///", text, name)

    def test_install_wrapper_header_contract(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    # --- structural: tap install + config ----------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'AIRCONNECT_VERSION="${AIRCONNECT_VERSION:-1.12.7}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install airconnect "$AIRCONNECT_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("airconnect-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=airconnect", self.installer)
        self.assertIn("TAP_RELEASE_BASE", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)

    def test_config_paths_stable_outside_keg_and_samples_checked(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn('AIRCONNECT_CONFIG_DIR="/opt/airconnect"', text, name)
            self.assertIn(
                'AIRCONNECT_AIRUPNP_CONFIG="${AIRCONNECT_CONFIG_DIR}/airupnp.xml"',
                text,
                name,
            )
            self.assertIn(
                'AIRCONNECT_AIRCAST_CONFIG="${AIRCONNECT_CONFIG_DIR}/aircast.xml"',
                text,
                name,
            )
        self.assertIn(
            'AIRCONNECT_SAMPLE_DIR="/opt/airconnect/current/share/airconnect"',
            self.installer,
        )
        self.assertIn(
            'airconnect_seed_config "${AIRCONNECT_SAMPLE_DIR}/airupnp.xml" "$AIRCONNECT_AIRUPNP_CONFIG"',
            self.installer,
        )
        self.assertIn(
            'airconnect_seed_config "${AIRCONNECT_SAMPLE_DIR}/aircast.xml" "$AIRCONNECT_AIRCAST_CONFIG"',
            self.installer,
        )

    def test_config_seeding_owner_only_and_no_secrets_printed(self) -> None:
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$dest"', self.installer)
        # No msg_* line interpolates a password/secret value: AirConnect
        # needs no credentials at all.
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotRegex(line, r"password|secret|token", line)

    # --- structural: services + probe --------------------------------

    def test_service_wiring(self) -> None:
        self.assertIn(
            'AIRCONNECT_AIRUPNP_EXEC_ARGS="-l 1000:2000 -k -Z -x ${AIRCONNECT_AIRUPNP_CONFIG}"',
            self.installer,
        )
        self.assertIn(
            'AIRCONNECT_AIRCAST_EXEC_ARGS="-k -Z -x ${AIRCONNECT_AIRCAST_CONFIG}"',
            self.installer,
        )
        self.assertIn(
            "ExecStart=/usr/local/bin/airupnp ${AIRCONNECT_AIRUPNP_EXEC_ARGS}",
            self.installer,
        )
        self.assertIn(
            "ExecStart=/usr/local/bin/aircast ${AIRCONNECT_AIRCAST_EXEC_ARGS}",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/airconnect/current/bin/airupnp /usr/local/bin/airupnp",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/airconnect/current/bin/aircast /usr/local/bin/aircast",
            self.installer,
        )
        self.assertIn("systemctl enable -q airupnp aircast", self.installer)
        self.assertIn("systemctl restart airupnp aircast", self.installer)

    def test_bounded_process_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("airconnect_wait_for_running", text, name)
            self.assertIn("deadline=$((SECONDS + 120))", text, name)
            self.assertIn("sleep 3", text, name)
            self.assertIn("systemctl is-active --quiet", text, name)
            self.assertIn('grep -aq "$match" "/proc/${pid}/cmdline"', text, name)
            self.assertIn("18108", text, name)
        self.assertGreaterEqual(self.ct.count("airconnect_wait_for_running"), 3)

    # --- structural: updater + rollback ------------------------------

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertIn("airconnect-latest", self.ct)
        self.assertIn('local version="1.12.7"', self.ct)
        self.assertIn('tap_pkg_update airconnect "$version"', self.ct)
        self.assertIn("releases-shaped", self.ct)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("airconnect_rollback_and_probe", self.ct)
        self.assertIn("tap_pkg_rollback airconnect", self.ct)
        self.assertIn("systemctl restart airupnp aircast", self.ct)
        # No stop before download: update starts with tap_pkg_update and
        # only restarts the services after the package swap.
        update = self.ct.split("function update_script", 1)[1]
        self.assertLess(
            update.index("tap_pkg_update airconnect"),
            update.index("systemctl restart airupnp aircast"),
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "airconnect")
        self.assertEqual(self.meta["name"], "AirConnect")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        # AirConnect has no web UI or fixed management HTTP listener, so interface_port
        # is null (prefetcharr/bind9 convention); the reserved tap port is
        # documented in notes and port_registry.json.
        self.assertIsNone(self.meta["interface_port"])
        self.assertEqual(self.meta["config_path"], "/opt/airconnect/airupnp.xml")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/airconnect.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 512)
        self.assertEqual(resources["hdd"], 4)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for needle in (
            "AirPlay",
            "no web UI",
            "18108",
            "UDP 5353",
            "49152",
            "airupnp.xml",
            "aircast.xml",
            "mode 0600",
            "preserved",
            "tap_pkg_update",
            "1.12.7",
            "airconnect-latest",
            "releases-shaped",
            "MIT",
            "Avahi",
        ):
            self.assertIn(needle, notes)


if __name__ == "__main__":
    unittest.main()
