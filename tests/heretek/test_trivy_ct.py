"""Regression tests for the Trivy ct/install scripts (CodeRabbit #711).

Covers: restoring the server's prior active state after an update
(success and failure), the version marker living outside Trivy's own
$HOME/.trivy directory, and the catalog/CLI wording for the cache
location and the loopback client example — including that CLI scans
must not be directed at the server unit's /var/cache/trivy while the
server runs (upstream fs cache backend is BoltDB: one process only).
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "trivy.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "trivy-install.sh"
CATALOG_JSON = REPO_ROOT / "frontend" / "public" / "json" / "trivy.json"


def _extract_update_script(text: str) -> str:
    lines = text.splitlines()
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
    return "\n".join(lines[start : end + 1]) + "\n"


def _extract_trivy_update(text: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith("cat <<'EOF' >/usr/local/bin/trivy-update")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "EOF")
    return "\n".join(lines[start + 1 : end]) + "\n"


class TrivyUpdateScriptTests(unittest.TestCase):
    """Drive the real update_script() with stubbed core helpers."""

    def _run_update(self, *, active: bool, update_rc: int) -> tuple[int, list[str]]:
        function_src = _extract_update_script(CT_SCRIPT.read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp)
            bindir = sandbox / "usr" / "local" / "bin"
            bindir.mkdir(parents=True)
            trivy_bin = bindir / "trivy"
            trivy_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            trivy_bin.chmod(0o755)
            updater = bindir / "trivy-update"
            updater.write_text(
                '#!/bin/sh\nexit "${FAKE_UPDATE_RC:-0}"\n', encoding="utf-8"
            )
            updater.chmod(0o755)
            function_src = function_src.replace(
                "/usr/local/bin/trivy", str(sandbox / "usr/local/bin/trivy")
            )
            log = sandbox / "systemctl.log"
            harness = sandbox / "harness.sh"
            harness.write_text(
                "#!/usr/bin/env bash\n"
                "set -Ee\n"
                "trap 'exit 1' ERR\n"
                f'SYSTEMCTL_LOG="{log}"\n'
                "APP=Trivy\n"
                'STD=""\n'
                "header_info() { :; }\n"
                "check_container_storage() { :; }\n"
                "check_container_resources() { :; }\n"
                'msg_info() { printf "INFO %s\\n" "$*"; }\n'
                'msg_ok() { printf "OK %s\\n" "$*"; }\n'
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                'check_for_gh_release() { CHECK_UPDATE_RELEASE="v9.9.9"; return 0; }\n'
                "systemctl() {\n"
                '  printf "%s\\n" "$*" >> "$SYSTEMCTL_LOG"\n'
                '  if [[ " $* " == *" is-active "* ]]; then\n'
                '    [[ "${FAKE_ACTIVE:-0}" == "1" ]]\n'
                "    return $?\n"
                "  fi\n"
                "  return 0\n"
                "}\n" + function_src + "update_script\n",
                encoding="utf-8",
            )
            env = dict(os.environ)
            env["FAKE_ACTIVE"] = "1" if active else "0"
            env["FAKE_UPDATE_RC"] = str(update_rc)
            result = subprocess.run(
                ["bash", str(harness)],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
                check=False,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return result.returncode, calls

    def test_active_server_restarted_after_successful_update(self):
        rc, calls = self._run_update(active=True, update_rc=0)
        self.assertEqual(rc, 0)
        self.assertIn("stop trivy-server", calls)
        self.assertIn("start trivy-server", calls)

    def test_active_server_restarted_after_failed_update(self):
        rc, calls = self._run_update(active=True, update_rc=1)
        self.assertNotEqual(rc, 0)
        self.assertIn("stop trivy-server", calls)
        self.assertIn("start trivy-server", calls)

    def test_stopped_server_not_started_after_successful_update(self):
        # Prior code gated on is-enabled: an enabled-but-stopped unit was
        # incorrectly started by an update.
        rc, calls = self._run_update(active=False, update_rc=0)
        self.assertEqual(rc, 0)
        self.assertNotIn("start trivy-server", calls)

    def test_stopped_server_not_started_after_failed_update(self):
        rc, calls = self._run_update(active=False, update_rc=1)
        self.assertNotEqual(rc, 0)
        self.assertNotIn("start trivy-server", calls)


class TrivyUpdaterMarkerTests(unittest.TestCase):
    """Run the generated trivy-update with stubbed curl/dpkg."""

    def test_marker_outside_trivy_home_and_legacy_file_removed(self):
        updater_src = _extract_trivy_update(INSTALL_SCRIPT.read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp)
            bindir = sandbox / "usr" / "local" / "bin"
            bindir.mkdir(parents=True)
            home = sandbox / "home"
            home.mkdir()
            # Legacy broken marker from the previous installer version.
            (home / ".trivy").write_text("0.0.0\n", encoding="utf-8")

            stubbin = sandbox / "stubbin"
            stubbin.mkdir()
            (stubbin / "dpkg").write_text("#!/bin/sh\necho amd64\n", encoding="utf-8")
            (stubbin / "curl").write_text(
                "#!/usr/bin/env bash\n"
                'url=""; out=""; prev=""\n'
                'for a in "$@"; do\n'
                '  if [[ "$prev" == "-o" ]]; then out="$a"; fi\n'
                '  case "$a" in *releases/download*) url="$a";; esac\n'
                '  prev="$a"\n'
                "done\n"
                'if [[ "$url" == *checksums* ]]; then\n'
                '  tarball="${out%/*}/trivy_0.77.0_Linux-64bit.tar.gz"\n'
                '  hash="$(sha256sum "$tarball" | awk \'{print $1}\')"\n'
                '  printf "%s  %s\\n" "$hash" "trivy_0.77.0_Linux-64bit.tar.gz" > "$out"\n'
                "else\n"
                '  stage="$(mktemp -d)"\n'
                '  printf "#!/bin/sh\\nexit 0\\n" > "$stage/trivy"\n'
                '  chmod +x "$stage/trivy"\n'
                '  tar -czf "$out" -C "$stage" trivy\n'
                '  rm -rf "$stage"\n'
                "fi\n",
                encoding="utf-8",
            )
            for stub in (stubbin / "dpkg", stubbin / "curl"):
                stub.chmod(0o755)

            updater = sandbox / "trivy-update"
            updater.write_text(
                updater_src.replace(
                    "/usr/local/bin/trivy", str(sandbox / "usr/local/bin/trivy")
                ),
                encoding="utf-8",
            )
            env = dict(os.environ)
            env["HOME"] = str(home)
            env["PATH"] = f"{stubbin}:{env.get('PATH', '')}"
            result = subprocess.run(
                ["bash", str(updater), "v0.77.0"],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((bindir / "trivy").is_file())
            # Version marker must not be the $HOME/.trivy file Trivy itself
            # needs as a directory ($HOME/.trivy/modules): a regular file
            # there makes every scan fail with "not a directory".
            self.assertTrue((home / ".trivy-version").is_file())
            self.assertEqual(
                (home / ".trivy-version").read_text(encoding="utf-8").strip(), "0.77.0"
            )
            self.assertFalse((home / ".trivy").exists())


class TrivyContractTests(unittest.TestCase):
    def test_release_check_uses_new_marker(self):
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        install_text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('check_for_gh_release "trivy-version"', ct_text)
        self.assertIn('"${HOME}/.trivy-version"', install_text)
        self.assertNotIn(
            'printf \'%s\\n\' "${version}" >"${HOME}/.trivy"\n', install_text
        )

    def test_catalog_os_and_cache_and_loopback_wording(self):
        data = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
        self.assertEqual(data["install_methods"][0]["resources"]["os"], "Debian")
        blob = (
            data["description"]
            + " "
            + " ".join(note.get("text", "") for note in data.get("notes", []))
        )
        # CLI default cache is per-user (~/.cache/trivy); only the server
        # unit is configured with /var/cache/trivy.
        self.assertIn("~/.cache/trivy", blob)
        self.assertNotIn("into /var/cache/trivy; later scans reuse it", blob)
        # The server listens on loopback only, so the client example must
        # use localhost rather than the container IP.
        self.assertIn("http://localhost:4954", blob)
        self.assertNotIn("http://<IP>:4954", blob)

    def test_catalog_does_not_recommend_sharing_server_cache(self):
        data = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
        blob = (
            data["description"]
            + " "
            + " ".join(note.get("text", "") for note in data.get("notes", []))
        )
        # The fs cache backend (BoltDB) admits one process at a time; a
        # running trivy-server holds /var/cache/trivy, so recommending
        # --cache-dir /var/cache/trivy (or TRIVY_CACHE_DIR) for CLI scans
        # makes concurrent image scans block on the server's lock.
        self.assertNotIn("--cache-dir /var/cache/trivy", blob)
        self.assertNotIn("TRIVY_CACHE_DIR=/var/cache/trivy", blob)
        self.assertNotIn("share the server unit's cache", blob)
        self.assertNotIn("uses a shared cache", blob)
        # The safe guidance must be present instead.
        self.assertIn("only one process", blob)
        self.assertIn("--cache-backend memory", blob)

    def test_ct_completion_banner_cache_wording(self):
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("~/.cache/trivy", ct_text)
        self.assertNotIn("Vulnerability database cache: /var/cache/trivy", ct_text)

    def test_scripts_parse(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
