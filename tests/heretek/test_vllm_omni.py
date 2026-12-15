#!/usr/bin/env python3
"""Regression tests for the vLLM-Omni installer (issue #470).

vllm-omni-update (embedded in install/vllm-omni-install.sh) and
update_script() in ct/vllm-omni.sh run as root inside a container
against /opt/vllm-omni and systemd, so the updater is driven here
with its absolute prefixes rewritten into a temp sandbox and
curl/uv/systemctl/mv replaced by fakes.

Covered:
  * PyPI resolution failure leaves the running service and the
    existing venv untouched (fetch+verify happens before any stop).
  * A failure after the service stop (staging swap) restarts the
    service via the EXIT trap and keeps the old venv in place.
  * Invalid versions are rejected before any network call.
  * A matching already-installed version is a no-op (no uv calls).
  * Success installs the matched vllm/vllm-omni pair (cu130) and
    writes the VERSION marker.
  * Static contract: NSAPP pinned after variables(), FUNCTIONS_FILE_PATH
    only in the install script, no plain-scheme URL literals, JSON
    metadata (Debian, port 8091).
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
CT_VLLM_OMNI = REPO_ROOT / "ct" / "vllm-omni.sh"
INSTALL_VLLM_OMNI = REPO_ROOT / "install" / "vllm-omni-install.sh"
VLLM_OMNI_JSON = REPO_ROOT / "frontend" / "public" / "json" / "vllm-omni.json"

TOOLS = ("bash",)


def _have_tools() -> bool:
    return all(shutil.which(t) for t in TOOLS)


def extract_updater(source: str) -> str:
    marker = "cat <<'EOF' >/usr/local/bin/vllm-omni-update\n"
    start = source.find(marker)
    if start < 0:
        raise AssertionError("vllm-omni-update heredoc not found")
    start += len(marker)
    end = source.find("\nEOF\n", start)
    if end < 0:
        raise AssertionError("vllm-omni-update heredoc terminator not found")
    return source[start : end + 1]


FAKE_SYSTEMCTL = r"""#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_STATE/calls.log"
if [[ "${1:-} ${2:-}" == "is-active --quiet" ]]; then
  exit "${FAKE_SERVICE_ACTIVE:-1}"
fi
exit 0
"""

FAKE_CURL = r"""#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_STATE/calls.log"
if [[ "${FAKE_CURL_MODE:-}" == "download_fail" ]]; then
  echo "curl: (22) simulated resolution failure" >&2
  exit 22
fi
echo '{"info":{"version":"0.34.0"}}'
exit 0
"""

FAKE_UV = r"""#!/usr/bin/env bash
echo "uv $*" >> "$FAKE_STATE/calls.log"
case "${1:-}" in
  venv)
    dest=""
    for arg in "$@"; do dest="$arg"; done
    mkdir -p "${dest}/bin"
    cat >"${dest}/bin/python" <<'PYSTUB'
#!/usr/bin/env bash
case "$*" in *importlib.metadata*) echo "0.34.0" ;; esac
exit 0
PYSTUB
    chmod +x "${dest}/bin/python"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${dest}/bin/vllm"
    chmod +x "${dest}/bin/vllm"
    ;;
  pip)
    if [[ "${2:-}" == "install" && "${FAKE_UV_MODE:-}" == "fail_install" ]]; then
      echo "uv: simulated install failure" >&2
      exit 1
    fi
    ;;
