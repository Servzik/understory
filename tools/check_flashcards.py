#!/usr/bin/env python3
"""Validate flashcards/*.csv so they import cleanly into Anki.

Format (no header row; Anki: File > Import, field separator = comma, allow HTML = on):
    front, back, tags
`tags` is a space-separated list, e.g. "part-b networking senior".

Checks: exactly 3 columns, no empty front/back, no duplicate fronts within a file, and no
backslash-escaped quotes (CSV escapes a quote by doubling it).
"""
from __future__ import annotations

import csv
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    errors, total = [], 0
    files = sorted((ROOT / "flashcards").glob("*.csv"))
    for f in files:
        seen: dict[str, int] = {}
        with f.open(encoding="utf-8", newline="") as fh:
            for n, row in enumerate(csv.reader(fh), 1):
                total += 1
                if len(row) != 3:
                    errors.append(f"{f.name}:{n}: expected 3 columns, got {len(row)}")
                    continue
                front, back, _tags = (c.strip() for c in row)
                if not front or not back:
                    errors.append(f"{f.name}:{n}: empty front or back")
                if any('\\"' in c for c in row):
                    errors.append(f'{f.name}:{n}: backslash-escaped quote (CSV escapes " as "")')
                if front in seen:
                    errors.append(f"{f.name}:{n}: duplicate front (first at line {seen[front]})")
                seen.setdefault(front, n)
    for e in errors:
        print(e)
    print(f"checked {len(files)} files, {total} cards, {len(errors)} problems")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
