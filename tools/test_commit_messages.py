"""Tests for check-commit-messages.py.

    python3 -m unittest discover -s tools -p 'test_*.py'
"""
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "check_commit_messages", Path(__file__).resolve().parent / "check-commit-messages.py"
)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class ClosingKeywordTest(unittest.TestCase):
    def test_closing_keywords_are_found(self):
        for line in (
            "Closes #172",
            "closed #1",
            "Fix #12",
            "fixes: #12",
            "This resolves #7 for good",
            "Resolved someone/some-repo#7",
            "Fixes https://github.com/someone/some-repo/issues/7",
        ):
            self.assertEqual(check.closing_lines("Subject\n\n" + line), [line], line)

    def test_other_mentions_of_an_issue_pass(self):
        for line in (
            "Refs #172",
            "issue #172: the monitor",
            "Merge pull request #189 from someone/some-branch",
            "Review fix: the test covers issue #12",
            "Merge main (#158, #159): the index lists both",
            "prefix #12",
        ):
            self.assertEqual(check.closing_lines(line), [], line)


if __name__ == "__main__":
    unittest.main()
