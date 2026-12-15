#!/usr/bin/env python3
"""Regression tests for Fluxer installer (#774 CodeRabbit).

Two threads remained open after the first remediation round:

- Bootstrap (PRRT_kwDOT3k7I87EVqOD): the new-installer header requires
  the COMMUNITY_SCRIPTS_URL default. Install scripts, however, run
  in-container via core's FUNCTIONS_FILE_PATH injection (every one of
  the ~678 install/*-install.sh does), so the host-side build.func
  loads must not be transplanted here -- sourcing build.func inside
  the container would run lxc/platform.func detection plus the pve/
  and ui/ loads. The URL default is added before the FUNCTIONS_FILE_PATH
  source, aligned with the header without the host bootstrap.

- Same-tag updater (PRRT_kwDOT3k7I87EVqOj, follow-up): the unchanged-tag
  path verifies the running deployment before reporting success, but
  it must preserve a deliberately stopped service instead of starting
  it to health-check it (the version-change path already does).
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "fluxer-install.sh"
CT_SCRIPT = REPO_ROOT / "ct" / "fluxer.sh"


def _heredoc_body(install: str, marker: str) -> str:
    start = install.index(marker)
    return install[start : install.index("\nEOF\n", start)]


class FluxerCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_bootstrap_url_default_before_functions_load(self) -> None:
        lines = self.install.splitlines()
        url_lines = [
            i
            for i, line in enumerate(lines)
            if line.startswith('COMMUNITY_SCRIPTS_URL="')
        ]
        self.assertEqual(len(url_lines), 1)
        self.assertIn(
            "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main",
            lines[url_lines[0]],
        )
        source_lines = [
            i
            for i, line in enumerate(lines)
            if "FUNCTIONS_FILE_PATH" in line and line.startswith("source ")
        ]
        self.assertEqual(len(source_lines), 1)
        self.assertLess(url_lines[0], source_lines[0])

    def test_installer_does_not_source_host_build_func(self) -> None:
        # The ct/ header loads core/build.func on the Proxmox host;
        # inside the container that boot would misfire (platform
        # detection + pve/ui loads). Only FUNCTIONS_FILE_PATH loads.
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)

    def _run_updater(
        self, *, active: bool, healthy_after: int
    ) -> tuple[subprocess.CompletedProcess, str]:
        updater = _heredoc_body(
            self.install, "cat <<'EOF' >/usr/local/bin/fluxer-update"
        )
        body = updater.split("\n", 1)[1]
        fake_curl = r"""#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$FAKE_LOG"
printf '{"tag_name":"fluxer-release@2026.1215.42847"}\n'
"""
        fake_systemctl = """#!/usr/bin/env bash
printf 'systemctl %s\\n' "$*" >>"$FAKE_LOG"
case "$*" in
  *is-active*) exit ACTIVE_RC ;;
  *) exit 0 ;;
esac
""".replace("ACTIVE_RC", str(0 if active else 3))
        fake_docker = """#!/usr/bin/env bash
printf 'docker %s\\n' "$*" >>"$FAKE_LOG"
case "$*" in
  *"image inspect"*) printf 'sha:expected\\n' ;;
  *"compose ps -q"*) printf 'cid1\\n' ;;
  *"inspect"*"--format"*) printf 'sha:expected\\n' ;;
  *"compose exec"*)
    n=$(cat "$FAKE_COUNT" 2>/dev/null || echo 0)
    n=$((n + 1))
    printf '%s' "$n" >"$FAKE_COUNT"
    if [[ "$n" -ge HEALTHY_AFTER ]]; then exit 0; else exit 1; fi ;;
  *"compose pull"*) exit 0 ;;
  *) exit 0 ;;
esac
""".replace("HEALTHY_AFTER", str(healthy_after))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / "bin"
            bindir.mkdir()
            appdir = root / "opt-fluxer"
            appdir.mkdir()
            (appdir / "compose.yaml").write_text(
                "services:\n  fluxer:\n    image: ghcr.io/fluxerapp/fluxer:2026.1215.42847\n",
                encoding="utf-8",
            )
            for name, text in (
                ("curl", fake_curl),
                ("systemctl", fake_systemctl),
                ("docker", fake_docker),
                ("sleep", "#!/usr/bin/env bash\nexit 0\n"),
            ):
                p = bindir / name
                p.write_text(text, encoding="utf-8")
                p.chmod(0o755)
            body = body.replace("/opt/fluxer", str(appdir))
            script = root / "fluxer-update.sh"
            script.write_text(body, encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_LOG"] = str(root / "calls.log")
            env["FAKE_COUNT"] = str(root / "health.count")
            r = subprocess.run(
                ["bash", str(script), "latest"],
                capture_output=True,
                text=True,
                timeout=60,
                env=env,
            )
            log = (
                (root / "calls.log").read_text(encoding="utf-8")
                if (root / "calls.log").exists()
                else ""
            )
            return r, log

    def test_same_tag_stopped_service_stays_stopped(self) -> None:
        # Regression: pre-fix, the unchanged-tag path ran
        # `systemctl start fluxer` unconditionally, starting a service
        # the operator had deliberately stopped (and then failing its
        # health check). It must report already-installed and leave
        # the service stopped.
        r, log = self._run_updater(active=False, healthy_after=1)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr + log)
        self.assertIn("intentionally stopped", r.stdout)
        self.assertNotIn("systemctl start", log)
        self.assertNotIn("systemctl restart", log)

    def test_same_tag_active_unhealthy_is_repaired(self) -> None:
        # The #774 core fix is retained: an active but unhealthy
        # same-tag deployment is restarted and must become healthy
        # before success is reported.
        r, log = self._run_updater(active=True, healthy_after=25)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr + log)
        self.assertIn("already installed and healthy", r.stdout)
        self.assertIn("systemctl restart fluxer", log)

    def test_syntax(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            rr = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(rr.returncode, 0, f"{s}: {rr.stderr}")
        updater = _heredoc_body(
            self.install, "cat <<'EOF' >/usr/local/bin/fluxer-update"
        )
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "updater.sh"
            p.write_text(updater.split("\n", 1)[1], encoding="utf-8")
            rr = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(rr.returncode, 0, f"updater: {rr.stderr}")


if __name__ == "__main__":
    unittest.main()
