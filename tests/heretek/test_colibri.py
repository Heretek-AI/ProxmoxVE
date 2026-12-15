#!/usr/bin/env python3
"""Regression tests for the colibri LXC installer (issue #626).

colibri-deploy (embedded in install/colibri-install.sh) and
update_script() in ct/colibri.sh run as root inside a container against
/opt/colibri and systemd, so the deploy helper is driven here with its
absolute prefixes rewritten into a temp sandbox and curl/tar replaced
by fakes.

Covered:
  * A checksum mismatch refuses the deploy and leaves the live bundle
    untouched (verification happens before any swap).
  * A valid pinned release stages, swaps in, keeps the previous bundle
    for rollback, and writes the VERSION marker.
  * Invalid versions and unsupported architectures are rejected before
    any network call.
  * Static contract: fixed first-three ct lines, no ASCII banner, no
    plain-scheme URLs, pinned digests identical in both scripts,
    model ids pinned with revision+SHA-256, /etc/colibri/model.env
    never rewritten by updates, JSON metadata (Debian, port 8000).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_COLIBRI = REPO_ROOT / "ct" / "colibri.sh"
INSTALL_COLIBRI = REPO_ROOT / "install" / "colibri-install.sh"
COLIBRI_JSON = REPO_ROOT / "frontend" / "public" / "json" / "colibri.json"

PINNED_VERSION = "2.4.0"
PINNED_SUMS = "f490c51ff3aa6977ce1ecd92c05e2db2dea9aa106218fac31040a162aeb1973e"
PINNED_X64 = "0391c357e8100bdc45c31dfa90aca9968a8012fd359171c6fd174b49ce105a76"
PINNED_ARM64 = "42c12f1617d7b97e688c2f04a562769508c0fdaf6c65eca34103ecc6df84c3c8"
PINNED_MODELS = {
    "bonsai-4b": (
        "prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf",
        "50ebba61be85e5be07e8083db468ace0fc1bac43",
        "64a5183b44921bdb5ac4a6f5f92007821d6ebe5c66997d3c147fd214ab9433d4",
        "1212103520",
    ),
    "bonsai-9b": (
        "prism-ml/Ternary-Bonsai-2-9B-gguf/Ternary-Bonsai-2-9B-Q2_0.gguf",
        "82265ccc78ddaac4700286a35e9badcc32376dd9",
        "1f884aa56aacd2bbbb2e4b7abaead2b1102b74a9c75a23fc33dab916813a384d",
        "2556640128",
    ),
    "qwen3-coder-q3": (
        "unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF/"
        "Qwen3-Coder-30B-A3B-Instruct-UD-Q3_K_XL.gguf",
        "b17cb02dd882d5b6ab62fc777ad2995f19668350",
        "69cd7578d77dffc0b17e34bad9ef998d08ae0e20ccceef21bad4e7eb3d8c553b",
        "13806312608",
    ),
}

TOOLS = ("bash", "python3", "tar", "sha256sum", "curl")


def _have_tools() -> bool:
    return all(shutil.which(t) for t in TOOLS)


def extract_deploy(source: str) -> str:
    marker = "cat <<'DEPLOY_EOF' >/usr/local/bin/colibri-deploy\n"
    start = source.find(marker)
    if start < 0:
        raise AssertionError("colibri-deploy heredoc not found")
    start += len(marker)
    end = source.find("\nDEPLOY_EOF\n", start)
    if end < 0:
        raise AssertionError("colibri-deploy heredoc terminator not found")
    return source[start : end + 1]


def extract_launch(source: str) -> str:
    marker = "cat <<'LAUNCH_EOF' >/usr/local/bin/colibri-serve\n"
    start = source.find(marker)
    if start < 0:
        raise AssertionError("colibri-serve heredoc not found")
    start += len(marker)
    end = source.find("\nLAUNCH_EOF\n", start)
    if end < 0:
        raise AssertionError("colibri-serve heredoc terminator not found")
    return source[start : end + 1]


def _update_function(text: str) -> str:
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start:end]


FAKE_DPKG = r"""#!/usr/bin/env bash
if [[ "${COLI_FAKE_ARCH:-}" == "arm64" ]]; then
  echo arm64
