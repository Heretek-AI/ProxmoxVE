#!/usr/bin/env python3
"""Verify every ct/*.sh resolves to an existing install/<var_install>.sh.

Mirrors community-scripts/core's variables() derivation:
  APP="..." -> NSAPP="${APP,,}" with spaces stripped (or ct stem if APP
  is absent), and var_install="${NSAPP}-install", followed by any
  explicit NSAPP="..." and var_install="..." pins after variables().

Only the 13 upstream-owned update-only / addon-migrated scripts in
UPDATE_ONLY_LEGACY_ALLOWLIST are exempt from shipping an install script.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_DIR = REPO_ROOT / "ct"
INSTALL_DIR = REPO_ROOT / "install"

# Exact 13 upstream-owned ct/*.sh scripts that have no install/<slug>-install.sh
# counterpart upstream (deprecated stubs, addon-migrated, or migration stubs).
UPDATE_ONLY_LEGACY_ALLOWLIST = frozenset(
    {
        # Deprecated stubs (build_container=False)
        "booklore.sh",
        "litellm.sh",
        "minio.sh",
        "musicseerr.sh",
        # Addon-migrated (ADDON_SCRIPT)
        "alpine-komodo.sh",
        "coolify.sh",
        "dockge.sh",
        "dokploy.sh",
        "komodo.sh",
        "runtipi.sh",
        # Upstream-renamed migration stubs
        "jellyseerr.sh",
        "overseerr.sh",
        "rwmarkable.sh",
    }
)

_APP_RE = re.compile(r'^APP="([^"]+)"(?:[ \t]+#.*)?[ \t]*$', re.MULTILINE)
_ASSIGN_LHS_RE = re.compile(r"^(?:export\s+)?(NSAPP|var_install)=(.*)$")
_SLUG_UNSUPPORTED_RE = re.compile(
    r"^(?:(?:declare|typeset|readonly|export)(?:\s+(?:[-+]\w+|--))*\s+)?(?:NSAPP|var_install)\+?="
)
_DOUBLE_QUOTED_RHS_RE = re.compile(r'^"([^"]*)"(?:\s+#.*)?$')
_SINGLE_QUOTED_RHS_RE = re.compile(r"^'([^']*)'(?:\s+#.*)?$")
_UNQUOTED_RHS_RE = re.compile(r"""^([^\s"'#`;|&<>()]*)(?:\s+#.*)?$""")


def _parse_slug_assignment(stripped: str) -> tuple[str, str, bool] | None:
    """Parse an NSAPP= or var_install= line; raise ValueError if malformed."""
    lhs_match = _ASSIGN_LHS_RE.match(stripped)
    if not lhs_match:
        if _SLUG_UNSUPPORTED_RE.match(stripped):
            raise ValueError(f"Unsupported slug assignment: {stripped!r}")
        return None
    name, rhs = lhs_match.group(1), lhs_match.group(2)

    if dq := _DOUBLE_QUOTED_RHS_RE.match(rhs):
        return name, dq.group(1), True
    if sq := _SINGLE_QUOTED_RHS_RE.match(rhs):
        return name, sq.group(1), False
    if uq := _UNQUOTED_RHS_RE.match(rhs):
        return name, uq.group(1), True
    raise ValueError(f"Unsupported {name} assignment: {stripped!r}")


def resolve_ct_install_slug(text: str, stem: str) -> tuple[str, str]:
    """Return effective (nsapp, var_install) for a ct/<stem>.sh script."""
    app_match = _APP_RE.search(text)
    default_nsapp = (
        app_match.group(1).lower().replace(" ", "") if app_match else stem
    )
    nsapp = default_nsapp
    var_install = f"{nsapp}-install"

    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped == "variables":
            nsapp = default_nsapp
            var_install = f"{nsapp}-install"
            continue
        parsed = _parse_slug_assignment(stripped)
        if parsed is None:
            continue
        name, value, expand_vars = parsed
        if expand_vars:
            value = re.sub(
                r"\$\{NSAPP\}|\$NSAPP(?![A-Za-z0-9_])",
                lambda _: nsapp,
                value,
            )
            if "$" in value or "`" in value:
                raise ValueError(f"Unsupported {name} assignment: {stripped!r}")
        if name == "NSAPP":
            nsapp = value
        else:
            var_install = value
    return nsapp, var_install


def is_safe_install_slug(var_install: str) -> bool:
    """Reject empty strings, slashes, path traversal, and non-install names."""
    if not var_install or "/" in var_install or "\\" in var_install:
        return False
    if ".." in var_install or var_install.startswith("."):
        return False
    return True


class CtInstallSlugsTests(unittest.TestCase):
    def test_resolver_mirrors_core_variables_and_rejects_traversal(self) -> None:
        unpinned = 'APP="SimpleX XFTP/SMP"\nvariables\ncolor\n'
        nsapp, var_install = resolve_ct_install_slug(unpinned, "simplex-xftp")
        self.assertEqual(nsapp, "simplexxftp/smp")
        self.assertEqual(var_install, "simplexxftp/smp-install")
        self.assertFalse(is_safe_install_slug(var_install))

        pinned = (
            'APP="SimpleX XFTP/SMP"\n'
            "variables\n"
            'NSAPP="simplex-xftp"\n'
            'var_install="${NSAPP}-install"\n'
        )
        nsapp_p, var_install_p = resolve_ct_install_slug(pinned, "simplex-xftp")
        self.assertEqual(nsapp_p, "simplex-xftp")
        self.assertEqual(var_install_p, "simplex-xftp-install")
        self.assertTrue(is_safe_install_slug(var_install_p))

        self.assertFalse(is_safe_install_slug("../evil-install"))
        self.assertFalse(is_safe_install_slug(""))

    def test_resolver_handles_quotes_comments_and_rejects_unparsable(self) -> None:
        dq_comment = (
            'APP="Redis"\n'
            "variables\n"
            'var_install="../evil-install" # target\n'
        )
        _nsapp, vi_dq = resolve_ct_install_slug(dq_comment, "redis")
        self.assertEqual(vi_dq, "../evil-install")
        self.assertFalse(is_safe_install_slug(vi_dq))

        sq_comment = (
            'APP="Redis"\n'
            "variables\n"
            "export NSAPP='custom-redis' # pin\n"
            "var_install='custom-redis-install' # literal\n"
        )
        ns_sq, vi_sq = resolve_ct_install_slug(sq_comment, "redis")
        self.assertEqual(ns_sq, "custom-redis")
        self.assertEqual(vi_sq, "custom-redis-install")

        sq_no_expand = (
            'APP="Redis"\n'
            "variables\n"
            "NSAPP='custom-redis'\n"
            "var_install='${NSAPP}-install'\n"
        )
        _ns_ne, vi_ne = resolve_ct_install_slug(sq_no_expand, "redis")
        self.assertEqual(vi_ne, "${NSAPP}-install")

        uq_comment = (
            'APP="Redis"\n'
            "variables\n"
            "NSAPP=custom-redis # unquoted\n"
            "var_install=${NSAPP}-install # expanded\n"
        )
        ns_uq, vi_uq = resolve_ct_install_slug(uq_comment, "redis")
        self.assertEqual(ns_uq, "custom-redis")
        self.assertEqual(vi_uq, "custom-redis-install")

        for bad in (
            'APP="Redis"\nvariables\nvar_install="$(evil)"\n',
            'APP="Redis"\nvariables\nNSAPP="foo" extra\n',
            'APP="Redis"\nvariables\nvar_install=`id`\n',
            'APP="Redis"\nvariables\ndeclare var_install=missing-install\n',
            'APP="Redis"\nvariables\ndeclare -r var_install=x\n',
            'APP="Redis"\nvariables\ntypeset -x NSAPP=x\n',
            'APP="Redis"\nvariables\nreadonly var_install=x\n',
            'APP="Redis"\nvariables\nexport -n var_install=x\n',
            'APP="Redis"\nvariables\nexport var_install+=x\n',
            'APP="Redis"\nvariables\nvar_install+=-x\n',
            'APP="Redis"\nvariables\nNSAPP+=-x\n',
        ):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    resolve_ct_install_slug(bad, "redis")

        unrelated = (
            'APP="Redis"\n'
            "variables\n"
            "declare OTHER=1\n"
            "readonly SOME_FLAG=true\n"
            "local var_install=ignored\n"
        )
        ns_unrel, vi_unrel = resolve_ct_install_slug(unrelated, "redis")
        self.assertEqual(ns_unrel, "redis")
        self.assertEqual(vi_unrel, "redis-install")

    def test_resolver_accepts_app_trailing_whitespace_and_comments(self) -> None:
        for header in (
            'APP="My App"   \nvariables\n',
            'APP="My App"\t \nvariables\n',
            'APP="My App" # app name\nvariables\n',
            'APP="My App"   # app name  \nvariables\n',
        ):
            with self.subTest(header=header):
                nsapp, var_install = resolve_ct_install_slug(header, "other-stem")
                self.assertEqual(nsapp, "myapp")
                self.assertEqual(var_install, "myapp-install")

        _ns_evil, vi_evil = resolve_ct_install_slug(
            'APP="../evil"   \nvariables\n', "redis"
        )
        self.assertEqual(vi_evil, "../evil-install")
        self.assertFalse(is_safe_install_slug(vi_evil))

    def test_all_ct_scripts_resolve_to_valid_install_scripts(self) -> None:
        ct_files = sorted(CT_DIR.glob("*.sh"))
        self.assertTrue(ct_files, "expected ct/*.sh scripts on disk")

        allowlist_seen: set[str] = set()
        parse_errors: list[str] = []
        unsafe_slugs: list[str] = []
        missing_installs: list[str] = []
        allowlisted_with_install: list[str] = []

        for ct_path in ct_files:
            text = ct_path.read_text(encoding="utf-8", errors="replace")
            try:
                _nsapp, var_install = resolve_ct_install_slug(text, ct_path.stem)
            except ValueError as exc:
                parse_errors.append(f"{ct_path.name}: {exc}")
                continue

            if not is_safe_install_slug(var_install):
                unsafe_slugs.append(f"{ct_path.name} -> {var_install!r}")
                continue

            install_exists = (INSTALL_DIR / f"{var_install}.sh").is_file()
            if ct_path.name in UPDATE_ONLY_LEGACY_ALLOWLIST:
                allowlist_seen.add(ct_path.name)
                if install_exists:
                    allowlisted_with_install.append(
                        f"{ct_path.name} -> install/{var_install}.sh"
                    )
            elif not install_exists:
                missing_installs.append(
                    f"{ct_path.name} -> install/{var_install}.sh"
                )

        self.assertEqual(
            parse_errors,
            [],
            f"ct scripts failed slug assignment parsing: {parse_errors}",
        )

        self.assertEqual(
            unsafe_slugs,
            [],
            f"ct scripts resolved unsafe/traversal var_install: {unsafe_slugs}",
        )
        self.assertEqual(
            missing_installs,
            [],
            f"ct scripts resolved missing install scripts: {missing_installs}",
        )
        self.assertEqual(
            allowlisted_with_install,
            [],
            f"allowlisted ct scripts unexpectedly have install scripts: {allowlisted_with_install}",
        )
        self.assertEqual(
            allowlist_seen,
            set(UPDATE_ONLY_LEGACY_ALLOWLIST),
            "UPDATE_ONLY_LEGACY_ALLOWLIST contains entries not found in ct/",
        )


if __name__ == "__main__":
    unittest.main()