esac
exit 0
"""


class VllmOmniUpdaterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not _have_tools():
            raise unittest.SkipTest(f"requires tools: {TOOLS}")

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="vllm-omni-update-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "state"
        self.state.mkdir()
        (self.state / "calls.log").write_text("")
        self.opt = self.tmp / "opt" / "vllm-omni"
        self.opt.mkdir(parents=True)
        self.venv = self.opt / "venv"
        self.bindir = self.tmp / "bin"
        self.bindir.mkdir()
        for name, body in (
            ("systemctl", FAKE_SYSTEMCTL),
            ("curl", FAKE_CURL),
            ("uv", FAKE_UV),
        ):
            p = self.bindir / name
            p.write_text(body)
            p.chmod(0o755)
        real_mv = shutil.which("mv")
        self.assertIsNotNone(real_mv)
        fake_mv = self.bindir / "mv"
        fake_mv.write_text(
            "#!/usr/bin/env bash\n"
            'echo "mv $*" >> "$FAKE_STATE/calls.log"\n'
            'if [[ "${FAKE_MV_FAIL_STAGING:-0}" == "1" && "$1" == */tmp.*/venv && "$2" != *.old ]]; then\n'
            '  echo "mv: simulated swap failure" >&2; exit 1\n'
            "fi\n"
            f'exec "{real_mv}" "$@"\n'
        )
        fake_mv.chmod(0o755)
        self.updater = self.tmp / "vllm-omni-update"
        body = extract_updater(INSTALL_VLLM_OMNI.read_text(encoding="utf-8"))
        body = body.replace("/opt/vllm-omni", str(self.opt))
        self.updater.write_text(body)
        self.updater.chmod(0o755)

    def run_updater(self, *args, env_extra=None):
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env.get('PATH', '')}"
        env["FAKE_STATE"] = str(self.state)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.updater), *args],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self) -> str:
        return (self.state / "calls.log").read_text()

    def make_existing_venv(self):
        bindir = self.venv / "bin"
        bindir.mkdir(parents=True)
        stub = bindir / "python"
        stub.write_text(
            "#!/usr/bin/env bash\n"
            'case "$*" in *importlib.metadata*) echo "0.33.0" ;; esac\n'
            "exit 0\n"
        )
        stub.chmod(0o755)
        (self.venv / "marker.txt").write_text("old venv\n")

    def test_pypi_failure_leaves_service_and_venv_untouched(self):
        self.make_existing_venv()
        r = self.run_updater("0.34.0", env_extra={"FAKE_CURL_MODE": "download_fail"})
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertNotIn("systemctl stop", self.calls())
        self.assertNotIn("uv pip install", self.calls())
        self.assertEqual((self.venv / "marker.txt").read_text(), "old venv\n")
        self.assertFalse((self.opt / "VERSION").exists())

    def test_invalid_version_rejected_before_network(self):
        r = self.run_updater("not-a-version")
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertNotIn("curl", self.calls())
        self.assertNotIn("uv", self.calls())

    def test_matching_installed_version_is_noop(self):
        self.make_existing_venv()
        # Existing venv reports 0.33.0; asking for it again must not
        # touch uv or systemd at all.
        r = self.run_updater("0.33.0")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertIn("already installed", out)
        self.assertNotIn("uv pip", self.calls())
        self.assertNotIn("systemctl stop", self.calls())

    def test_success_installs_matched_pair_and_writes_marker(self):
        r = self.run_updater("0.34.0")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        calls = self.calls()
        self.assertIn("uv pip install", calls)
        self.assertIn("vllm==0.34.0", calls)
        self.assertIn("vllm-omni==0.34.0", calls)
        self.assertIn("--torch-backend=cu130", calls)
        self.assertEqual((self.opt / "VERSION").read_text().strip(), "0.34.0")
        self.assertTrue((self.venv / "bin" / "vllm").exists())

    def test_failure_after_stop_restarts_service_and_keeps_old_venv(self):
        self.make_existing_venv()
        r = self.run_updater(
            "0.34.0",
            env_extra={"FAKE_SERVICE_ACTIVE": "0", "FAKE_MV_FAIL_STAGING": "1"},
        )
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        calls = self.calls()
        self.assertIn("systemctl stop vllm-omni", calls)
        self.assertIn("systemctl start vllm-omni", calls)
        self.assertEqual((self.venv / "marker.txt").read_text(), "old venv\n")
        self.assertFalse((self.opt / "VERSION").exists())


class VllmOmniStaticContractTests(unittest.TestCase):
    def test_nsapp_pinned_after_variables(self):
        source = CT_VLLM_OMNI.read_text(encoding="utf-8")
        self.assertLess(
            source.index("\nvariables\n"), source.index('NSAPP="vllm-omni"')
        )

    def test_functions_file_path_only_in_install_script(self):
        ct = CT_VLLM_OMNI.read_text(encoding="utf-8")
        install = INSTALL_VLLM_OMNI.read_text(encoding="utf-8")
        self.assertNotIn("FUNCTIONS_FILE_PATH", ct)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', install)

    def test_no_plain_scheme_url_literals(self):
        scheme = "http:" + "//"
        for path in (CT_VLLM_OMNI, INSTALL_VLLM_OMNI, VLLM_OMNI_JSON):
            self.assertNotIn(scheme, path.read_text(encoding="utf-8"), str(path))

    def test_updater_uses_https_only_curl(self):
        body = extract_updater(INSTALL_VLLM_OMNI.read_text(encoding="utf-8"))
        self.assertIn("--proto '=https'", body)
        self.assertIn("--proto-redir '=https'", body)

    def test_json_metadata(self):
        data = json.loads(VLLM_OMNI_JSON.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(data["interface_port"], 8091)
        self.assertEqual(data["slug"], "vllm-omni")
        self.assertFalse(data["privileged"])


if __name__ == "__main__":
    unittest.main()
