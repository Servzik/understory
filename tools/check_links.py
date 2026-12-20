#!/usr/bin/env python3
"""Check relative links and heading anchors in every Markdown file in the repo.

`mkdocs build --strict` only validates files under docs/. This script also covers
README.md, labs/*/README.md, cheatsheets/ and the root tracking files, and it
checks that `#anchor` fragments point at a real heading.

It does not fetch external URLs (those are listed with --external for manual review).

Usage:  python tools/check_links.py [--external]
Exit code 1 if any broken relative link or anchor is found.
"""
from __future__ import annotations

import re
import sys
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# "out" holds gitignored lab scratch output, including repositories the labs clone.
SKIP_DIRS = {".venv", "site", ".git", ".bin", "node_modules", "research", "out"}

LINK_RE = re.compile(r"(?<!!)\[(?:[^\]\\]|\\.)*?\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
IMAGE_RE = re.compile(r"!\[(?:[^\]\\]|\\.)*?\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
FENCE_RE = re.compile(r"^\s*(```|~~~)")
INLINE_CODE_RE = re.compile(r"`[^`]*`")
AUTOLINK_RE = re.compile(r"<(https?://[^>\s]+)>")


def md_files() -> list[Path]:
    out = []
    for p in ROOT.rglob("*.md"):
        if any(part in SKIP_DIRS for part in p.relative_to(ROOT).parts):
            continue
        out.append(p)
    return sorted(out)


def slugify(text: str) -> str:
    """Match the default Python-Markdown `toc` slugify closely enough for our headings."""
    text = re.sub(r"`", "", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)  # strip link syntax
    text = re.sub(r"<[^>]+>", "", text)  # strip inline HTML
    text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode("ascii")
    text = re.sub(r"[^\w\s-]", "", text).strip().lower()
    return re.sub(r"[-\s]+", "-", text)


def strip_code(lines: list[str], keep_inline: bool = False) -> list[tuple[int, str]]:
    """Return (line_number, text) for lines outside fenced code.

    Inline code is removed unless keep_inline is set (headings keep it, because the
    toc extension includes inline code text in the generated anchor).
    """
    out, in_fence = [], False
    for i, line in enumerate(lines, 1):
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        out.append((i, line if keep_inline else INLINE_CODE_RE.sub("", line)))
    return out


def anchors_of(path: Path, cache: dict[Path, set[str]]) -> set[str]:
    if path not in cache:
        seen: dict[str, int] = {}
        found: set[str] = set()
        for _, line in strip_code(path.read_text(encoding="utf-8").splitlines(), keep_inline=True):
            m = HEADING_RE.match(line)
            if not m:
                continue
            base = slugify(m.group(2))
            n = seen.get(base, 0)
            seen[base] = n + 1
            found.add(base if n == 0 else f"{base}_{n}")
        # explicit ids: {#my-id} and <a id="..."> / <a name="...">
        raw = path.read_text(encoding="utf-8")
        found.update(re.findall(r"\{#([\w-]+)\}", raw))
        found.update(re.findall(r"<a\s+(?:id|name)=\"([^\"]+)\"", raw))
        cache[path] = found
    return cache[path]


def main() -> int:
    show_external = "--external" in sys.argv
    cache: dict[Path, set[str]] = {}
    errors: list[str] = []
    external: set[str] = set()
    files = md_files()

    for f in files:
        lines = f.read_text(encoding="utf-8").splitlines()
        for lineno, text in strip_code(lines):
            external.update(AUTOLINK_RE.findall(text))
            for target in LINK_RE.findall(text) + IMAGE_RE.findall(text):
                if target.startswith(("http://", "https://", "mailto:")):
                    external.add(target)
                    continue
                if target.startswith("<") or target.startswith("{"):
                    continue
                path_part, _, frag = target.partition("#")
                dest = f if not path_part else (f.parent / path_part).resolve()
                rel = f.relative_to(ROOT).as_posix()
                if path_part.startswith("flashcards/") and f.parent == ROOT / "docs":
                    dest = ROOT / path_part  # published from the repository root by tools/site_hooks.py
                if not dest.exists():
                    errors.append(f"{rel}:{lineno}: broken link -> {target}")
                    continue
                if frag and dest.is_file() and dest.suffix == ".md":
                    if frag not in anchors_of(dest, cache):
                        errors.append(f"{rel}:{lineno}: missing anchor -> {target}")

    if show_external:
        for url in sorted(external):
            print(url)
        return 0

    for e in errors:
        print(e)
    print(f"checked {len(files)} markdown files, {len(external)} distinct external URLs "
          f"(not fetched), {len(errors)} broken relative links/anchors")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
