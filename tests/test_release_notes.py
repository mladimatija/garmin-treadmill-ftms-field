"""scripts/release_notes.py: CHANGELOG.md sections as GitHub release descriptions."""
import pathlib
import re
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import release_notes as R  # noqa: E402

LOG = """# Changelog

## [Unreleased]

## [1.1.0] - 2026-01-02

### Added

- Second thing.

## [1.0.0] - 2026-01-01

- First thing.

[1.1.0]: https://example.com/v1.1.0
[1.0.0]: https://example.com/v1.0.0
"""


class TestReleaseNotes(unittest.TestCase):
    def test_section_of_a_version(self):
        self.assertEqual(R.changelog_section(LOG, "1.1.0"), "### Added\n\n- Second thing.")
        self.assertEqual(R.changelog_section(LOG, "v1.1.0"), "### Added\n\n- Second thing.")
        self.assertEqual(R.changelog_section(LOG, "1.0.0"), "- First thing.")     # stops at the links

    def test_missing_or_empty_section(self):
        self.assertIsNone(R.changelog_section(LOG, "2.0.0"))
        self.assertIsNone(R.changelog_section(LOG, "Unreleased"))
        self.assertIsNone(R.changelog_section(LOG, "1.1"))                       # no prefix match

    def test_block_goes_ahead_of_an_existing_description(self):
        out = R.with_notes("## What's Changed\n* a thing\n", "- First thing.")
        self.assertEqual(out, "%s\n- First thing.\n%s\n\n## What's Changed\n* a thing\n" % (R.START, R.END))
        self.assertEqual(R.with_notes("", "x"), "%s\nx\n%s\n" % (R.START, R.END))

    def test_running_again_replaces_the_block_only(self):
        once = R.with_notes("Install hint\n\n## What's Changed\n", "old notes")
        twice = R.with_notes(once, "new notes")
        self.assertEqual(twice.count(R.START), 1)
        self.assertIn("new notes", twice)
        self.assertNotIn("old notes", twice)
        self.assertIn("Install hint\n\n## What's Changed", twice)
        self.assertEqual(R.with_notes(twice, "new notes"), twice)

    def test_changelog_describes_the_current_version(self):
        manifest = (ROOT / "manifest.xml").read_text(encoding="utf-8")
        version = re.search(r'<iq:application [^>]*version="([^"]+)"', manifest).group(1)
        log = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
        self.assertIsNotNone(R.changelog_section(log, version),
                             "CHANGELOG.md needs a section for %s" % version)


if __name__ == "__main__":
    unittest.main()
