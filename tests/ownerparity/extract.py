"""Pulls the legacy (pre-Rust) ownership-dialog readers out of git for tests/ownerparity/run.sh.

    python3 -I tests/ownerparity/extract.py <git ref> <output directory>

Writes legacyownerdialog.swift (the lenient reader) and legacyownerdialogproof.swift (the proof).

The old Swift stays in git, not in the tree: it is the oracle the Rust reader is compared with, so it
must be the old text and nothing a later edit could bend. Every replacement must hit exactly once and
the two screen helpers the old reader borrows from the working tree must be unchanged since the ref,
otherwise exit 1 (a silent no-op replacement would make the oracle something else).
"""
import subprocess
import sys

ref, outdir = sys.argv[1], sys.argv[2]


def show(path, at=ref):
    return subprocess.run(["git", "show", f"{at}:{path}"], check=True, capture_output=True, text=True).stdout


def func_body(text, signature):
    head = text.index(signature)
    tail = text.index("\n}\n", head)
    return text[head:tail + 3]


for sig in ("func screenLines(", "func modelMenuComposerBorder("):
    path = "TallyCLI/SessionModelScreen.swift"
    then, now = func_body(show(path), sig), func_body(open(path).read(), sig)
    if then != now:
        sys.exit(f"{sig} changed since {ref}: the legacy reader would no longer be the old behaviour")


def legacy(path, swaps, out):
    """Rename the old functions so they sit beside the new shells; every swap must hit exactly once."""
    src = show(path)
    for old, new in swaps:
        if src.count(old) != 1:
            sys.exit(f"{path}: pattern hit {src.count(old)} times (want 1): {old!r}")
        src = src.replace(old, new)
    open(f"{outdir}/{out}", "w").write(src)


# The types and the mark live in the product files; the legacy files only bring the readers.
legacy("TallyCLI/SessionOwnerDialog.swift", [
    ('let ownerDialogMark = "owner-dialog"\n', ""),
    ("struct OwnerDialogScreen: Equatable {", "struct LegacyUnusedScreen: Equatable {"),
    ("func ownerDialogRegion(", "func legacyOwnerDialogRegion("),
    ("let region = ownerDialogRegion(", "let region = legacyOwnerDialogRegion("),
    ("func ownerDialogScreen(", "func legacyOwnerDialogScreen("),
    ("func ownerDialogPresent(_ text: String) -> Bool { ownerDialogScreen(text) != nil }\n", ""),
], "legacyownerdialog.swift")
legacy("TallyCLI/SessionOwnerDialogProof.swift", [
    ("struct OwnerDialogProof: Equatable {", "struct LegacyUnusedProof: Equatable {"),
    ("typealias OwnerDialogReading =", "typealias LegacyUnusedReading ="),
    ("func ownerDialogProof(", "func legacyOwnerDialogProof("),
    ("guard ownerDialogScreen(text) != nil", "guard legacyOwnerDialogScreen(text) != nil"),
    ("Array(ownerDialogRegion(all))", "Array(legacyOwnerDialogRegion(all))"),
], "legacyownerdialogproof.swift")
