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

_APP_RE = re.compile(r'^APP="([^"]+)"', re.MULTILINE)
_NSAPP_RE = re.compile(r'^(?:export\s+)?NSAPP="([^"]*)"$')
_VAR_INSTALL_RE = re.compile(r'^(?:export\s+)?var_install="([^"]*)"$')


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
        nsapp_match = _NSAPP_RE.match(stripped)
        if nsapp_match:
            nsapp = nsapp_match.group(1)
            continue
        var_match = _VAR_INSTALL_RE.match(stripped)
        if var_match:
            value = var_match.group(1)
            var_install = value.replace("${NSAPP}", nsapp).replace("$NSAPP", nsapp)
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

    def test_all_ct_scripts_resolve_to_valid_install_scripts(self) -> None:
        ct_files = sorted(CT_DIR.glob("*.sh"))
        self.assertTrue(ct_files, "expected ct/*.sh scripts on disk")

        allowlist_seen: set[str] = set()
        unsafe_slugs: list[str] = []
        missing_installs: list[str] = []
        allowlisted_with_install: list[str] = []

        for ct_path in ct_files:
            text = ct_path.read_text(encoding="utf-8", errors="replace")
            _nsapp, var_install = resolve_ct_install_slug(text, ct_path.stem)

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
