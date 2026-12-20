#!/usr/bin/env python3
"""Regression tests for the shared updater sandbox preamble."""

from __future__ import annotations

import unittest

from tests.heretek._updater_harness import UpdaterSandbox


class UpdaterHarnessCoreHelperTests(unittest.TestCase):
    def test_dependency_setup_helpers_are_stubbed_in_driver_preamble(self) -> None:
        with UpdaterSandbox("harness-stubs") as sb:
            driver = sb.write_driver(
                "\n".join(("setup_nodejs", "setup_uv", "setup_rust", "setup_go")),
                call="",
            )
            result = sb.run(driver)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
