import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "proxmenux.sh"
INSTALL_PATH = REPO_ROOT / "install" / "proxmenux-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "proxmenux.json"
ZTNET_PATH = REPO_ROOT / "ct" / "ztnet.sh"


def _source_installer_cmd(body: str) -> list[str]:
    stub = (
        "color() { :; }; verb_ip6() { :; }; catch_errors() { :; }; "
        "setting_up_container() { :; }; network_check() { :; }; update_os() { :; }; "
        "msg_info() { :; }; msg_ok() { :; }; msg_error() { echo \"$*\" >&2; }; "
        "setup_nodejs() { :; }; setup_uv() { :; }; fetch_and_deploy_gh_release() { :; }; "
        "motd_ssh() { :; }; customize() { :; }; cleanup_lxc() { :; }"
    )
    script = (
        f"FUNCTIONS_FILE_PATH={json.dumps(stub)}\n"
        f"source {json.dumps(str(INSTALL_PATH))}\n"
        "set -euo pipefail\n"
        'reject() { if "$@"; then echo "expected failure: $*" >&2; exit 1; fi; }\n'
        f"{body}\n"
    )
    return ["bash", "-c", script]


class ProxMenuxInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.ztnet = ZTNET_PATH.read_text(encoding="utf-8")

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "proxmenux")
        self.assertEqual(self.meta["name"], "ProxMenux")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18111)
        self.assertEqual(self.meta["config_path"], "/opt/proxmenux/proxmenux.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/proxmenux.sh")
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    def test_ct_header_pins_and_defaults(self) -> None:
        self.assertEqual(self.ct.splitlines()[:3], self.ztnet.splitlines()[:3])
        self.assertIn('NSAPP="proxmenux"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('export var_proxmenux_host="${var_proxmenux_host:-127.0.0.1}"', self.ct)
        self.assertIn('export var_proxmenux_port="${var_proxmenux_port:-18111}"', self.ct)
        self.assertNotIn("wait -n", self.ct)
        self.assertNotIn("${IP}:${", self.ct)
        self.assertNotIn("http://${IP}", self.ct)

    def test_no_tap_pkg_or_homebrew_tap_references(self) -> None:
        combined = "\n".join([self.ct, self.install, json.dumps(self.meta)])
        for forbidden in ("tap-pkg", "tap_pkg_", "homebrew-tap"):
            self.assertNotIn(forbidden, combined)

    def test_native_installer_structure_and_security(self) -> None:
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.install)
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.install)
        self.assertIn('fetch_and_deploy_gh_release "proxmenux" "MacRimi/ProxMenux" "tarball"', self.install)
        self.assertIn("UMask=0077", self.install)
        self.assertIn("EnvironmentFile=${PROXMENUX_ENV_FILE}", self.install)
        self.assertIn("ExecStart=${PROXMENUX_BIN} monitor", self.install)
        self.assertIn("chmod 0600", self.install)
        self.assertIn("--max-time 5", self.install)

    def test_ct_updater_stages_before_stop_and_rolls_back(self) -> None:
        update_section = self.ct.split("function update_script()", 1)[1]
        dl_idx = update_section.index("tar -xzf")
        stop_idx = update_section.index("systemctl stop proxmenux")
        probe_idx = update_section.index('if ! _pmx_wait_health "$monitor_host" "$monitor_port"')
        ver_idx = update_section.index('>"$version_file"')
        self.assertLess(dl_idx, stop_idx)
        self.assertLess(stop_idx, probe_idx)
        self.assertLess(probe_idx, ver_idx)
        self.assertIn("rolling back", update_section)
        self.assertIn("_pmx_service_identity", update_section)
        self.assertIn("mv \"${backup_dir}/${dir_name}\" \"${app_root}/${dir_name}\"", update_section)
        self.assertIn("Backup retained at ${backup_dir}", update_section)

    def test_host_port_and_probe_host_helpers(self) -> None:
        proc = subprocess.run(
            _source_installer_cmd(
                """
                proxmenux_host_valid "127.0.0.1"
                reject proxmenux_host_valid ""
                reject proxmenux_host_valid "127.0.0.1 bad"
                proxmenux_port_valid "18111"
                reject proxmenux_port_valid "0"
                reject proxmenux_port_valid "70000"
                reject proxmenux_port_valid "abc"
                [[ "$(proxmenux_probe_host '0.0.0.0')" == "127.0.0.1" ]]
                [[ "$(proxmenux_probe_host '::')" == "127.0.0.1" ]]
                [[ "$(proxmenux_probe_host '::1')" == "[::1]" ]]
                [[ "$(proxmenux_probe_host '[::1]')" == "[::1]" ]]
                [[ "$(proxmenux_probe_host '10.0.0.5')" == "10.0.0.5" ]]
                """
            ),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)

    def test_write_and_parse_env_file_mode_0600(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            env_path = Path(td) / "proxmenux.env"
            proc = subprocess.run(
                _source_installer_cmd(
                    f"""
                    proxmenux_write_env_file {json.dumps(str(env_path))} "127.0.0.1" "19222" "deadbeef1234" "/opt/proxmenux/var/proxmenux" "/opt/proxmenux/proxmenux-app"
                    [[ "$(proxmenux_config_host {json.dumps(str(env_path))})" == "127.0.0.1" ]]
                    [[ "$(proxmenux_config_port {json.dumps(str(env_path))})" == "19222" ]]
                    [[ "$(proxmenux_env_value PROXMENUX_MONITOR_SETUP_CODE {json.dumps(str(env_path))})" == "deadbeef1234" ]]
                    """
                ),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            self.assertEqual(stat.S_IMODE(env_path.stat().st_mode), 0o600)

    def test_health_once_requires_marker_and_bounded_curl(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bin_dir = Path(td) / "bin"
            bin_dir.mkdir()
            log_file = Path(td) / "curl.log"
            curl_stub = bin_dir / "curl"
            curl_stub.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" >> {json.dumps(str(log_file))}\n"
                "echo '<html><head><title>ProxMenux Monitor</title></head></html>'\n",
                encoding="utf-8",
            )
            curl_stub.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"

            proc = subprocess.run(
                _source_installer_cmd("proxmenux_health_once 127.0.0.1 18111"),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            args = log_file.read_text(encoding="utf-8")
            self.assertIn("--max-time 5", args)
            self.assertIn("http://127.0.0.1:18111/", args)

            curl_stub.write_text("#!/usr/bin/env bash\necho '<html>Other</html>'\n", encoding="utf-8")
            bad = subprocess.run(
                _source_installer_cmd("proxmenux_health_once 127.0.0.1 18111"),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad.returncode, 0)

    def test_patch_source_rewrites_monitor_port_and_bind(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = Path(td)
            (src / "AppImage" / "lib").mkdir(parents=True)
            (src / "AppImage" / "components").mkdir(parents=True)
            (src / "AppImage" / "scripts").mkdir(parents=True)

            api_cfg = src / "AppImage" / "lib" / "api-config.ts"
            api_cfg.write_text('export const API_PORT = process.env.NEXT_PUBLIC_API_PORT || "8008"\n', encoding="utf-8")
            sec = src / "AppImage" / "components" / "security.tsx"
            sec.write_text('const port = window.location.port || "8008"\n', encoding="utf-8")
            flask = src / "AppImage" / "scripts" / "flask_server.py"
            flask.write_text(
                "import os\nserver = pywsgi.WSGIServer(('::', 8008), app)\napp.run(host='::', port=8008, debug=False)\n",
                encoding="utf-8",
            )

            proc = subprocess.run(
                _source_installer_cmd(f"proxmenux_patch_source {json.dumps(str(src))} 18111"),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            self.assertIn('"18111"', api_cfg.read_text(encoding="utf-8"))
            self.assertIn('"18111"', sec.read_text(encoding="utf-8"))
            flask_text = flask.read_text(encoding="utf-8")
            self.assertIn("PROXMENUX_MONITOR_HOST", flask_text)
            self.assertIn("PROXMENUX_MONITOR_PORT", flask_text)
            self.assertNotIn("('::', 8008)", flask_text)


if __name__ == "__main__":
    unittest.main()
