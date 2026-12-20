import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "vaultls.sh"
INSTALL_PATH = REPO_ROOT / "install" / "vaultls-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "vaultls.json"
ZTNET_PATH = REPO_ROOT / "ct" / "ztnet.sh"


def _source_installer_cmd(body: str) -> list[str]:
    stub = (
        "color() { :; }; verb_ip6() { :; }; catch_errors() { :; }; "
        "setting_up_container() { :; }; network_check() { :; }; update_os() { :; }; "
        "msg_info() { :; }; msg_ok() { :; }; msg_error() { echo \"$*\" >&2; }; "
        "setup_nodejs() { :; }; setup_rust() { :; }; fetch_and_deploy_gh_release() { :; }; "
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


class VaultlsInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.ztnet = ZTNET_PATH.read_text(encoding="utf-8")

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "vaultls")
        self.assertEqual(self.meta["name"], "VaulTLS")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18063)
        self.assertEqual(self.meta["config_path"], "/opt/vaultls/vaultls.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/vaultls.sh")
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    def test_ct_header_pins_and_defaults(self) -> None:
        self.assertEqual(self.ct.splitlines()[:3], self.ztnet.splitlines()[:3])
        self.assertIn('NSAPP="vaultls"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('export var_vaultls_host="${var_vaultls_host:-127.0.0.1}"', self.ct)
        self.assertIn('export var_vaultls_port="${var_vaultls_port:-18063}"', self.ct)
        self.assertNotIn("wait -n", self.ct)
        self.assertNotIn("${IP}:${", self.ct)
        self.assertNotIn("http://${IP}", self.ct)

    def test_no_tap_pkg_or_homebrew_tap_references(self) -> None:
        combined = "\n".join([self.ct, self.install, json.dumps(self.meta)])
        for forbidden in ("tap-pkg", "tap_pkg_", "homebrew-tap"):
            self.assertNotIn(forbidden, combined)

    def test_native_installer_structure_and_security(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.install)
        self.assertIn('RUST_PROFILE="minimal" RUST_TOOLCHAIN="stable" setup_rust', self.install)
        self.assertIn('fetch_and_deploy_gh_release "vaultls" "7ritn/VaulTLS" "tarball"', self.install)
        self.assertIn("cargo build --release --locked", self.install)
        self.assertIn("UMask=0077", self.install)
        self.assertIn("EnvironmentFile=${VAULTLS_ENV_FILE}", self.install)
        self.assertIn("chmod 0600", self.install)
        self.assertIn("--max-time 5", self.install)
        self.assertIn("systemctl disable --now nginx", self.install)

    def test_ct_updater_stages_before_stop_and_rolls_back(self) -> None:
        update_section = self.ct.split("function update_script()", 1)[1]
        dl_idx = update_section.index("tar -xzf")
        build_idx = update_section.index("cargo build --release --locked")
        stop_idx = update_section.index("systemctl stop vaultls")
        probe_idx = update_section.index('if ! _vtls_wait_health "$bind_host" "$bind_port"')
        ver_idx = update_section.index('>"$version_file"')
        self.assertLess(dl_idx, build_idx)
        self.assertLess(build_idx, stop_idx)
        self.assertLess(stop_idx, probe_idx)
        self.assertLess(probe_idx, ver_idx)
        self.assertIn("rolling back", update_section)
        self.assertIn("_vtls_service_identity", update_section)
        self.assertIn('cp -a "${backup_dir}/frontend" "${app_root}/frontend"', update_section)
        self.assertIn("Backup retained at ${backup_dir}", update_section)

    def test_host_port_and_probe_host_helpers(self) -> None:
        proc = subprocess.run(
            _source_installer_cmd(
                """
                vaultls_host_valid "127.0.0.1"
                vaultls_host_valid "example.com"
                vaultls_host_valid "::"
                vaultls_host_valid "[::1]"
                reject vaultls_host_valid ""
                reject vaultls_host_valid "127.0.0.1 bad"
                reject vaultls_host_valid "127.0.0.1;false"
                reject vaultls_host_valid "example.com;false"
                reject vaultls_host_valid "localhost:18063"
                vaultls_port_valid "18063"
                reject vaultls_port_valid "0"
                reject vaultls_port_valid "70000"
                reject vaultls_port_valid "abc"
                [[ "$(vaultls_probe_host '0.0.0.0')" == "127.0.0.1" ]]
                [[ "$(vaultls_probe_host '')" == "127.0.0.1" ]]
                [[ "$(vaultls_probe_host '::')" == "[::1]" ]]
                [[ "$(vaultls_probe_host '[::]')" == "[::1]" ]]
                [[ "$(vaultls_probe_host '::1')" == "[::1]" ]]
                [[ "$(vaultls_probe_host '[::1]')" == "[::1]" ]]
                [[ "$(vaultls_probe_host '10.0.0.9')" == "10.0.0.9" ]]
                """
            ),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)

    def test_write_and_parse_env_file_mode_0600(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            env_path = Path(td) / "vaultls.env"
            proc = subprocess.run(
                _source_installer_cmd(
                    f"""
                    vaultls_write_env_file {json.dumps(str(env_path))} "127.0.0.1" "18443" "s3cr3t==" "/opt/vaultls/var/vaultls"
                    [[ "$(vaultls_config_host {json.dumps(str(env_path))})" == "127.0.0.1" ]]
                    [[ "$(vaultls_config_port {json.dumps(str(env_path))})" == "18443" ]]
                    [[ "$(vaultls_env_value VAULTLS_API_SECRET {json.dumps(str(env_path))})" == "s3cr3t==" ]]
                    [[ "$(vaultls_env_value ROCKET_ADDRESS {json.dumps(str(env_path))})" == "127.0.0.1" ]]
                    """
                ),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            self.assertEqual(stat.S_IMODE(env_path.stat().st_mode), 0o600)

    def test_env_reader_last_assignment_wins(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            env_path = Path(td) / "vaultls.env"
            env_path.write_text(
                "VAULTLS_PORT=18063\nVAULTLS_PORT=18444\nVAULTLS_HOST=127.0.0.1\n",
                encoding="utf-8",
            )
            proc = subprocess.run(
                _source_installer_cmd(
                    f"""
                    [[ "$(vaultls_env_value VAULTLS_PORT {json.dumps(str(env_path))})" == "18444" ]]
                    [[ "$(vaultls_config_port {json.dumps(str(env_path))})" == "18444" ]]
                    """
                ),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)

    def test_health_probe_ipv6_wildcard_uses_ipv6_loopback(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bin_dir = Path(td) / "bin"
            bin_dir.mkdir()
            log_file = Path(td) / "curl.log"
            curl_stub = bin_dir / "curl"
            curl_stub.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" >> {json.dumps(str(log_file))}\necho '1.4.1'\n",
                encoding="utf-8",
            )
            curl_stub.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            proc = subprocess.run(
                _source_installer_cmd('vaultls_health_once "::" 18063'),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            args = log_file.read_text(encoding="utf-8")
            self.assertIn("http://[::1]:18063/api/server/version", args)

    def test_prepare_mime_types_adds_crl(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mime_path = Path(td) / "mime.types"
            proc = subprocess.run(
                _source_installer_cmd(f"vaultls_prepare_mime_types {json.dumps(str(mime_path))}"),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            self.assertIn("application/pkix-crl", mime_path.read_text(encoding="utf-8"))

    def test_health_once_checks_nonempty_version_with_bounded_curl(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bin_dir = Path(td) / "bin"
            bin_dir.mkdir()
            log_file = Path(td) / "curl.log"
            curl_stub = bin_dir / "curl"
            curl_stub.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" >> {json.dumps(str(log_file))}\necho '1.4.1'\n",
                encoding="utf-8",
            )
            curl_stub.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"

            proc = subprocess.run(
                _source_installer_cmd("vaultls_health_once 127.0.0.1 18063"),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            args = log_file.read_text(encoding="utf-8")
            self.assertIn("--max-time 5", args)
            self.assertIn("http://127.0.0.1:18063/api/server/version", args)

            curl_stub.write_text("#!/usr/bin/env bash\necho '   '\n", encoding="utf-8")
            bad = subprocess.run(
                _source_installer_cmd("vaultls_health_once 127.0.0.1 18063"),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad.returncode, 0)


    def test_env_writer_quotes_secret_for_bash_and_systemd(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            env_path = Path(td) / "vaultls.env"
            secret = 'secret with spaces & "quote" \\ slash'
            proc = subprocess.run(
                _source_installer_cmd(
                    f"""
                    vaultls_write_env_file {json.dumps(str(env_path))} "127.0.0.1" "18443" {json.dumps(secret)} "/opt/vaultls/var/vaultls"
                    [[ "$(vaultls_env_value VAULTLS_API_SECRET {json.dumps(str(env_path))})" == {json.dumps(secret)} ]]
                    """
                ),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            line = next(
                l for l in env_path.read_text(encoding="utf-8").splitlines()
                if l.startswith("VAULTLS_API_SECRET=")
            )
            self.assertTrue(line.startswith('VAULTLS_API_SECRET="'))
            self.assertTrue(line.endswith('"'))

if __name__ == "__main__":
    unittest.main()
