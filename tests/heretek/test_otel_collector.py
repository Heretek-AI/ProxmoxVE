"""Regression tests for the OpenTelemetry Collector installer (issue #462).

Behavioural: run the extracted ``update_script`` from
``ct/otel-collector.sh`` with stubbed core helpers. The package-binary
update path must (a) refuse to run when no ``otelcol-contrib`` binary is
present, (b) exit 1 without claiming success when the release deploy
fails (the previous binary/config stay in place because apt keeps the
conffiles), and (c) exit 0 on a successful deploy. Static: the catalogue
must pin the contrib distribution, expose no interface port, and document
the unauthenticated-by-default OTLP exposure.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "otel-collector.sh"
INSTALL_SCRIPT = ROOT / "install" / "otel-collector-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "otel-collector.json"


def extract_update_script() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start : end + 3]


STUBS = """
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_error() { echo "ERROR: $*" >> "$LOG"; }
msg_info() { echo "INFO: $*" >> "$LOG"; }
msg_ok() { echo "OK: $*" >> "$LOG"; }
arch_resolve() { echo amd64; }
check_for_gh_release() { echo "CHECK $*" >> "$LOG"; return 0; }
fetch_and_deploy_gh_release() { echo "FETCH $*" >> "$LOG"; return "$FETCH_RC"; }
"""


class OtelCollectorUpdateTests(unittest.TestCase):
    def run_update(self, *, binary_present: bool, fetch_rc: int) -> tuple[int, str]:
        sandbox = Path(tempfile.mkdtemp(prefix="otelcol-test-"))
        self.addCleanup(
            lambda: subprocess.run(["rm", "-rf", str(sandbox)], check=False)
        )
        bindir = sandbox / "bin"
        bindir.mkdir(parents=True)
        if binary_present:
            binary = bindir / "otelcol-contrib"
            binary.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            binary.chmod(0o755)
        log = sandbox / "calls.log"
        log.touch()
        script = sandbox / "update.sh"
        script.write_text(
            STUBS
            + 'APP="OpenTelemetry Collector"\n'
            + f'export PATH="{bindir}:/usr/bin:/bin"\n'
            + f"FETCH_RC={fetch_rc}\nLOG={log!s}\n"
            + extract_update_script()
            + "\nupdate_script\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        # The extracted update_script probes /usr/bin/otelcol-contrib by
        # absolute path; a sandbox copy cannot intercept that, so point the
        # probe at the stub directory copycat-style via PATH is not enough.
        # Instead, when the binary must be "present", rely on the real file
        # being absent on the test host and rewrite the probe path.
        text = script.read_text(encoding="utf-8")
        if binary_present:
            text = text.replace(
                "/usr/bin/otelcol-contrib", str(bindir / "otelcol-contrib")
            )
        script.write_text(text, encoding="utf-8")
        result = subprocess.run(
            ["bash", str(script)], capture_output=True, text=True, env=env, timeout=30
        )
        return result.returncode, log.read_text(encoding="utf-8")

    def test_missing_installation_aborts_without_fetch(self) -> None:
        rc, log = self.run_update(binary_present=False, fetch_rc=0)
        self.assertNotEqual(rc, 0)
        self.assertIn("No OpenTelemetry Collector Installation Found!", log)
        self.assertNotIn("FETCH", log)

    def test_failed_deploy_exits_1_without_claiming_success(self) -> None:
        rc, log = self.run_update(binary_present=True, fetch_rc=252)
        self.assertEqual(rc, 1)
        self.assertIn("FETCH", log)
        self.assertNotIn("Updated successfully!", log)
        self.assertIn("left in place", log)

    def test_successful_deploy_exits_0(self) -> None:
        rc, log = self.run_update(binary_present=True, fetch_rc=0)
        self.assertEqual(rc, 0)
        self.assertIn("Updated successfully!", log)


class OtelCollectorStaticTests(unittest.TestCase):
    def test_first_three_lines_fixed(self) -> None:
        lines = CT_SCRIPT.read_text(encoding="utf-8").splitlines()[:4]
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertIn("Heretek-AI/ProxmoxVE/refs/heads/main", lines[1])
        self.assertIn("core/build.func", lines[2])

    def test_slug_pinned_after_variables(self) -> None:
        # Regression guard (dockur E2E on PR #789): variables() derives
        # var_install from APP by stripping spaces, which resolves to the
        # nonexistent install/opentelemetrycollector-install.sh. The ct
        # script must pin NSAPP/var_install after variables() (albyhub
        # pattern) so core resolves install/otel-collector-install.sh.
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('NSAPP="otel-collector"', text)
        self.assertIn('var_install="${NSAPP}-install"', text)
        self.assertGreater(
            text.index('NSAPP="otel-collector"'), text.index("\nvariables\n")
        )

    def test_install_pins_contrib_deb_and_enables_package_unit(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("open-telemetry/opentelemetry-collector-releases", text)
        self.assertIn("otelcol-contrib_*_linux_$(arch_resolve).deb", text)
        self.assertIn('"v0.167.0"', text)
        self.assertIn("systemctl enable -q --now otelcol-contrib", text)

    def test_catalogue_documents_ports_and_no_interface_port(self) -> None:
        data = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "otel-collector")
        self.assertIsNone(data["interface_port"])
        self.assertEqual(data["config_path"], "/etc/otelcol-contrib/config.yaml")
        description = data["description"]
        self.assertIn("otelcol-contrib", description)
        self.assertIn("4317", description)
        joined = " ".join(note["text"] for note in data["notes"])
        self.assertIn("No authentication or TLS is enabled by default", joined)
        self.assertIn("8888", joined)
        self.assertTrue(
            any(note["type"] == "warning" for note in data["notes"]),
            "catalogue must carry the unauthenticated-exposure warning",
        )

    def test_no_banner_or_machine_paths(self) -> None:
        for path in (CT_SCRIPT, INSTALL_SCRIPT, CATALOG):
            text = path.read_text(encoding="utf-8")
            self.assertIsNone(
                re.search(r"(^|\n)\s*/home/", text), f"machine path in {path}"
            )
            self.assertNotIn("wave12b", text)


if __name__ == "__main__":
    unittest.main()
