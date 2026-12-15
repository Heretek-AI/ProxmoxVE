#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #686 (DDEV).

Static contract tests: the installer runs only inside a fresh LXC, so the
properties under test (scoped sudoers, root-performed mkcert system-trust
install, documented opt-in sharing access) are asserted on the script and
JSON sources. Each assertion fails on the pre-fix tree.

Round 4 (test quality): the sudoers assertions select the statement that
actually writes the grant (the ``printf`` redirected to ``sudoers.d``) —
comments/progress messages mentioning ``ddev hostname`` must not satisfy
them; the unrestricted-grant check is whitespace-normalized; and the
``mkcert -install`` ban matches the continued ``runuser -u ddev -- env
CAROOT=... mkcert`` invocation with its ``env`` assignments flattened.

Round 5 (PR #686 follow-up threads): the round-4 predicates were still
too loose — the sudoers regex accepted a grant that kept
``hostname *`` but added ``, /usr/bin/tee *``, and the ``mkcert`` ban
only caught ``-install`` immediately after ``mkcert``. The sudoers
check now fullmatches the complete printf format (exactly one command,
no additions) and the ``mkcert`` check tokenizes the whole invocation
(up to the command boundary), so ``-install`` is rejected wherever it
appears in it. Synthetic mutations prove both predicates reject what
the round-4 versions accepted.

Round 6 (PR #686 follow-up thread): the ``mkcert`` check used
``re.search``, so it only evaluated the first invocation — a clean
generation command followed by ``... mkcert -install`` passed. It now
uses ``re.finditer`` and checks every invocation separately, with a
two-invocation mutation proving the second is caught while generation
alone (and a separate ``echo -install``) stays allowed.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "ddev-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "ddev.json"

# The complete, exact sudoers grant format the installer must write:
# user ddev may run-as any user, NOPASSWD, and exactly one command
# ("<ddev binary> hostname *") and nothing else. Fullmatched against
# the printf format string, so any additional command (e.g.
# ", /usr/bin/tee *") fails.
_SUDOERS_FORMAT_RE = re.compile(r"ddev ALL=\(ALL\) NOPASSWD: %s hostname \*\\n")


def _sudoers_format_is_exact(grant_line: str) -> bool:
    match = re.search(r"printf\s+'([^']+)'", grant_line)
    if match is None:
        return False
    return _SUDOERS_FORMAT_RE.fullmatch(match.group(1)) is not None


def _mkcert_invocation_has_install(flat_text: str) -> bool:
    # Extract every ``runuser -u ddev -- [env K=V ...] mkcert ...``
    # invocation up to its command boundary (newline/;/&/|) and check
    # each one's argument tokens, so ``-install`` is caught after other
    # mkcert options (e.g. -key-file) too, not only immediately after
    # mkcert — and in a second invocation even when a clean generation
    # command precedes it (``re.search`` only saw the first match).
    for match in re.finditer(
        r"runuser\s+-u\s+ddev\s+--\s+"
        r"(?:env\s+(?:[A-Za-z_][A-Za-z0-9_]*=\S+\s+)*)?"
        r"mkcert\b([^\n;&|]*)",
        flat_text,
    ):
        if any(
            token == "-install" or token.startswith("-install=")
            for token in match.group(1).split()
        ):
            return True
    return False


class DdevCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def _sudoers_grant_lines(self) -> list[str]:
        # The statement that actually writes the grant: a printf whose
        # output is redirected to the sudoers.d file. Comments and
        # progress messages that merely mention "ddev hostname" (msg_info
        # lines, explanatory comments) never match this selection.
        return [
            line
            for line in self.installer.splitlines()
            if "printf" in line and "/etc/sudoers.d/90-ddev-nopasswd" in line
        ]

    def _flattened_installer(self) -> str:
        # Join backslash-continued lines so a multi-line invocation
        # (runuser ... env CAROOT=... mkcert ...) matches as one command.
        return self.installer.replace("\\\n", " ")

    def test_no_unrestricted_nopasswd_sudo(self):
        # "NOPASSWD:ALL" = passwordless run of ANY command. The scoped
        # form "NOPASSWD: /usr/bin/ddev hostname *" keeps ALL=(ALL)
        # (run-as user) but restricts the command, and is asserted below.
        # Whitespace-normalized: "NOPASSWD: ALL" (or tabs/extra spaces)
        # must not slip past a literal "NOPASSWD:ALL" check.
        compact = re.sub(r"\s+", "", self.installer)
        self.assertNotIn("NOPASSWD:ALL", compact)

    def test_sudoers_scoped_to_ddev_hostname_only(self):
        grant_lines = self._sudoers_grant_lines()
        self.assertTrue(
            grant_lines,
            "no printf writing /etc/sudoers.d/90-ddev-nopasswd found",
        )
        # The grant itself — not a comment or progress message — scopes
        # sudo to "<resolved ddev binary> hostname *" for user ddev.
        # Validate the COMPLETE grant format: exactly one printf writes
        # it, its format fullmatches the hostname-only grant, and any
        # additional command in the list is rejected. (The round-4
        # substring regex still matched "... hostname *, /usr/bin/tee *".)
        self.assertEqual(len(grant_lines), 1, grant_lines)
        self.assertTrue(
            _sudoers_format_is_exact(grant_lines[0]),
            f"sudoers grant is not exactly 'ddev ALL=(ALL) NOPASSWD: "
            f"%s hostname *': {grant_lines[0]}",
        )
        for mutated in (
            # CR probe: hostname grant retained, tee appended.
            "printf 'ddev ALL=(ALL) NOPASSWD: %s hostname *, "
            '/usr/bin/tee *\\n\' "$DDEV_BIN" '
            ">/etc/sudoers.d/90-ddev-nopasswd",
            # Two commands where the second is unrestricted-ish.
            "printf 'ddev ALL=(ALL) NOPASSWD: %s hostname *, %s *\\n' "
            '"$DDEV_BIN" "$DDEV_BIN" >/etc/sudoers.d/90-ddev-nopasswd',
        ):
            self.assertFalse(
                _sudoers_format_is_exact(mutated),
                f"complete-format check must reject extra commands: {mutated}",
            )
        # The sudoers grant must be validated and locked down.
        self.assertIn("visudo -cf", self.installer)
        self.assertIn("0440", self.installer)

    def test_mkcert_system_trust_installed_by_root_not_ddev_sudo(self):
        # mkcert -install as ddev shells out to `sudo tee`/update-ca-certificates;
        # that must not be what creates the trusted CA any more. Forbidden
        # even through the installer's `runuser -u ddev -- env CAROOT=...`
        # form: flatten continuations and skip its env assignments.
        flat = self._flattened_installer()
        # Check the complete invocation's argument tokens for -install,
        # not just the token right after mkcert: "-key-file .. -install"
        # must be rejected too (the round-4 regex missed that), while a
        # -install token in a *later, separate* command is not this
        # invocation's business and must not false-positive.
        self.assertFalse(
            _mkcert_invocation_has_install(flat),
            "mkcert -install must not run as the ddev user (anywhere in "
            "the invocation)",
        )
        for mutated in (
            # CR probe: -install inserted after -key-file, before localhost.
            "runuser -u ddev -- env CAROOT=/x mkcert -cert-file a.pem "
            "-key-file b.pem -install localhost",
            # Immediate -install (round-4 form) still rejected.
            "runuser -u ddev -- env CAROOT=/x mkcert -install localhost",
        ):
            self.assertTrue(
                _mkcert_invocation_has_install(mutated),
                f"token check must reject -install in invocation: {mutated}",
            )
        self.assertFalse(
            _mkcert_invocation_has_install(
                "runuser -u ddev -- env CAROOT=/x mkcert -cert-file a.pem "
                "-key-file b.pem localhost\necho -install"
            ),
            "-install in a separate later command must not be attributed "
            "to the mkcert invocation",
        )
        # A clean generation invocation followed by a second invocation
        # carrying -install must still be rejected: every matching
        # invocation is checked, not only the first (re.search missed
        # this mutation and the round-5 assertions passed on it).
        self.assertTrue(
            _mkcert_invocation_has_install(
                "runuser -u ddev -- env CAROOT=/x mkcert -cert-file a.pem "
                "-key-file b.pem localhost\n"
                "runuser -u ddev -- env CAROOT=/x mkcert -install"
            ),
            "token check must reject -install in a second invocation",
        )
        # The current certificate-generation invocation stays allowed:
        # env CAROOT=... mkcert -cert-file ... (no -install).
        self.assertRegex(
            flat,
            r"runuser\s+-u\s+ddev\s+--\s+env\s+CAROOT=\S+\s+mkcert\s+-cert-file\b",
        )
        # The (root) installer installs the ddev-owned CA into the Debian
        # system trust store itself.
        self.assertIn("/usr/local/share/ca-certificates/", self.installer)
        self.assertIn("update-ca-certificates", self.installer)
        self.assertIn("rootCA.pem", self.installer)
        # CA is still created as the ddev user (its CAROOT), without sudo.
        self.assertIn("runuser -u ddev", self.installer)
        self.assertIn("CAROOT", self.installer)

    def test_sudoers_written_after_ddev_installed(self):
        # The scoped entry embeds the resolved ddev binary path, so it can
        # only be written once the .deb is installed (initialization no
        # longer depends on the broad grant either).
        sudoers_pos = self.installer.index("/etc/sudoers.d/90-ddev-nopasswd")
        deb_pos = self.installer.index('apt-get install -y "$TMP_DIR/$DDEV_DEB"')
        self.assertGreater(sudoers_pos, deb_pos)

    def test_description_qualifies_no_bespoke_claim(self):
        self.assertNotIn("no bespoke configuration", self.catalog["description"])

    def test_documents_opt_in_access_from_outside_lxc(self):
        notes = " ".join(note["text"] for note in self.catalog["notes"])
        self.assertIn("https://docs.ddev.com/en/stable/users/topics/sharing/", notes)
        self.assertIn("--bind-all-interfaces", notes)
        self.assertIn("localhost", notes)
        self.assertIn("opt in", notes)


if __name__ == "__main__":
    unittest.main()