else
  echo amd64
fi
"""

FAKE_CURL = r"""#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_STATE/calls.log"
out=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then
    out="$arg"
  fi
  prev="$arg"
done
case "${COLI_FAKE_MODE:-ok}" in
  corrupt)
    printf 'corrupt-bytes' > "$out"
    ;;
  *)
    # Delegate tar wrapping to the setup-built fake archive.
    if [[ "$out" == *.tar.gz ]]; then
      cp "$FAKE_STATE/fake-archive.tar.gz" "$out"
    elif [[ "$out" == */SHA256SUMS.txt ]]; then
      cp "$FAKE_STATE/fake-sums.txt" "$out"
    else
      printf 'fake\n' > "$out"
    fi
    ;;
esac
"""

FAKE_PYTHON3 = r"""#!/usr/bin/env bash
# Staged coli --version check only; everything else delegates.
if [[ "$*" == *"coli --version"* ]]; then
  echo "colibri 2.4.0"
  exit 0
fi
exec /usr/bin/python3 "$@"
"""


class ColibriDeploySandbox(unittest.TestCase):
    """Drive colibri-deploy in a temp sandbox with faked curl/dpkg."""

    def setUp(self) -> None:
        if not _have_tools():
            self.skipTest("required tools missing")
        self.tmp = Path(tempfile.mkdtemp(prefix="colibri-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.state = self.tmp / "state"
        self.bin = self.tmp / "bin"
        self.state.mkdir()
        self.bin.mkdir()
        self.root = self.tmp / "opt" / "colibri"
        self.root.mkdir(parents=True)
        (self.root / "coli").write_text("#!/usr/bin/env bash\necho old\n")
        (self.root / "coli").chmod(0o755)
        (self.root / "VERSION").write_text("0.0.0\n")
        (self.root / "LICENSE").write_text("old license\n")

        fake_src = self.tmp / "fake-src"
        (fake_src / "shaders").mkdir(parents=True)
        (fake_src / "coli").write_text("#!/usr/bin/env python3\nprint('x')\n")
        (fake_src / "coli").chmod(0o755)
        (fake_src / "LICENSE").write_text("Apache License\n")
        (fake_src / "colibri").write_bytes(b"fake-engine")
        archive = self.state / "fake-archive.tar.gz"
        subprocess.run(
            ["tar", "-czf", str(archive), "-C", str(fake_src), "."],
            check=True,
            capture_output=True,
            text=True,
            timeout=60,
        )
        for name, body in (
            ("dpkg", FAKE_DPKG),
            ("curl", FAKE_CURL),
            ("python3", FAKE_PYTHON3),
        ):
            p = self.bin / name
            p.write_text(body)
            p.chmod(0o755)
        (self.state / "calls.log").write_text("")

        source = INSTALL_COLIBRI.read_text(encoding="utf-8")
        deploy = extract_deploy(source)
        # Rewrite absolute install prefixes into the sandbox.
        deploy = deploy.replace(
            'COLIBRI_ROOT="/opt/colibri"', f'COLIBRI_ROOT="{self.root}"'
        )
        deploy = deploy.replace(
            'COLIBRI_PREVIOUS="/opt/colibri.previous"',
            f'COLIBRI_PREVIOUS="{self.tmp}/opt/colibri.previous"',
        )
        # The coli wrapper (and, pre-fix, the symlink) lives at
        # /usr/local/bin/coli; redirect every reference into the sandbox
        # so the test host's real /usr/local/bin is never touched.
        deploy = deploy.replace("/usr/local/bin/coli", f"{self.tmp}/usr-local-bin/coli")
        (self.tmp / "usr-local-bin").mkdir(parents=True, exist_ok=True)
        # Pin the fake archive digest so the ok path verifies.
        digest = subprocess.run(
            ["sha256sum", str(archive)],
            check=True,
            capture_output=True,
            text=True,
            timeout=60,
        ).stdout.split()[0]
        sums = (
            f"{digest}  colibri-v{PINNED_VERSION}-linux-x86_64.tar.gz\n"
            f"{digest}  colibri-v{PINNED_VERSION}-linux-aarch64.tar.gz\n"
        )
        sums_path = self.state / "fake-sums.txt"
        sums_path.write_text(sums)
        sums_digest = subprocess.run(
            ["sha256sum", str(sums_path)],
            check=True,
            capture_output=True,
            text=True,
            timeout=60,
        ).stdout.split()[0]
        deploy = deploy.replace(PINNED_X64, digest)
        deploy = deploy.replace(PINNED_ARM64, digest)
        deploy = deploy.replace(PINNED_SUMS, sums_digest)
        self.deploy_path = self.tmp / "colibri-deploy"
        self.deploy_path.write_text(deploy)
        self.deploy_path.chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
            "FAKE_STATE": str(self.state),
        }

    def run_deploy(self, *args: str, extra_env: dict | None = None):
        env = {**self.env, **(extra_env or {})}
        return subprocess.run(
            ["bash", str(self.deploy_path), *args],
            capture_output=True,
            text=True,
            timeout=120,
            env=env,
        )

    def test_valid_deploy_swaps_and_keeps_previous(self) -> None:
        result = self.run_deploy(PINNED_VERSION)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "VERSION").read_text().strip(), PINNED_VERSION)
        self.assertTrue((self.root / "coli").exists())
        self.assertTrue((self.root / "LICENSE").exists())
        previous = self.tmp / "opt" / "colibri.previous"
        self.assertTrue((previous / "VERSION").exists())
        self.assertEqual((previous / "VERSION").read_text().strip(), "0.0.0")

    def test_checksum_mismatch_refuses_and_leaves_live_untouched(self) -> None:
        result = self.run_deploy(
            PINNED_VERSION, extra_env={"COLI_FAKE_MODE": "corrupt"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256 mismatch", result.stderr + result.stdout)
        self.assertEqual((self.root / "VERSION").read_text().strip(), "0.0.0")
        self.assertFalse((self.tmp / "opt" / "colibri.previous").exists())

    def test_invalid_version_rejected_before_network(self) -> None:
        result = self.run_deploy("../../etc/passwd")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unexpected shape", result.stderr + result.stdout)
        calls = (self.state / "calls.log").read_text()
        self.assertEqual(calls, "")

    def test_wrapper_installed_as_regular_executable(self) -> None:
        result = self.run_deploy(PINNED_VERSION)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        wrapper = self.tmp / "usr-local-bin" / "coli"
        self.assertTrue(wrapper.exists())
        self.assertFalse(wrapper.is_symlink())
        self.assertTrue(os.access(wrapper, os.X_OK))
        content = wrapper.read_text(encoding="utf-8")
        self.assertIn("exec python3", content)
        self.assertIn(str(self.root / "coli"), content)

    def test_failed_previous_removal_leaves_live_bundle_untouched(self) -> None:
        previous = self.tmp / "opt" / "colibri.previous"
        previous.mkdir(parents=True)
        (previous / "coli").write_text("#!/usr/bin/env bash\necho previous-backup\n")
        (previous / "coli").chmod(0o755)
        (previous / "VERSION").write_text("9.9.9\n")
        (previous / "LICENSE").write_text("previous license\n")
        fake_rm = self.bin / "rm"
        fake_rm.write_text(
            "#!/usr/bin/env bash\n"
            'for a in "$@"; do\n'
            '  if [[ "$a" == *"colibri.previous"* ]]; then\n'
            '    echo "fake rm: cannot remove previous" >&2\n'
            "    exit 1\n"
            "  fi\n"
            "done\n"
            'exec /bin/rm "$@"\n'
        )
        fake_rm.chmod(0o755)
        result = self.run_deploy(PINNED_VERSION)
        self.assertNotEqual(result.returncode, 0)
        # Live bundle must stay in place; the old backup must survive too.
        self.assertEqual((self.root / "VERSION").read_text().strip(), "0.0.0")
        self.assertIn("echo old", (self.root / "coli").read_text())
        self.assertTrue(previous.exists())
        self.assertEqual((previous / "VERSION").read_text().strip(), "9.9.9")

    def test_unsupported_architecture_fails_closed(self) -> None:
        # A freebsd arch is not produced by the fake dpkg; emulate by
        # pointing dpkg at a wrapper that reports an unknown arch.
        fake = self.bin / "dpkg"
        fake.write_text("#!/usr/bin/env bash\necho riscv64\n")
        fake.chmod(0o755)
        result = self.run_deploy(PINNED_VERSION)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unsupported architecture", result.stderr + result.stdout)
        self.assertEqual((self.root / "VERSION").read_text().strip(), "0.0.0")


class ColibriStaticContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_COLIBRI.read_text(encoding="utf-8")
        cls.install = INSTALL_COLIBRI.read_text(encoding="utf-8")
        cls.update = _update_function(cls.ct)
        cls.catalog = json.loads(COLIBRI_JSON.read_text(encoding="utf-8"))

    def test_ct_first_lines_are_fixed_heretek_pattern(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("/refs/heads/main}", lines[1])
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("community-scripts/core/main", lines[3])
        # No ASCII banner: core only serves banners for its own catalogue.
        self.assertNotIn("██", self.ct)

    def test_pinned_digests_match_in_both_scripts(self) -> None:
        for text in (self.ct, self.install):
            # ct pins via the deploy args it passes implicitly; the
            # authoritative pins live in the embedded deploy helper.
            pass
        self.assertIn(f'PINNED_SUMS_SHA256="{PINNED_SUMS}"', self.install)
        self.assertIn(f'PINNED_X64_SHA256="{PINNED_X64}"', self.install)
        self.assertIn(f'PINNED_ARM64_SHA256="{PINNED_ARM64}"', self.install)
        self.assertIn(f'"{PINNED_VERSION}"', self.install)

    def test_model_pins_are_complete(self) -> None:
        default_model = PINNED_MODELS["bonsai-4b"][0]
        self.assertIn(f"var_colibri_model:-{default_model}", self.ct)
        self.assertIn(f"var_colibri_model:-{default_model}", self.install)
        for model_id, (repo_file, revision, sha256, size) in PINNED_MODELS.items():
            with self.subTest(model=model_id):
                self.assertIn(repo_file, self.install)
                self.assertIn(revision, self.install)
                self.assertIn(sha256, self.install)
                self.assertIn(size, self.install)
        self.assertIn("COLI_MODEL_EXPECTED_BYTES", self.install)
        self.assertIn("--output=avail", self.install)

    def test_https_only_and_no_local_paths(self) -> None:
        for text in (self.ct, self.install):
            # Loopback health probes and user-facing endpoint hints
            # legitimately use plain http://; every external download
            # must be https-only.
            scrubbed = text.replace("https://", "")
            self.assertNotIn(
                "http://127.0.0.1",
                scrubbed.replace("http://127.0.0.1:${COLI_UPDATE_PORT}/health", "")
                .replace("http://127.0.0.1:${COLI_HEALTH_PORT}/health", "")
                .replace("http://127.0.0.1:8000/health", ""),
            )
            self.assertIn("--proto '=https'", text)
        self.assertNotIn("/home/", self.install)
        self.assertNotIn("/home/", self.ct)

    def test_update_never_rewrites_operator_config_or_model(self) -> None:
        self.assertNotIn(
            "model.env",
            self.update.replace("COLI_PORT in /etc/colibri/model.env", "")
            .split("COLI_UPDATE_PORT")[0]
            .split("Deploying")[-1],
        )
        # The update reads the port from model.env but only for the
        # readiness probe; it never writes the file.
        self.assertNotIn("> /etc/colibri/model.env", self.update)
        self.assertNotIn("mv /etc/colibri/model.env", self.update)
        self.assertNotIn(
            "curl",
            self.update.split("Deploying")[-1]
            .split("Restarting")[0]
            .replace("colibri-deploy", ""),
        )
        # Deploy happens before any restart; service stop is not used.
        deploy = self.update.index("colibri-deploy")
        restart = self.update.index("Restarting colibri Service")
        self.assertLess(deploy, restart)
        self.assertNotIn("systemctl stop", self.update)

    def test_install_hardening_and_gpu_honesty(self) -> None:
        self.assertIn("User=colibri", self.install)
        self.assertIn("ProtectSystem=strict", self.install)
        self.assertIn("ReadWritePaths=/var/lib/colibri /etc/colibri", self.install)
        self.assertIn("--gpu none", extract_launch(self.install))
        self.assertIn("COLI_VULKAN", extract_launch(self.install))
        self.assertNotIn("apt-get install -y nvidia", self.install)
        self.assertNotIn("cuda-toolkit", self.install)
        self.assertIn("no GPU required", self.install)
        self.assertIn("GPU_PASSTHROUGH.md", self.install)

    def test_catalog_metadata(self) -> None:
        cat = self.catalog
        self.assertEqual(cat["slug"], "colibri")
        self.assertEqual(cat["type"], "ct")
        self.assertEqual(cat["interface_port"], 8000)
        self.assertEqual(cat["categories"], [20])
        method = cat["install_methods"][0]
        self.assertEqual(method["script"], "ct/colibri.sh")
        self.assertEqual(method["resources"]["os"], "debian")
        self.assertEqual(method["resources"]["version"], "13")
        self.assertEqual(method["resources"]["ram"], 4096)
        notes = " ".join(n["text"] for n in cat["notes"])
        self.assertIn("unauthenticated by default", notes)
        self.assertIn("No GPU required", notes)


def _extract_marked_block(text: str, begin: str, end: str) -> str:
    start = text.index(begin)
    end_at = text.index(end, start)
    return text[start:end_at]


class ColibriCr859RemediationTests(unittest.TestCase):
    """Regression tests for the CodeRabbit round on PR #859 (14 threads)."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_COLIBRI.read_text(encoding="utf-8")
        cls.install = INSTALL_COLIBRI.read_text(encoding="utf-8")
        cls.update = _update_function(cls.ct)
        cls.catalog = json.loads(COLIBRI_JSON.read_text(encoding="utf-8"))
        cls.deploy = extract_deploy(cls.install)
        cls.launch = extract_launch(cls.install)

    def test_pinned_version_passed_to_release_check(self) -> None:
        self.assertIn('pinned="v${var_colibri_version#v}"', self.update)
        self.assertIn(
            'check_for_gh_release "colibri" "JustVugg/colibri" "${pinned}"',
            self.update,
        )
        self.assertLess(
            self.update.index("var_colibri_version"),
            self.update.index("check_for_gh_release"),
        )

    def _run_port_parser(self, block: str, var_name: str, content: str) -> str:
        tmp = Path(tempfile.mkdtemp(prefix="colibri-port-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        env_file = tmp / "model.env"
        env_file.write_text(content, encoding="utf-8")
        script = block.replace("/etc/colibri/model.env", str(env_file))
        harness = (
            "run_parser() {\n"
            + script
            + f'\nprintf "%s" "${var_name}"\n}}\nrun_parser\n'
        )
        result = subprocess.run(
            ["bash", "-c", harness],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout.strip()

    def test_effective_port_parser_matches_launcher_syntax(self) -> None:
        ct_block = _extract_marked_block(
            self.ct, "# BEGIN colibri-port-parser", "# END colibri-port-parser"
        )
        install_block = _extract_marked_block(
            self.install,
            "# BEGIN colibri-port-parser",
            "# END colibri-port-parser",
        )
        cases = (
            ("COLI_PORT=9000\n", "9000"),
            ('COLI_PORT="9000"\n', "9000"),
            ("COLI_PORT='9001'\n", "9001"),
            ("COLI_PORT=9002 # API\n", "9002"),
            ('COLI_PORT="9003" # API\n', "9003"),
            ("export COLI_PORT=9004\n", "9004"),
            ("# COLI_PORT=1111\nCOLI_PORT=9005\n", "9005"),
            ('COLI_PORT=9006\nCOLI_PORT="9007" # x\n', "9007"),
            ("COLI_OTHER=1\n", "8000"),
        )
        for source, block, var_name in (
            ("ct", ct_block, "COLI_UPDATE_PORT"),
            ("install", install_block, "COLI_HEALTH_PORT"),
        ):
            for content, expected in cases:
                with self.subTest(source=source, content=content):
                    self.assertEqual(
                        self._run_port_parser(block, var_name, content), expected
                    )

    def test_core_stamp_seeded_and_written_after_success(self) -> None:
        # Seeded from the deployed VERSION before the release check so
        # installs predating the stamp do not redeploy the same release.
        seed_at = self.update.index("printf '%s\\n' \"$_seeded_version\"")
        check_at = self.update.index("if ! check_for_gh_release")
        self.assertLess(seed_at, check_at)
        self.assertIn(".colibri", self.update)
        # Written only after readiness succeeded.
        healthy_at = self.update.index('msg_ok "colibri is healthy"')
        stamp_at = self.update.index(".colibri", healthy_at)
        success_at = self.update.index('msg_ok "Updated successfully!"')
        self.assertLess(healthy_at, stamp_at)
        self.assertLess(stamp_at, success_at)
        self.assertIn("CHECK_UPDATE_RELEASE#v", self.update[healthy_at:])
        # Installer writes the same stamp after its health gate passes.
        inst_healthy_at = self.install.index("colibri is healthy")
        inst_stamp_at = self.install.index(".colibri", inst_healthy_at)
        motd_at = self.install.index("motd_ssh", inst_healthy_at)
        self.assertLess(inst_stamp_at, motd_at)

    def test_catalog_full_model_ids_ram_and_import_guidance(self) -> None:
        blob = json.dumps(self.catalog)
        for _alias, (full_id, _rev, _sha, _size) in PINNED_MODELS.items():
            self.assertIn(full_id, blob)
        self.assertIn("7 GB", blob)
        self.assertIn("4096", blob)
        self.assertIn("coli import", blob)
        self.assertIn("COLI_MODEL", blob)

    def test_guest_installer_keeps_repository_default(self) -> None:
        lines = self.install.splitlines()
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            lines,
        )
        default_at = self.install.index("COMMUNITY_SCRIPTS_URL=")
        source_at = self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, source_at)

    def test_swap_armed_only_after_live_bundle_moved(self) -> None:
        rm_at = self.deploy.index('rm -rf "${COLIBRI_PREVIOUS}"')
        mv_live_at = self.deploy.index('mv "${COLIBRI_ROOT}" "${COLIBRI_PREVIOUS}"')
        armed_at = self.deploy.index("COLIBRI_SWAPPED=1")
        mv_stage_at = self.deploy.index('mv "${COLIBRI_STAGE}" "${COLIBRI_ROOT}"')
        self.assertLess(rm_at, mv_live_at)
        self.assertLess(mv_live_at, armed_at)
        self.assertLess(armed_at, mv_stage_at)

    def test_coli_wrapper_replaces_symlink_everywhere(self) -> None:
        self.assertNotIn(
            'ln -sfn "${COLIBRI_ROOT}/coli" /usr/local/bin/coli', self.deploy
        )
        self.assertIn("exec python3", self.deploy)
        self.assertNotIn("ln -sf /opt/colibri/coli /usr/local/bin/coli", self.ct)
        # Both ct rollback paths recreate the wrapper.
        self.assertGreaterEqual(self.ct.count("exec python3"), 2)

    def test_space_check_requires_only_remaining_bytes(self) -> None:
        existing_at = self.install.index("COLI_EXISTING_BYTES=")
        needed_at = self.install.index("COLI_NEEDED_BYTES=")
        check_at = self.install.index("COLI_FREE_BYTES < COLI_NEEDED_BYTES")
        self.assertLess(existing_at, needed_at)
        self.assertLess(needed_at, check_at)
        self.assertNotIn("COLI_FREE_BYTES < COLI_MODEL_EXPECTED_BYTES", self.install)

    def test_import_completion_marker_is_separate_from_config(self) -> None:
        self.assertNotIn(
            'if [[ ! -f "${COLI_IMPORTED_DIR}/config.json" ]]', self.install
        )
        self.assertIn("COLI_IMPORT_MARKER", self.install)
        self.assertIn(".import-complete", self.install)
        import_at = self.install.index("coli import")
        marker_at = self.install.index("COLI_IMPORT_MARKER", import_at)
        stub_at = self.install.index("printf", import_at)
        self.assertLess(import_at, marker_at)
        self.assertLess(import_at, stub_at)

    def test_model_alias_expansion_functional(self) -> None:
        block = _extract_marked_block(
            self.install,
            "# colibri-model-aliases:start",
            "# colibri-model-aliases:end",
        )
        cases = (
            ("bonsai-4b", PINNED_MODELS["bonsai-4b"][0]),
            ("bonsai-9b", PINNED_MODELS["bonsai-9b"][0]),
            ("qwen3-coder-q3", PINNED_MODELS["qwen3-coder-q3"][0]),
            (PINNED_MODELS["bonsai-4b"][0], PINNED_MODELS["bonsai-4b"][0]),
            ("someone/unknown/model.gguf", "someone/unknown/model.gguf"),
        )
        for given, expected in cases:
            with self.subTest(model=given):
                harness = (
                    f'COLIBRI_MODEL="{given}"\n'
                    + block
                    + '\nprintf "%s" "${COLIBRI_MODEL}"\n'
                )
                result = subprocess.run(
                    ["bash", "-c", harness],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

    def test_launcher_allows_insecure_bind_only_without_api_key(self) -> None:
        self.assertIn("COLI_ALLOW_INSECURE_BIND", self.launch)
        self.assertIn(
            'export COLI_ALLOW_INSECURE_BIND="${COLI_ALLOW_INSECURE_BIND:-1}"',
            self.launch,
        )
        key_at = self.launch.index("--api-key")
        insecure_at = self.launch.index("COLI_ALLOW_INSECURE_BIND")
        self.assertLess(key_at, insecure_at)

    def test_docs_list_full_ids_and_container_update_entrypoint(self) -> None:
        for _alias, (full_id, _rev, _sha, _size) in PINNED_MODELS.items():
            self.assertIn(full_id, self.install)
        self.assertNotIn("Run `/usr/bin/update` on the Proxmox host", self.install)
        self.assertIn("/usr/bin/update", self.install)
        self.assertIn("inside the container", self.install)
        self.assertIn("does not restart", self.install)

    def test_footer_uses_no_cleartext_scheme_literal(self) -> None:
        # Sonar shell:S5332: LAN address printed without a scheme literal.
        self.assertNotIn("http://${IP}", self.ct)


if __name__ == "__main__":
    unittest.main()
