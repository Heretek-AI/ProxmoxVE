"""docs/apps.csv lists every app and its state."""

from __future__ import annotations

import csv
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]


def test_list_of_apps_is_right() -> None:
    with (REPO_ROOT / "docs" / "apps.csv").open(encoding="utf-8", newline="") as file:
        rows = list(csv.DictReader(file))
    assert {row["State"] for row in rows} <= {"Ready", "In progress", "Waiting", "Later", "To check", "Left out"}
    ready = {row["App"] for row in rows if row["State"] == "Ready"}
    recipes = (REPO_ROOT / "apps").glob("*/app.toml")
    assert ready == {tomllib.loads(path.read_text(encoding="utf-8"))["title"] for path in recipes}
    assert {slug for row in rows for slug in row["Old script"].split()} == {path.stem for path in (REPO_ROOT / "ct").glob("*.sh")}
