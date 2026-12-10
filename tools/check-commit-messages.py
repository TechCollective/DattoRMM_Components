#!/usr/bin/env python3
"""Fail when a commit message on this branch would close an issue.

GitHub closes an issue when a merged commit message carries a closing keyword
(close, fix or resolve, in any tense) before an issue reference, whatever the
pull request body says. A body edited to `Refs #12`, to keep an issue open
until a person has checked something, is then overruled by a commit.

So only the pull request body closes issues. In a commit message, name the
issue without a keyword: `Refs #12`, or `issue #12`.

    python3 tools/check-commit-messages.py [RANGE]    default origin/main..HEAD

Exit 0 when no message has a closing keyword; 1 when one does, printed as
commit: the line.
"""
import re
import subprocess
import sys

# GitHub's keywords, then `#12`, `owner/repo#12` or an issue URL.
CLOSING = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?\s+"
    r"(?:(?:[\w.-]+/[\w.-]+)?#\d+|https://github\.com/\S+/issues/\d+)",
    re.IGNORECASE,
)


def closing_lines(message: str) -> list:
    return [line.strip() for line in message.splitlines() if CLOSING.findall(line)]


def main() -> int:
    commits = sys.argv[1] if len(sys.argv) > 1 else "origin/main..HEAD"
    log = subprocess.run(
        ["git", "log", "--format=%h%x00%B%x01", commits],
        capture_output=True, text=True, check=True,
    ).stdout
    hits = []
    for entry in filter(str.strip, log.split("\x01")):
        commit, _, message = entry.strip().partition("\x00")
        hits += [f"{commit}: {line}" for line in closing_lines(message)]
    if not hits:
        return 0
    print("\n".join(hits))
    print(
        "\nA closing keyword in a commit message closes the issue on merge, whatever the\n"
        "pull request body says. Reword the commit (Refs #12) and put the closing\n"
        "keyword in the pull request body."
    )
    return 1


if __name__ == "__main__":
    sys.exit(main())
