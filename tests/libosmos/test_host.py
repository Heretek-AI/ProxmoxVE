"""R1/R4: host bootstrap, preflight, and mocked LXC creation contracts."""

from __future__ import annotations

from support import ContractCase, HOST_SCRIPT, REPO_ROOT


class HostContractTests(ContractCase):
    def install_sandbox(self, *, ctid: str = "901", **fixture) -> None:
        self.host_fixture(**fixture)
        self.storage_fixture(direct=fixture.get("direct", True))
        self.core_fixture(ctid=ctid)
        self.env = self.environment(
            COMMUNITY_SCRIPTS_CORE_DIR=str(self.sandbox / "core"),
            COMMUNITY_SCRIPTS_URL="https://fixture.invalid/core",
            CTID=ctid,
            var_container_storage="fast",
        )

    def run_host(self, **extra):
        self.assertTrue(
            HOST_SCRIPT.is_file(), f"missing production integration: {HOST_SCRIPT}"
        )
        env = dict(self.env)
        env.update({key: value for key, value in extra.items() if value is not None})
        return self.sandbox_run(
            ["/bin/bash", str(HOST_SCRIPT)],
            env=env,
            cwd=self.sandbox,
            timeout=30,
            allow_loopback=True,
        )

    def test_bootstrap_defaults_and_standard_flow(self):
        self.assertTrue(
            HOST_SCRIPT.is_file(), f"missing production integration: {HOST_SCRIPT}"
        )
        source = HOST_SCRIPT.read_text(encoding="utf-8")
        lines = source.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertIn(
            'COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core',
            lines[2],
        )
        self.assertTrue(lines[3].startswith('source "$_cs_boot"'))
        for fragment in (
            'APP="libosmos"',
            'var_tags="${var_tags:-ai;llm;inference;rocm}"',
            'var_cpu="${var_cpu:-8}"',
            'var_ram="${var_ram:-65536}"',
            'var_os="${var_os:-ubuntu}"',
            'var_version="${var_version:-24.04}"',
            'var_unprivileged="${var_unprivileged:-1}"',
            'var_gpu="${var_gpu:-yes}"',
        ):
            self.assertIn(fragment, source)
        self.assertRegex(source, r'var_disk="\$\{var_disk:-[0-9]+\}"')
        positions = [
            source.index(fragment)
            for fragment in (
                'header_info "$APP"',
                "variables\n",
                "color\n",
                "catch_errors\n",
                "function update_script()",
                "\nstart\n",
                "\nbuild_container\n",
                "\ndescription\n",
            )
        ]
        self.assertEqual(positions, sorted(positions))
        self.assertNotIn(str(REPO_ROOT / "review" / "libosmos"), source)
        self.assertNotIn("/home/john/", source)

    def test_missing_pveversion_refuses_before_any_mutation(self):
        self.install_sandbox(pveversion=False)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertRegex(result.output().lower(), r"(pveversion|proxmox)")

    def test_non_amd64_host_refuses_before_any_mutation(self):
        self.install_sandbox(architecture="arm64")
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertRegex(result.output().lower(), r"(amd64|architect)")

    def test_missing_gfx1151_refuses_before_any_mutation(self):
        self.install_sandbox(gpu=False)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertIn("1002:1586", result.output())

    def test_duplicate_gfx1151_refuses_before_any_mutation(self):
        self.install_sandbox(extra_gfx1151=True)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertIn("1002:1586", result.output())

    def test_additional_amd_drm_node_refuses_before_any_mutation(self):
        self.install_sandbox(extra_amd_drm=True)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertRegex(result.output().lower(), r"(amd|drm|render)")

    def test_missing_kfd_refuses_before_any_mutation(self):
        self.install_sandbox(kfd=False)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertIn("kfd", result.output().lower())

    def test_missing_amd_render_node_refuses_before_any_mutation(self):
        self.install_sandbox(render=False)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertRegex(result.output().lower(), r"(renderd|render node|/dev/dri)")

    def test_insufficient_rootfs_capacity_refuses_before_any_mutation(self):
        self.install_sandbox(free_gib=32)
        result = self.run_host(LIBOSMOS_PACK="osmos70b")
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertRegex(result.output().lower(), r"(capacity|space|disk|storage)")

    def assert_unsupported_storage(self, storage_type: str) -> None:
        self.install_sandbox(storage_type=storage_type, direct=False)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertIn("O_DIRECT", result.output())
        self.assertFalse(
            any(
                call["command"] == "python3"
                and any("O_DIRECT" in argument for argument in call["argv"])
                for call in self.events()
            ),
            "unsupported storage must be refused before an O_DIRECT probe",
        )
        self.assertFalse(
            any(
                "path" in argument
                for call in self.calls("pvesm")
                for argument in call["argv"]
            )
        )

    def test_network_storage_refuses_before_odirect_or_mutation(self):
        self.assert_unsupported_storage("nfs")

    def test_lvmthin_storage_refuses_before_odirect_or_mutation(self):
        self.assert_unsupported_storage("lvmthin")

    def test_zfs_storage_refuses_before_odirect_or_mutation(self):
        self.assert_unsupported_storage("zfs")

    def test_dir_storage_is_parsed_and_probed_with_odirect(self):
        self.install_sandbox(storage_type="dir")
        result = self.run_host()
        self.assertEqual(result.returncode, 0, result.output())
        self.assertTrue((self.sandbox / "container" / "created").exists())
        self.assertTrue(self.calls("pvesm"))
        self.assertFalse(
            any(
                "path" in argument
                for call in self.calls("pvesm")
                for argument in call["argv"]
            )
        )
        probes = [
            call
            for call in self.calls("python3")
            if any("O_DIRECT" in argument for argument in call["argv"])
        ]
        self.assertTrue(probes, "dir storage was not probed with O_DIRECT")
        self.assertTrue(
            any(
                str(self.sandbox / "host" / "storage") in " ".join(call["argv"])
                for call in probes
            ),
            probes,
        )

    def test_dir_storage_without_odirect_refuses_before_creation(self):
        self.install_sandbox(storage_type="dir", direct=False)
        result = self.run_host()
        self.assertRefusedBeforeMutation(result, result.output())
        self.assertIn("O_DIRECT", result.output())
        self.assertTrue(
            any(
                call["command"] == "python3"
                and any("O_DIRECT" in argument for argument in call["argv"])
                for call in self.events()
            )
        )

    def test_btrfs_storage_is_parsed_and_probed_with_odirect(self):
        self.install_sandbox(storage_type="btrfs")
        result = self.run_host()
        self.assertEqual(result.returncode, 0, result.output())
        self.assertTrue((self.sandbox / "container" / "created").exists())
        self.assertTrue(
            any(
                call["command"] == "python3"
                and any("O_DIRECT" in argument for argument in call["argv"])
                for call in self.events()
            )
        )
        self.assertFalse(
            any(
                "path" in argument
                for call in self.calls("pvesm")
                for argument in call["argv"]
            )
        )

    def test_mocked_creation_reaches_core_with_resource_gpu_and_os_defaults(self):
        self.install_sandbox()
        result = self.run_host()
        self.assertEqual(result.returncode, 0, result.output())
        self.assertTrue((self.sandbox / "container" / "created").exists())
        exports = (self.sandbox / "handoff" / "build.env").read_text(encoding="utf-8")
        for fragment in (
            "CTID=901",
            "var_cpu=8",
            "var_ram=65536",
            "var_unprivileged=1",
            "var_gpu=yes",
            "var_os=ubuntu",
            "var_version=24.04",
            "var_container_storage=fast",
            "APP=libosmos",
        ):
            self.assertIn(fragment, exports)
        self.assertNotIn("sentinel", exports)
        calls = self.calls("pct")
        self.assertTrue(
            any(call["argv"][:2] == ["exec", "901"] for call in calls), calls
        )
        forbidden = {
            "pvesh",
            "lxc-attach",
            "apt",
            "apt-get",
            "systemctl",
            "curl",
            "wget",
        }
        self.assertEqual(forbidden.intersection(self.command_names()), set())

    def test_runtime_build_env_serializes_overrides_instead_of_sentinels(self):
        self.install_sandbox(ctid="902")
        result = self.run_host(
            CTID="902",
            var_cpu="12",
            var_ram="32768",
            var_disk="128",
        )
        self.assertEqual(result.returncode, 0, result.output())
        exports = (self.sandbox / "handoff" / "build.env").read_text(encoding="utf-8")
        for fragment in (
            "CTID=902",
            "APP=libosmos",
            "var_cpu=12",
            "var_ram=32768",
            "var_disk=128",
        ):
            self.assertIn(fragment, exports)
        self.assertNotIn("sentinel", exports)
        self.assertTrue(
            any(call["argv"][:2] == ["exec", "902"] for call in self.calls("pct"))
        )

    def test_create_contract_covers_real_core_pct_argument_names(self):
        """Guards the documented core translation without running its network bootstrap."""
        self.assertTrue(
            HOST_SCRIPT.is_file(), f"missing production integration: {HOST_SCRIPT}"
        )
        core = (REPO_ROOT / "misc" / "build.func").read_text(encoding="utf-8")
        for fragment in (
            "-hostname $HN",
            "-cores $CORE_COUNT",
            "-memory $RAM_SIZE",
            "-unprivileged $CT_TYPE",
            'export PCT_OSTYPE="$var_os"',
            'export PCT_OSVERSION="$var_version"',
            'export PCT_DISK_SIZE="$DISK_SIZE"',
            'export ENABLE_GPU="$ENABLE_GPU"',
            "dev${dev_index}: ${dev},gid=44",
        ):
            self.assertIn(fragment, core)
        self.assertIn("build_container()", self.core_source())

    @staticmethod
    def core_source() -> str:
        return (REPO_ROOT / "misc" / "build.func").read_text(encoding="utf-8")
