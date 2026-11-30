"""R5: sourceable shell helpers, fixture integrity, and containment self-tests."""

from __future__ import annotations

import json
from pathlib import Path

from support import (
    ContractCase,
    LIBEVT_COMMIT,
    LOCAL_PRIMITIVES,
    PRIVILEGED_NETWORK_COMMANDS,
    atomic_swap,
    release_target,
)


EXPECTED_LOCAL_PRIMITIVES = (
    "bash",
    "sh",
    "env",
    "cp",
    "mkdir",
    "mktemp",
    "flock",
    "realpath",
    "ln",
    "mv",
    "rm",
    "chmod",
    "chown",
    "cmp",
    "install",
    "tee",
    "cat",
    "sed",
    "awk",
    "grep",
    "head",
    "tail",
    "cut",
    "tr",
    "sort",
    "uniq",
    "wc",
    "date",
    "stat",
    "readlink",
    "find",
    "xargs",
    "basename",
    "dirname",
    "nproc",
    "numfmt",
    "true",
    "false",
    "test",
)


class HarnessContractTests(ContractCase):
    def test_sourceable_validation_helper_exists_and_rejects_shell_syntax(self):
        helper = Path(__file__).with_name("helpers.sh")
        self.assertTrue(helper.is_file(), f"missing sourceable helper: {helper}")
        result = self.sandbox_run(
            [
                "/bin/bash",
                "-c",
                'set -euo pipefail; source "$1"; libosmos_test_validate_version "v0.20.1"; if libosmos_test_validate_version "v0.20.1;id"; then exit 99; fi',
                "bash",
                str(helper),
            ],
            cwd=self.sandbox,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.output())

    def test_mock_network_and_privileged_commands_are_denied_without_fixture_rules(
        self,
    ):
        for command in (
            "pct",
            "pvesh",
            "pvesm",
            "lxc-attach",
            "apt",
            "systemctl",
            "curl",
            "wget",
        ):
            with self.subTest(command=command):
                result = self.sandbox_run(
                    [str(self.mock_bin / command), "--fixture-invocation"],
                    cwd=self.sandbox,
                    timeout=10,
                )
                self.assertNotEqual(
                    result.returncode, 0, f"unconfigured {command} escaped the mock"
                )
                self.assertIn("mock refusal", result.stderr)
        self.assertEqual(
            self.command_names(),
            [
                "pct",
                "pvesh",
                "pvesm",
                "lxc-attach",
                "apt",
                "systemctl",
                "curl",
                "wget",
            ],
        )

    def test_every_mock_binary_is_a_symlink_to_local_stub_or_reviewed_primitive(self):
        for path in self.mock_bin.iterdir():
            if path.name.startswith("_"):
                continue
            self.assertTrue(path.is_symlink(), path)
            target = self.mock_bin / path.readlink()
            if path.name in LOCAL_PRIMITIVES:
                self.assertIn(target.parent, {Path("/bin"), Path("/usr/bin")}, path)
                self.assertEqual(target.name, path.name, path)
            else:
                self.assertEqual(target.name, "_libosmos_mock.py", path)

    def test_local_primitive_allowlist_is_exact_and_disjoint_from_dispatcher_commands(
        self,
    ):
        self.assertEqual(LOCAL_PRIMITIVES, EXPECTED_LOCAL_PRIMITIVES)
        self.assertFalse(
            set(LOCAL_PRIMITIVES).intersection(PRIVILEGED_NETWORK_COMMANDS)
        )
        for command in PRIVILEGED_NETWORK_COMMANDS:
            with self.subTest(command=command):
                link = self.mock_bin / command
                self.assertTrue(link.is_symlink(), command)
                self.assertEqual(link.readlink(), Path("_libosmos_mock.py"), command)

    def test_absolute_host_systemctl_and_curl_are_unavailable_inside_sandbox(self):
        for command in ("/usr/bin/systemctl", "/usr/bin/curl"):
            with self.subTest(command=command):
                result = self.sandbox_run(
                    [command, "--fixture-invocation"],
                    cwd=self.sandbox,
                    timeout=10,
                )
                self.assertNotEqual(result.returncode, 0, result.output())
                self.assertIn("No such file", result.output())
        self.assertEqual(self.events(), [])

    def test_default_checksum_check_parses_stdin_and_honors_fixture_results(self):
        archive = self.sandbox / "fixture.tar.gz"
        archive.write_bytes(b"checksum fixture bytes\n")
        import hashlib

        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        result = self.sandbox_run(
            [str(self.mock_bin / "sha256sum"), "--check"],
            input_text=f"{digest}  {archive}\n",
            cwd=self.sandbox,
        )
        self.assertEqual(result.returncode, 0, result.output())
        self.assertIn(f"{archive}: OK", result.stdout)

        pinned = "a" * 64
        (self.sandbox / "pinned-fixture.tar.gz").write_bytes(b"pinned fixture bytes\n")
        env = dict(self.base_env, MOCK_CHECKSUM_RESULTS=json.dumps({pinned: "ok"}))
        result = self.sandbox_run(
            [str(self.mock_bin / "sha256sum"), "--check"],
            env=env,
            input_text=f"{pinned}  pinned-fixture.tar.gz\n",
            cwd=self.sandbox,
        )
        self.assertEqual(result.returncode, 0, result.output())
        self.assertIn("pinned-fixture.tar.gz: OK", result.stdout)

        env = dict(self.base_env, MOCK_CHECKSUM_RESULTS=json.dumps({pinned: "failed"}))
        result = self.sandbox_run(
            [str(self.mock_bin / "sha256sum"), "-c"],
            env=env,
            input_text=f"{pinned}  pinned-fixture.tar.gz\n",
            cwd=self.sandbox,
        )
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertIn("FAILED", result.stdout)

    def test_default_checksum_check_rejects_empty_malformed_and_mismatched_input(self):
        archive = self.sandbox / "mismatch.tar.gz"
        archive.write_bytes(b"not the pinned bytes\n")
        cases = {
            "empty": "",
            "malformed": "this is not a checksum line\n",
            "mismatch": f"{'0' * 64}  {archive}\n",
            "missing": f"{'0' * 64}  {self.sandbox / 'missing.tar.gz'}\n",
        }
        for name, stdin_text in cases.items():
            with self.subTest(case=name):
                result = self.sandbox_run(
                    [str(self.mock_bin / "sha256sum"), "--check"],
                    input_text=stdin_text,
                    cwd=self.sandbox,
                )
                self.assertNotEqual(result.returncode, 0, result.output())
                self.assertTrue(result.stderr, result.output())

    def test_release_target_resolves_relative_and_absolute_links_from_link_parent(self):
        base = self.sandbox / "opt" / "libosmos"
        relative_release = base / "releases" / "v0.20.1"
        relative_release.mkdir(parents=True)
        current = base / "current"
        atomic_swap(current, relative_release)
        self.assertEqual(release_target(current), relative_release)

        absolute_release = self.sandbox / "elsewhere" / "v0.20.2"
        absolute_release.mkdir(parents=True)
        current.unlink()
        current.symlink_to(absolute_release, target_is_directory=True)
        self.assertEqual(release_target(current), absolute_release)

    def test_runtime_build_env_self_test_replaces_sentinel_values(self):
        core = self.core_fixture(ctid="902")
        env = self.environment(
            APP="libosmos",
            CTID="902",
            var_cpu="12",
            var_ram="32768",
            var_disk="128",
            var_os="ubuntu",
            var_version="24.04",
            var_unprivileged="1",
            var_gpu="yes",
            var_container_storage="fast",
        )
        result = self.sandbox_run(
            [
                "/bin/bash",
                "-c",
                'source "$1"; build_container',
                "bash",
                str(core / "build.func"),
            ],
            env=env,
            cwd=self.sandbox,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.output())
        exports = (self.sandbox / "handoff" / "build.env").read_text(encoding="utf-8")
        for fragment in (
            "APP=libosmos",
            "CTID=902",
            "var_cpu=12",
            "var_ram=32768",
            "var_disk=128",
            "var_os=ubuntu",
            "var_version=24.04",
            "var_unprivileged=1",
            "var_gpu=yes",
            "var_container_storage=fast",
        ):
            self.assertIn(fragment, exports)
        self.assertNotIn("sentinel", exports)
        self.assertTrue(
            any(call["argv"][:2] == ["exec", "902"] for call in self.calls("pct"))
        )

    def test_pack_fixture_uses_real_manifest_shape_and_byte_counts(self):
        manifest = self.pack_manifest()
        data = json.loads(manifest.read_text(encoding="utf-8"))
        self.assertEqual(set(data), {"version", "rig", "files", "aliases", "packs"})
        self.assertIn("osmos1.7b", data["packs"])
        pack = data["packs"]["osmos1.7b"]
        self.assertTrue(pack["shards"])
        derived = data["files"][pack["shards"][0]]
        self.assertIn("derive", derived)
        self.assertIsInstance(derived["bytes"], int)
        for invented in ("fetch_bytes", "derived_bytes", "disk_bytes"):
            self.assertNotIn(invented, pack)
            self.assertFalse(
                any(invented in entry for entry in data["files"].values()),
                invented,
            )
        libevt_commit = "32988ad4a8545b8f8b70874173ea80d137cb7252"
        self.assertEqual(libevt_commit, LIBEVT_COMMIT)

    def test_contract_documents_exact_checks_and_seams(self):
        readme = Path(__file__).with_name("README.md")
        self.assertTrue(readme.is_file(), f"missing contract documentation: {readme}")
        text = readme.read_text(encoding="utf-8")
        for fragment in (
            "python3 -B -m py_compile tests/libosmos/*.py",
            "python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v",
            "bash -n tests/libosmos/*.sh",
            "shellcheck --severity=warning --exclude=SC1090 tests/libosmos/*.sh",
            "Bubblewrap",
            "sandbox_run",
            "sha256sum --check",
            "stdin_contains",
            "LOCAL_PRIMITIVES",
            "install_fixture",
            "libosmos_validate_inputs",
            "LIBOSMOS_HOST_ROOT",
            "LIBOSMOS_STORAGE_CFG",
            "LIBOSMOS_CONTAINER_ROOT",
            "LIBOSMOS_INSTALL_FILES",
            "LIBOSMOS_TEST_MODE",
            "LIBOSMOS_TEST_STUB_FUNCTIONS",
            "LIBOSMOS_TEST_PACKS_MANIFEST",
            "LIBOSMOS_TEST_VERSION_PINS",
            "LIBOSMOS_PACK",
            "LIBOSMOS_VERSION",
            "LIBOSMOS_BIND",
            "LIBOSMOS_PORT",
            "LIBOSMOS_CPU",
            "LIBOSMOS_RAM",
            "LIBOSMOS_DISK",
            "LIBOSMOS_CONTAINER_STORAGE",
            "MOCK_CHECKSUM_RESULTS",
            "MOCK_BUILD_TARGET",
            "MOCK_STAGED_SOURCE",
            "MOCK_BUILT_VERSION",
            "EnvironmentFile=/opt/libosmos/libosmos.env",
            "TimeoutStopSec=300",
            "O_DIRECT",
            "libevt",
            "osmos 0.20.1",
            "atomic",
            "flock",
            "rollback",
            "TEST_READY.md",
            "osmos-0.20.1.tar.gz",
        ):
            self.assertIn(fragment, text)
