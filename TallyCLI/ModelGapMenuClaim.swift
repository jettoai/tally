import Foundation

// Whose `/model` record is it, when ours was a menu pick (`tally session model`'s walk, `s` to use
// it for this session only) and not a typed `/model <name>`.
//
// A typed line leaves a record carrying its argument, and `modelCommandArgsMatch` compares that. A
// menu pick leaves a record with NO argument, which used to mean "a person's" because everything we
// typed carried one. The overload switch-back now drives the menu too (typing `/model <name>` saves
// the pick as the default for every session), so an argument-less record is ours when, and only
// when, our pick was running at that moment. The pick holds the menu open for as long as it runs,
// so a person cannot send their own `/model` inside the window; past it the record is theirs.

/// `sessionModelPickLimit` + `sessionModelReceiptWait` (SessionModelPick.swift). A literal because
/// the suites that compile the ledger do not compile that file; a check asserts the two agree.
let modelGapMenuPickWindow: TimeInterval = 28

/// Whether a `/model` record is the one our own line produced. `since` is when the line began (the
/// start of the tick that ran it, before the pick, so the record cannot predate it).
func modelCommandClaimable(args: String?, typed: String?, viaMenu: Bool, since: Date,
                           commandAt: Date) -> Bool {
    if args?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
        return viaMenu && commandAt.timeIntervalSince(since) <= modelGapMenuPickWindow
    }
    return modelCommandArgsMatch(args, typed: typed)
}
