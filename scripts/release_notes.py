#!/usr/bin/env python3
"""Release notes from CHANGELOG.md: the section a version has there, ready to be a
GitHub release's description.

    python3 scripts/release_notes.py 1.3.0                  -> that section
    python3 scripts/release_notes.py v1.3.0 --into body.md  -> body.md's text with the section put in

Used by release.yml for a new release and by release-notes.yml to (re)write the notes of
releases that exist. The section is wrapped in a pair of HTML comments, invisible on GitHub,
so that a later run can find and replace it and leave the rest of a description (the install
hint, GitHub's generated "What's Changed" list, anything added by hand) alone.
"""
import pathlib
import re
import sys

START = "<!-- changelog:start -->"
END = "<!-- changelog:end -->"


def changelog_section(changelog, version):
    """The body of version's section in a Keep a Changelog file: everything under its
    "## [x.y.z] - date" heading up to the next version's heading or the link references at
    the end. None when the version has no section, or an empty one."""
    wanted = version[1:] if version.startswith("v") else version
    lines = changelog.splitlines()
    start = next((i for i, line in enumerate(lines) if line.startswith("## [%s]" % wanted)), None)
    if start is None:
        return None
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if lines[i].startswith("## [") or re.match(r"\[[^\]]+\]:\s", lines[i]):
            end = i
            break
    body = "\n".join(lines[start + 1:end]).strip()
    return body or None


def with_notes(body, notes):
    """body (a release's current description, possibly empty) with notes as its changelog
    block: replacing the block a previous run put there, or placed ahead of what's there now."""
    block = "%s\n%s\n%s" % (START, notes, END)
    a = body.find(START)
    b = body.find(END)
    if a != -1 and b > a:
        return (body[:a] + block + body[b + len(END):]).strip() + "\n"
    rest = body.strip()
    return block + "\n" if rest == "" else "%s\n\n%s\n" % (block, rest)


def main(argv):
    if len(argv) not in (1, 3) or (len(argv) == 3 and argv[1] != "--into"):
        print("Usage: release_notes.py <version> [--into <file with the current description>]", file=sys.stderr)
        return 2
    root = pathlib.Path(__file__).resolve().parent.parent
    notes = changelog_section((root / "CHANGELOG.md").read_text(encoding="utf-8"), argv[0])
    if notes is None:
        print("CHANGELOG.md has no section for %s" % argv[0], file=sys.stderr)
        return 1
    body = pathlib.Path(argv[2]).read_text(encoding="utf-8") if len(argv) == 3 else ""
    sys.stdout.write(with_notes(body, notes))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
