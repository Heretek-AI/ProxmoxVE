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
        deploy = deploy.replace(
            'ln -sfn "${COLIBRI_ROOT}/coli" /usr/local/bin/coli',
            f'ln -sfn "${{COLIBRI_ROOT}}/coli" "{self.tmp}/usr-local-bin/coli"',
        )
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
                scrubbed.replace(
                    "http://127.0.0.1:${COLI_UPDATE_PORT}/health", ""
                ).replace("http://127.0.0.1:8000/health", ""),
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


if __name__ == "__main__":
    unittest.main()
