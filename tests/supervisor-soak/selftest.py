#!/usr/bin/env python3
"""The soak's reader of the last-conversation record (line 1 = id, line 2 = account), on a temp HOME."""
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run  # noqa: E402

ID = "11111111-2222-4333-8444-555555555555"


def bound(record, transcript=ID):
    with tempfile.TemporaryDirectory() as home:
        folder = os.path.join(home, ".tally", "last-conversation")
        proj = os.path.join(home, "config", "projects", "slug")
        os.makedirs(folder)
        os.makedirs(proj)
        with open(os.path.join(folder, "slug"), "w") as fh:
            fh.write(record)
        open(os.path.join(proj, transcript + ".jsonl"), "w").close()
        return run.claude_bound_transcript(home, os.path.join(home, "config"))


CASES = [
    ("two-line record (id, account) binds", bound(ID + "\nclaude:albert\n") is True),
    ("one-line record binds", bound(ID + "\n") is True),
    ("another id does not bind", bound("99999999-2222-4333-8444-555555555555\nclaude:albert\n") is False),
]
failed = 0
for name, ok in CASES:
    print(("PASS " if ok else "FAIL ") + name)
    failed += not ok
print(f"soak selftest: {len(CASES) - failed} passed, {failed} failed")
sys.exit(1 if failed else 0)
