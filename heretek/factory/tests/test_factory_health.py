"""Tests for factory_health.py operational checks."""

from __future__ import annotations

import sys
from pathlib import Path

FACTORY_DIR = Path(__file__).resolve().parents[1]
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))

import factory_health as fh  # noqa: E402


def test_check_reconciler_state_missing_stale_invalid_and_ok(
    tmp_path: Path, monkeypatch
) -> None:
    state = tmp_path / "state.json"
    assert fh.check_reconciler_state(state) == [f"reconciler state missing: {state}"]

    state.write_text("{not json", encoding="utf-8")
    errors = fh.check_reconciler_state(state, now=state.stat().st_mtime + 10, max_age=300)
    assert any("invalid JSON" in err for err in errors)

    state.write_text('{"prs": {"action": "idle"}}\n', encoding="utf-8")
    old = state.stat().st_mtime + 301
    errors = fh.check_reconciler_state(state, now=old, max_age=300)
    assert any("stale" in err for err in errors)
    assert fh.check_reconciler_state(state, now=state.stat().st_mtime + 5, max_age=300) == []


def test_check_disk_usage_threshold(monkeypatch) -> None:
    class Usage:
        total = 100
        used = 80
        free = 20

    monkeypatch.setattr(fh.shutil, "disk_usage", lambda path: Usage())
    assert fh.check_disk_usage(Path("/"), max_used_pct=85) == []
    assert fh.check_disk_usage(Path("/"), max_used_pct=75)


def test_check_zot_cache_threshold(tmp_path: Path) -> None:
    assert fh.check_zot_cache(tmp_path / "missing", max_gib=1) == []
    (tmp_path / "blob").write_bytes(b"x" * 1024)
    assert fh.check_zot_cache(tmp_path, max_gib=1) == []
    assert fh.check_zot_cache(tmp_path, max_gib=0.0000001)
