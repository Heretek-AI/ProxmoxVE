#!/usr/bin/env python3
"""Regression tests for Atuin CodeRabbit findings on PR #664.

Covers:
- a failed update must not leave Atuin stopped (download/verify happen
  before the service is stopped for the binary swap, and the service is
  restarted on failure after the stop);
- the documented temporary-registration sequence must restart Atuin
  after enabling ``open_registration`` (Atuin v18.28.0 loads settings at
  startup, so flipping the config alone does not open registration).
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "atuin.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "atuin-install.sh"
SITE_JSON = REPO_ROOT / "frontend" / "public" / "json" / "atuin.json"


def _updater_script() -> str:
    """Return the generated /usr/local/bin/atuin-update script body."""
    text = INSTALL_SCRIPT.read_text()
    start = text.index("cat <<'EOF' >/usr/local/bin/atuin-update")
    end = text.index("\nEOF\n", start)
    return text[start:end]


def _update_function() -> str:
    """Return the update_script() function body from ct/atuin.sh."""
    text = CT_SCRIPT.read_text()
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start:end]


class AtuinUpdateOrderingTests(unittest.TestCase):
    def test_ct_update_does_not_stop_service_before_running_updater(self):
        body = _update_function()
        update_at = body.index("/usr/local/bin/atuin-update")
        stop = re.search(r"systemctl\s+stop\s+atuin", body)
        if stop is not None:
            self.assertLess(update_at, stop.start())
        # Success path still (re)starts the service after the update.
        self.assertGreater(body.index("systemctl start atuin"), update_at)

    def test_updater_verifies_before_stopping_for_swap(self):
        script = _updater_script()
        verify_at = script.index("sha256sum -c")
        stop_at = script.index("systemctl stop atuin")
        swap_at = script.index('mv -f "/opt/atuin/atuin-server.new"')
        self.assertLess(verify_at, stop_at)
        self.assertLess(stop_at, swap_at)

    def test_updater_restarts_service_on_failure_after_stop(self):
        script = _updater_script()
        traps = re.findall(r"trap\s+'([^']*)'\s+EXIT", script)
        self.assertTrue(traps, "atuin-update must trap EXIT to restart on failure")
        # Bash keeps the last EXIT trap; the restart handler is installed there.
        trap_body = traps[-1]
        # The trap handler must (directly or via a helper) restart Atuin.
        handler_names = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)", trap_body)
        restarted = "systemctl start atuin" in trap_body
        for name in handler_names:
            fn = re.search(rf"{name}\(\)\s*\{{(.*?)\n\}}", script, re.S)
            if fn and "systemctl start atuin" in fn.group(1):
                restarted = True
        self.assertTrue(
            restarted, "EXIT trap must restart atuin after a stopped update fails"
        )


class AtuinUpdaterBehaviorTests(unittest.TestCase):
    """Drive the generated atuin-update with stubbed systemctl/curl.

    A checksum failure happens before any stop (service untouched); a
    failure forced at the swap (mv stub) after the stop must leave the
    service restarted on the previous binary.
    """

    def _extract_updater(self, dest: Path) -> None:
        text = INSTALL_SCRIPT.read_text()
        start = text.index(
            "#!/usr/bin/env bash",
            text.index("cat <<'EOF' >/usr/local/bin/atuin-update"),
        )
        end = text.index("\nEOF\n", start)
        dest.write_text(text[start:end])

    def _run_updater(
        self, *, corrupt_checksum: bool, fail_swap: bool
    ) -> tuple[subprocess.CompletedProcess, list[str]]:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fakebin = root / "bin"
            fakebin.mkdir()
            calls = root / "calls.log"
            calls.write_text("")
            opt = root / "opt" / "atuin"
            (opt / "atuin-server").parent.mkdir(parents=True)
            (opt / "atuin-server").write_text("old-binary\n")
            (opt / "atuin-server").chmod(0o755)

            def stub(name: str, body: str) -> None:
                p = fakebin / name
                p.write_text("#!/usr/bin/env bash\n" + body)
                p.chmod(p.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

            stub(
                "systemctl",
                'echo "systemctl $*" >> "$CALLS_LOG"\n'
                'if [[ "$*" == *"is-active"* ]]; then exit 0; fi\n'
                "exit 0\n",
            )
            stub(
                "curl",
                'echo "curl $*" >> "$CALLS_LOG"\n'
                'out=""\n'
                'prev=""\n'
                'for a in "$@"; do if [[ "$prev" == "-o" ]]; then out="$a"; fi; prev="$a"; done\n'
                'case "$out" in\n'
                "  *.tar.gz)\n"
                '    name="$(basename "$out" .tar.gz)"\n'
                '    target="${name#atuin-server-}"\n'
                '    stage="$(mktemp -d)"\n'
                '    mkdir -p "${stage}/atuin-server-${target}"\n'
                '    printf "#!/bin/sh\\necho new-binary\\n" > "${stage}/atuin-server-${target}/atuin-server"\n'
                '    chmod +x "${stage}/atuin-server-${target}/atuin-server"\n'
                '    tar -czf "$out" -C "${stage}" "atuin-server-${target}"\n'
                '    rm -rf "${stage}" ;;\n'
                "  *.sha256)\n"
                '    asset="${out%.sha256}"\n'
                '    if [[ "${CORRUPT_SUM:-0}" == "1" ]]; then\n'
                '      printf "0000000000000000000000000000000000000000000000000000000000000000  %s\\n" "$(basename "$asset")" > "$out"\n'
                "    else\n"
                '      (cd "$(dirname "$asset")" && sha256sum "$(basename "$asset")") > "$out"\n'
                "    fi ;;\n"
                "esac\n"
                "exit 0\n",
            )
            if fail_swap:
                stub("mv", 'echo "mv $*" >> "$CALLS_LOG"\nexit 1\n')
            updater = root / "atuin-update"
            self._extract_updater(updater)
            updater.chmod(updater.stat().st_mode | stat.S_IXUSR)
            # Redirect the hardcoded install root into the sandbox.
            src = updater.read_text().replace("/opt/atuin", str(opt))
            updater.write_text(src)
            env = {
                **os.environ,
                "PATH": f"{fakebin}:{os.environ['PATH']}",
                "CALLS_LOG": str(calls),
                "HOME": str(root),
                "CORRUPT_SUM": "1" if corrupt_checksum else "0",
            }
            proc = subprocess.run(
                ["bash", str(updater), "v0.0.0"],
                capture_output=True,
                text=True,
                timeout=60,
                env=env,
            )
            return proc, calls.read_text().splitlines()

    def test_checksum_failure_never_stops_service(self):
        proc, calls = self._run_updater(corrupt_checksum=True, fail_swap=False)
        self.assertNotEqual(proc.returncode, 0)
        self.assertFalse(any("stop atuin" in c for c in calls), calls)

    def test_swap_failure_restarts_service(self):
        proc, calls = self._run_updater(corrupt_checksum=False, fail_swap=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertTrue(any("stop atuin" in c for c in calls), calls)
        starts = [i for i, c in enumerate(calls) if "start atuin" in c]
        self.assertTrue(starts, calls)


class AtuinRegistrationNoteTests(unittest.TestCase):
    def test_note_restarts_after_enabling_open_registration(self):
        data = json.loads(SITE_JSON.read_text())
        notes = [n["text"] for n in data["notes"] if "open_registration" in n["text"]]
        self.assertTrue(notes, "expected a note about open_registration")
        text = notes[0]
        enabled_at = text.index("open_registration = true")
        tail = text[enabled_at:]
        restart_at = tail.lower().index("restart")
        register_at = tail.lower().index("register")
        # Restart must come before the register instruction (settings are
        # loaded at startup in Atuin v18.28.0).
        self.assertLess(restart_at, register_at)
        # ... and again after turning registration back off.
        self.assertGreaterEqual(tail.lower().count("restart"), 2)


if __name__ == "__main__":
    unittest.main()
