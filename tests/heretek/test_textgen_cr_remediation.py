#!/usr/bin/env python3
"""Regression tests for TextGen CodeRabbit remediation (#764).

Contract: when activation of the replacement tree fails, the updater
restores the previous installation (previous ``current``/``user_data``
symlink targets, plus the ``.old`` tree for a same-version reinstall)
before restarting the service - instead of leaving the replacement
selected and retrying it from the EXIT trap. The new links stay
selected for the first activation attempt.

Partial-swap contract: each completed mutation (previous tree moved
to ``.old``, ``current`` link changed, ``user_data`` link changed) is
tracked immediately, and the EXIT trap restores completed mutations
even when a later swap step fails before the full swap finishes
(failed promotion, failed second link) - instead of starting the
service through a link to the moved-away/missing tree. The ``.old``
rollback target is registered only after this run's move succeeds.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "textgen-install.sh"


def updater_body(install: str) -> str:
    start = install.index("cat <<'EOF' >/usr/local/bin/textgen-update")
    return install[start : install.index("\nEOF\n", start)]


class TextgenCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.updater = updater_body(cls.install)

    def _swap_segment(self) -> str:
        """Production segment from the user_data seed capture to the VERSION write."""
        lines = self.updater.splitlines(keepends=True)
        start = next(i for i, l in enumerate(lines) if 'installed_user_data=""' in l)
        end = next(
            i for i, l in enumerate(lines) if "printf '%s\\n' \"${version}\"" in l
        )
        block = "".join(lines[start:end])
        return block

    def _tree(self, root: Path, topdir: str, ud: str) -> Path:
        d = root / "opt" / "textgen" / topdir
        (d / "user_data").mkdir(parents=True)
        (d / "user_data" / "marker").write_text(ud + "\n", encoding="utf-8")
        (d / "textgen").write_text("previous-tree\n", encoding="utf-8")
        return d

    def _run(
        self,
        mode: str,
        same_version: bool,
        fail_at: str = "",
        service_active: bool = True,
    ) -> tuple[subprocess.CompletedProcess, Path]:
        opt = None
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opt = root / "opt" / "textgen"
            opt.mkdir(parents=True)
            new_top = "textgen-5.0" if not same_version else "textgen-4.9"
            old_top = "textgen-4.9"
            prev_tree = self._tree(root, old_top, "previous")
            # Previous selection.
            os.symlink(old_top, opt / "current")
            os.symlink(str(prev_tree / "user_data"), opt / "user_data")
            # Staged replacement under tmpdir/<topdir> (production: the
            # extracted tarball). _tree roots at <root>/opt/textgen, so
            # build this one directly.
            staged_root = root / "staging-parent"
            staged = staged_root / new_top
            (staged / "user_data").mkdir(parents=True)
            (staged / "user_data" / "marker").write_text(
                "staged-placeholder\n", encoding="utf-8"
            )
            (staged / "textgen").write_text("new\n", encoding="utf-8")
            # Fake systemctl: is-active ok (or inactive when
            # service_active=False), stop ok, start fails in fail mode.
            is_active_rc = "0" if service_active else "3"
            fake = (
                "#!/usr/bin/env bash\n"
                'echo "systemctl $*" >>"$TG_LOG"\n'
                'case "$1" in\n'
                f"  is-active) exit {is_active_rc} ;;\n"
                "  stop) exit 0 ;;\n"
                '  start) [[ "${TG_MODE:-ok}" == fail ]] && exit 1; exit 0 ;;\n'
                "esac\n"
            )
            bindir = root / "bin"
            bindir.mkdir()
            p = bindir / "systemctl"
            p.write_text(fake, encoding="utf-8")
            p.chmod(0o755)

            segment = self._swap_segment().replace("/opt/textgen", str(opt))
            if fail_at == "promotion":
                promo = f'mv "{opt}/${{topdir}}.new" "{opt}/${{topdir}}"'
                self.assertIn(promo, segment)
                segment = segment.replace(
                    promo,
                    f'mv "{opt}/${{topdir}}.new" "{opt}/${{topdir}}.promoted-injected-fail"'
                    f" && exit 97\n{promo}",
                    1,
                )
            elif fail_at == "second-link":
                link = f'ln -sfn "{opt}/${{topdir}}/user_data" {opt}/user_data'
                self.assertIn(link, segment)
                segment = segment.replace(
                    link,
                    f'ln -sfn "{opt}/${{topdir}}/user_data" {opt}/user_data \\\n'
                    "  && exit 97\n" + link,
                    1,
                )
            harness = (
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f'topdir="{new_top}"\nversion="{new_top.removeprefix("textgen-")}"\n'
                f'tag="v{new_top.removeprefix("textgen-")}"\n'
                f'tmpdir="{root / "staging-parent"}"\nmkdir -p "$tmpdir"\n'
                'HOME="$TG_HOME"\nmkdir -p "$TG_HOME"\n'
                + segment
                + 'echo "Installed TextGen ${tag}"\n'
            )
            script = root / "swap.sh"
            script.write_text(harness, encoding="utf-8")
            log = root / "systemctl.log"
            log.write_text("", encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["TG_LOG"] = str(log)
            env["TG_MODE"] = mode
            env["TG_HOME"] = str(root / "home")
            r = subprocess.run(
                ["bash", str(script)],
                capture_output=True,
                text=True,
                timeout=30,
                env=env,
            )
            # Snapshot observable state before the temp dir disappears.
            state = root / "snapshot.txt"
            cur = (
                os.readlink(opt / "current")
                if (opt / "current").is_symlink()
                else "<none>"
            )
            ud = (
                os.readlink(opt / "user_data")
                if (opt / "user_data").is_symlink()
                else "<none>"
            )
            live_marker = ""
            live = opt / new_top / "user_data" / "marker"
            if live.exists():
                live_marker = live.read_text(encoding="utf-8").strip()
            # The selected tree (what the service runs via current):
            # cross-version failure keeps the new dir on disk but
            # restores current to the previous version; same-version
            # failure restores the previous tree as the live dir.
            selected = (
                opt / cur.removeprefix("<") if cur.startswith("textgen-") else None
            )
            live_id = "<none>"
            if selected is not None:
                launcher = selected / "textgen"
                if launcher.exists():
                    live_id = launcher.read_text(encoding="utf-8").strip()
            starts = sum(
                1
                for ln in log.read_text(encoding="utf-8").splitlines()
                if " start " in ln or ln.endswith(" start textgen")
            )
            state.write_text(
                f"rc={r.returncode}\ncurrent={cur}\nuser_data={ud}\nlive={live_marker}\nlive_id={live_id}\nstarts={starts}\n"
                + r.stdout
                + r.stderr,
                encoding="utf-8",
            )
            # Return the snapshot text (temp root is removed on exit).
            return r, state.read_text(encoding="utf-8")

    def _assert_snapshot(
        self,
        text: str,
        *,
        rc: int,
        current: str,
        live: str,
        live_id: str,
        starts: int,
    ) -> None:
        vals = dict(
            ln.split("=", 1)
            for ln in text.splitlines()
            if "=" in ln
            and ln.split("=", 1)[0]
            in ("rc", "current", "user_data", "live", "live_id", "starts")
        )
        self.assertEqual(int(vals["rc"]), rc, text)
        self.assertEqual(vals["current"], current, text)
        self.assertEqual(vals["live"], live, text)
        self.assertEqual(vals["live_id"], live_id, text)
        self.assertEqual(int(vals["starts"]), starts, text)

    def test_failed_activation_restores_previous_version(self) -> None:
        _r, snap = self._run("fail", same_version=False)
        # Previous version selected again; its user_data marker intact;
        # service start attempted for new tree then for restored tree.
        self._assert_snapshot(
            snap,
            rc=1,
            current="textgen-4.9",
            live="previous",
            live_id="previous-tree",
            starts=2,
        )

    def test_failed_same_version_update_restores_previous_tree(self) -> None:
        _r, snap = self._run("fail", same_version=True)
        self._assert_snapshot(
            snap,
            rc=1,
            current="textgen-4.9",
            live="previous",
            live_id="previous-tree",
            starts=2,
        )

    def test_successful_activation_keeps_new_tree(self) -> None:
        _r, snap = self._run("ok", same_version=False)
        # New tree selected; user_data is preserved from the previous
        # install (production behaviour), hence the previous marker.
        self._assert_snapshot(
            snap,
            rc=0,
            current="textgen-5.0",
            live="previous",
            live_id="new",
            starts=1,
        )

    def test_failed_promotion_restores_previous_tree(self) -> None:
        # Promotion (mv .new -> live) fails AFTER the previous
        # same-version tree was moved to .old: the trap must restore
        # that tree as live before restarting, not start through
        # `current` pointing at the missing live directory.
        _r, snap = self._run("ok", same_version=True, fail_at="promotion")
        self._assert_snapshot(
            snap,
            rc=97,
            current="textgen-4.9",
            live="previous",
            live_id="previous-tree",
            starts=1,
        )

    def test_failed_second_link_restores_partial_swap(self) -> None:
        # The `current` link changed to the new tree but the
        # `user_data` link fails: the trap must restore the previous
        # selection (both links) instead of leaving the partial swap.
        _r, snap = self._run("ok", same_version=False, fail_at="second-link")
        self._assert_snapshot(
            snap,
            rc=97,
            current="textgen-4.9",
            live="previous",
            live_id="previous-tree",
            starts=1,
        )

    def test_failed_promotion_with_inactive_service_restores_previous_tree(
        self,
    ) -> None:
        # Direct same-version update while the service is inactive:
        # the previous tree is moved to .old, then promotion fails.
        # The EXIT trap must restore the moved-aside tree even though
        # this run never stopped the service (service_stopped=0) -
        # otherwise `current` points at the missing live tree and a
        # retry deletes the preserved .old/user data. Restoration must
        # NOT start a service that was already stopped (starts=0).
        _r, snap = self._run(
            "ok", same_version=True, fail_at="promotion", service_active=False
        )
        self._assert_snapshot(
            snap,
            rc=97,
            current="textgen-4.9",
            live="previous",
            live_id="previous-tree",
            starts=0,
        )

    def test_successful_update_with_inactive_service_does_not_start_it(
        self,
    ) -> None:
        # Inactive-service success path: the swap commits normally and
        # the service stays stopped (the trap must not start it).
        _r, snap = self._run("ok", same_version=False, service_active=False)
        self._assert_snapshot(
            snap,
            rc=0,
            current="textgen-5.0",
            live="previous",
            live_id="new",
            starts=0,
        )

    def test_syntax(self) -> None:
        r = subprocess.run(
            ["bash", "-n", str(INSTALL_PATH)], capture_output=True, text=True
        )
        self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
