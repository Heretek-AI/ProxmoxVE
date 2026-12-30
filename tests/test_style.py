import unittest
from pathlib import Path

from tests import style

VALID_CT = """#!/usr/bin/env bash
_CS_DEFAULT_URL="https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/main"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

APP="Demo"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if check_for_gh_release "demo" "owner/demo"; then
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "demo" "owner/demo" "tarball"
  fi
  exit
}

start
build_container
description
"""

VALID_INSTALL = """#!/usr/bin/env bash
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y sqlite3
msg_ok "Installed Dependencies"

PYTHON_VERSION="3.12" setup_uv
fetch_and_deploy_gh_release "demo" "owner/demo" "tarball"
$STD uv venv /opt/demo/.venv
$STD uv pip install -p /opt/demo/.venv/bin/python -r /opt/demo/requirements.txt

motd_ssh
customize
cleanup_lxc
"""


class TestStyleRules(unittest.TestCase):
    def test_valid_ct_and_install_pass(self) -> None:
        self.assertEqual(style.check_script_content(Path("ct/demo.sh"), VALID_CT), [])
        self.assertEqual(style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL), [])

    def test_docker_and_podman_fail(self) -> None:
        for tool in ("docker run -d nginx", "podman pull alpine"):
            errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + f"\n{tool}\n")
            self.assertTrue(any("docker/podman" in e for e in errs), f"Expected failure for {tool}")

    def test_pip_install_fails_but_uv_pip_passes(self) -> None:
        self.assertEqual(style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL), [])
        for bad in ("pip install flask", "pip3 install flask", "/opt/app/bin/pip install flask", "python3 -m pip install flask"):
            errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + f"\n{bad}\n")
            self.assertTrue(any("pip install" in e for e in errs), f"Expected failure for {bad}")

    def test_python_venv_fails(self) -> None:
        errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + "\npython3 -m venv /opt/demo/venv\n")
        self.assertTrue(any("venv" in e for e in errs))

    def test_sudo_fails(self) -> None:
        errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + "\nsudo systemctl restart demo\n")
        self.assertTrue(any("sudo" in e for e in errs))

    def test_git_clone_fails(self) -> None:
        errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + "\ngit clone https://github.com/a/b /opt/b\n")
        self.assertTrue(any("git clone" in e for e in errs))

    def test_bare_curl_and_wget_fail_except_boot_line(self) -> None:
        self.assertEqual(style.check_script_content(Path("ct/demo.sh"), VALID_CT), [])
        for bad in ("curl -fsSL https://example.com/a.tar.gz -o /tmp/a.tgz", "wget -q https://example.com/a.deb"):
            errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + f"\n{bad}\n")
            self.assertTrue(any("curl/wget" in e for e in errs), f"Expected failure for {bad}")

    def test_apt_install_without_std_fails(self) -> None:
        errs = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + "\napt install -y nginx\n")
        self.assertTrue(any("$STD" in e for e in errs))

        errs2 = style.check_script_content(Path("install/demo-install.sh"), VALID_INSTALL + "\napt-get install -y nginx\n")
        self.assertTrue(any("$STD" in e for e in errs2))

    def test_custom_function_fails_but_os_dispatch_passes(self) -> None:
        allowed_os = VALID_INSTALL + "\nsetup_deb_based() {\n  $STD apt install -y redis\n}\n"
        self.assertEqual(style.check_script_content(Path("install/demo-install.sh"), allowed_os), [])

        disallowed = VALID_INSTALL + "\ninstall_deps() {\n  $STD apt install -y redis\n}\n"
        errs = style.check_script_content(Path("install/demo-install.sh"), disallowed)
        self.assertTrue(any("disallowed function 'install_deps'" in e for e in errs))

    def test_missing_footer_calls_fail_on_install(self) -> None:
        for required in ("motd_ssh", "customize", "cleanup_lxc"):
            broken = VALID_INSTALL.replace(required, "")
            errs = style.check_script_content(Path("install/demo-install.sh"), broken)
            self.assertTrue(any(required in e for e in errs), f"Expected missing {required} failure")


if __name__ == "__main__":
    unittest.main()
