#!/usr/bin/env python3
"""Generate a placeholder index page for each part from CONTENT_PLAN.md.

A part's `docs/<dir>/index.md` is (re)written only if it does not exist or still carries
the GENERATED marker. Once a part index is written by hand, remove the marker and this
script leaves the file alone.

Usage: python tools/gen_part_indexes.py
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MARK = "<!-- GENERATED from CONTENT_PLAN.md by tools/gen_part_indexes.py; remove this line when hand-editing -->"

PART_RE = re.compile(r"^## Part ([A-N]): (.+?) \(`docs/([^/`]+)/`\)(.*)$")
CHAPTER_RE = re.compile(r"^#### ([A-N]\d+) (.+?)(?: · (P\d))?(?: · .*)?$")
BULLET_RE = re.compile(r"^- \*\*([A-N]\d+)\*\* (.+)$")


def main() -> None:
    parts: list[dict] = []
    cur = None
    for line in (ROOT / "CONTENT_PLAN.md").read_text(encoding="utf-8").splitlines():
        m = PART_RE.match(line)
        if m:
            default = re.search(r"P\d", m.group(4))
            cur = {"letter": m.group(1), "title": m.group(2), "dir": m.group(3),
                   "default": default.group(0) if default else "", "chapters": []}
            parts.append(cur)
            continue
        if line.startswith("## "):
            cur = None
            continue
        if cur is None:
            continue
        m = CHAPTER_RE.match(line)
        if m:
            cur["chapters"].append((m.group(1), m.group(2), m.group(3) or cur["default"]))
            continue
        m = BULLET_RE.match(line)
        if m:
            title = re.split(r"(?<=[a-z\)])\. |: ", m.group(2), maxsplit=1)[0].rstrip(".")
            cur["chapters"].append((m.group(1), title, cur["default"]))

    for p in parts:
        target = ROOT / "docs" / p["dir"] / "index.md"
        if target.exists() and MARK not in target.read_text(encoding="utf-8"):
            print(f"skip   {target.relative_to(ROOT)} (hand-written)")
            continue
        rows = "\n".join(f"| {cid} | {title} | {prio} | planned |" for cid, title, prio in p["chapters"])
        body = f"""{MARK}

# Part {p['letter']}: {p['title']}

This part is planned but not written yet. The outline, learning objectives and the questions each
chapter must answer are in `CONTENT_PLAN.md` at the repository root. Build order and current status
are in `PROGRESS.md`.

| Id | Chapter | Priority | Status |
|---|---|---|---|
{rows}
"""
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(body, encoding="utf-8", newline="\n")
        print(f"wrote  {target.relative_to(ROOT)} ({len(p['chapters'])} chapters)")


if __name__ == "__main__":
    main()
