#!/usr/bin/env python3
"""Extract curated release notes for one version from docs/CHANGELOG.md.

Fails closed when the requested version section is missing, empty, or exceeds
GitHub's release body limit (125,000 characters), so release workflows never
fall back to auto-generated commit lists.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

MAX_RELEASE_BODY_CHARS = 125_000
_FENCE_RE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")
_VERSION_RE = re.compile(r"^v?([0-9A-Za-z._+-]+)$")
_HEADING_END_RE = re.compile(r"^#{1,2}\s+")


def normalize_version(tag_or_version: str) -> str:
    """Strip a single leading 'v' and validate the version string."""
    raw = tag_or_version.strip()
    if raw.lower().startswith("v"):
        raw = raw[1:]
    if not raw or not _VERSION_RE.fullmatch(raw):
        raise ValueError(f"Invalid release version or tag: {tag_or_version!r}")
    return raw


def _section_heading_pattern(version: str) -> re.Pattern[str]:
    """Build the heading regex matching a changelog section for `version`."""
    escaped = re.escape(version)
    return re.compile(
        rf"^##\s+(?:\[)?v?{escaped}(?:\])?(?:\s+(?:[\u2014\u2013-]|\()|\s*$)"
    )


def _advance_fence(
    line: str, fence_char: str | None, fence_len: int
) -> tuple[bool, str | None, int]:
    """Update code-fence state for one line; return (was_fence_line, char, len)."""
    fence_match = _FENCE_RE.match(line)
    if not fence_match:
        return False, fence_char, fence_len
    marker = fence_match.group(1)
    if fence_char is None:
        return True, marker[0], len(marker)
    if (
        marker[0] == fence_char
        and len(marker) >= fence_len
        and not line[fence_match.end() :].strip()
    ):
        return True, None, 0
    return True, fence_char, fence_len


def _collect_section_lines(
    changelog_text: str, target_re: re.Pattern[str]
) -> tuple[bool, list[str]]:
    """Collect lines inside the section matched by `target_re`, ignoring code fences."""
    collecting = False
    collected: list[str] = []
    fence_char: str | None = None
    fence_len = 0

    for line in changelog_text.splitlines():
        is_fence, fence_char, fence_len = _advance_fence(line, fence_char, fence_len)
        in_prose = (not is_fence) and (fence_char is None)
        if in_prose and collecting and _HEADING_END_RE.match(line):
            break
        if in_prose and (not collecting) and target_re.match(line):
            collecting = True
            continue
        if collecting:
            collected.append(line)
    return collecting, collected


def extract_release_notes(changelog_text: str, tag_or_version: str) -> str:
    """Return the curated markdown body for one version section."""
    version = normalize_version(tag_or_version)
    target_re = _section_heading_pattern(version)
    collecting, collected = _collect_section_lines(changelog_text, target_re)

    if not collecting:
        raise ValueError(
            f"No curated changelog section found for v{version} in docs/CHANGELOG.md."
        )

    body = "\n".join(collected).strip()
    if not body:
        raise ValueError(f"Changelog section for v{version} is empty.")
    if len(body) > MAX_RELEASE_BODY_CHARS:
        raise ValueError(
            f"Changelog section for v{version} exceeds {MAX_RELEASE_BODY_CHARS} chars "
            f"(got {len(body)})."
        )
    return body + "\n"


def main(argv: list[str] | None = None) -> int:
    """CLI entry point to extract curated release notes from a changelog."""
    parser = argparse.ArgumentParser(
        description=(
            "Extract curated release notes for one version from docs/CHANGELOG.md."
        )
    )
    parser.add_argument("version", help="Release tag or version, e.g. v0.0.6 or 0.0.6")
    parser.add_argument(
        "--changelog",
        default="docs/CHANGELOG.md",
        help="Path to changelog markdown file (default: docs/CHANGELOG.md)",
    )
    parser.add_argument(
        "--output",
        default="",
        help="Optional file path to write extracted markdown (default: stdout)",
    )
    args = parser.parse_args(argv)

    changelog_path = Path(args.changelog)
    if not changelog_path.is_file():
        print(f"ERROR: Changelog file not found: {changelog_path}", file=sys.stderr)
        return 1

    try:
        notes = extract_release_notes(
            changelog_path.read_text(encoding="utf-8"),
            args.version,
        )
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    if args.output:
        Path(args.output).write_text(notes, encoding="utf-8")
    else:
        sys.stdout.write(notes)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
