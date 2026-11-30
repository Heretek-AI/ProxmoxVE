"""R4: loopback service defaults and explicit, warned IPv4 exposure."""

from __future__ import annotations

import json
import socket
import threading
import time
import urllib.request

from support import ContractCase, INSTALL_SCRIPT


class NetworkContractTests(ContractCase):
    def unit(self):
        return (
            self.sandbox
            / "container"
            / "etc"
            / "systemd"
            / "system"
            / "libosmos.service"
        )

    def test_loopback_is_default_and_env_port_match_service(self):
        self.release()
        unit = self.unit().read_text(encoding="utf-8")
        self.assertIn("${LIBOSMOS_BIND}", unit)
        self.assertIn("${LIBOSMOS_PORT}", unit)
        self.assertIn("${LIBOSMOS_PACK}", unit)
        self.assertNotIn("${LIBOSMOS_BIND:-", unit)
        self.assertNotIn("${LIBOSMOS_PORT:-", unit)
        self.assertNotIn("${LIBOSMOS_PACK:-", unit)
        env = (
            self.sandbox / "container" / "opt" / "libosmos" / "libosmos.env"
        ).read_text(encoding="utf-8")
        self.assertIn("LIBOSMOS_BIND=127.0.0.1", env)
        self.assertIn("LIBOSMOS_PORT=8091", env)
        self.assertNotIn("0.0.0.0", unit)
        self.assertTrue(
            INSTALL_SCRIPT.is_file(),
            f"missing production integration: {INSTALL_SCRIPT}",
        )
        source = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('LIBOSMOS_BIND="${LIBOSMOS_BIND:-127.0.0.1}"', source)
        self.assertIn('LIBOSMOS_PORT="${LIBOSMOS_PORT:-8091}"', source)
        self.assertIn("${LIBOSMOS_BIND:-", source)
        self.assertIn("${LIBOSMOS_PORT:-", source)
        self.assertIn("${LIBOSMOS_PACK:-", source)
        prod_env = self.install_fixture()
        prod_result = self.sandbox_run(
            ["/bin/bash", str(INSTALL_SCRIPT)],
            env=prod_env,
            cwd=self.sandbox,
            timeout=45,
        )
        self.assertEqual(prod_result.returncode, 0, prod_result.output())
        prod_unit = self.unit().read_text(encoding="utf-8")
        self.assertIn("${LIBOSMOS_BIND}", prod_unit)
        self.assertIn("${LIBOSMOS_PORT}", prod_unit)
        self.assertIn("${LIBOSMOS_PACK}", prod_unit)
        self.assertNotIn("${LIBOSMOS_BIND:-", prod_unit)
        self.assertNotIn("${LIBOSMOS_PORT:-", prod_unit)
        self.assertNotIn("${LIBOSMOS_PACK:-", prod_unit)
        self.assertNotIn("0.0.0.0", prod_unit)
        prod_env_text = (
            self.sandbox / "container" / "opt" / "libosmos" / "libosmos.env"
        ).read_text(encoding="utf-8")
        self.assertIn("LIBOSMOS_BIND=127.0.0.1", prod_env_text)
        self.assertIn("LIBOSMOS_PORT=8091", prod_env_text)

    def test_loopback_health_and_models_endpoints_are_mocked_not_real_network(self):
        self.release()
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        env = self.environment(MOCK_SERVER_PORT=str(port))
        self.rule("systemctl", contains=["start"], action="start-server", repeat=True)
        driver = self.sandbox / "network-driver.sh"
        driver.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            "systemctl start libosmos.service &\n"
            'wait "$!"\n'
            'while [[ ! -e "$MOCK_SANDBOX/server.stop" ]]; do\n'
            "  /usr/bin/python3 -c 'import time; time.sleep(0.02)'\n"
            "done\n"
            'if [[ -f "$MOCK_SANDBOX/server.pid" ]]; then\n'
            '  kill "$(cat "$MOCK_SANDBOX/server.pid")"\n'
            "fi\n",
            encoding="utf-8",
        )
        driver.chmod(0o755)
        completed = {}

        def run_fixture():
            # Loopback is the one documented exception to network-namespace
            # isolation; all other sandbox runs use --unshare-all.
            completed["result"] = self.sandbox_run(
                ["/bin/bash", str(driver)],
                env=env,
                cwd=self.sandbox,
                timeout=10,
                allow_loopback=True,
            )

        thread = threading.Thread(target=run_fixture, daemon=True)
        thread.start()
        try:
            deadline = time.monotonic() + 3
            while not (self.sandbox / "server.ready").exists():
                if thread.is_alive() and time.monotonic() < deadline:
                    time.sleep(0.02)
                    continue
                detail = completed.get("result")
                self.fail(
                    "mock HTTP fixture failed to start: "
                    + (detail.output() if detail else "timed out")
                )
            server = json.loads(
                (self.sandbox / "server.json").read_text(encoding="utf-8")
            )
            self.assertEqual(server["bind"], "127.0.0.1")
            self.assertEqual(server["port"], port)
            for path in ("/health", "/v1/models"):
                with urllib.request.urlopen(
                    f"http://127.0.0.1:{port}{path}", timeout=2
                ) as response:
                    self.assertEqual(response.status, 200)
                    json.loads(response.read())
        finally:
            (self.sandbox / "server.stop").write_text("stop\n", encoding="utf-8")
            thread.join(timeout=5)
            self.assertFalse(thread.is_alive(), "contained HTTP fixture did not stop")
            result = completed["result"]
            self.assertEqual(result.returncode, 0, result.output())

    def test_explicit_lan_bind_emits_visible_unauthenticated_warning(self):
        self.assertTrue(
            INSTALL_SCRIPT.is_file(),
            f"missing production integration: {INSTALL_SCRIPT}",
        )
        self.release()
        result = self.source(
            INSTALL_SCRIPT,
            functions=(
                "source",
                "color",
                "verb_ip6",
                "catch_errors",
                "setting_up_container",
                "network_check",
                "update_os",
                "msg_info",
                "msg_ok",
                "msg_warn",
                "msg_error",
                "apt_update_safe",
                "motd_ssh",
                "customize",
                "cleanup_lxc",
            ),
            call="libosmos_validate_inputs",
            extra_env={
                "LIBOSMOS_BIND": "192.168.1.25",
                "LIBOSMOS_PORT": "8091",
                "LIBOSMOS_TEST_ALLOW_LAN": "1",
            },
        )
        self.assertEqual(result.returncode, 0, result.output())
        output = result.output().lower()
        self.assertTrue("warning" in output or "warn" in output, result.output())
        self.assertRegex(
            output, r"(no api[- ]key|unauthenticated|without authentication)"
        )
